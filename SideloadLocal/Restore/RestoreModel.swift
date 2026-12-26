import SwiftUI

/// App de l'App Store trouvée par la recherche.
struct RestoreApp: Hashable, Identifiable {
    let id: Int64
    let bundleID: String
    let name: String
    let developer: String
    let icon: URL?
    let isFree: Bool
}

struct RestoreVersion: Codable, Identifiable, Equatable {
    let id: String
    var name: String?
    var date: Date?
}

@MainActor
final class RestoreModel: ObservableObject {
    static let shared = RestoreModel()

    private struct Account: Decodable { var email: String }
    private struct Login: Encodable { var email, password, code: String; var rememberPassword = true }
    private struct Query: Encodable { var appId: Int64; var bundleId: String; var platform = "iphone"; var versionId = "" }
    private struct Versions: Decodable { var versions: [String] }
    private struct Details: Decodable { var displayVersion: String; var releaseDate: String? }
    private struct Download: Encodable {
        var appId: Int64
        var bundleId: String
        var platform = "iphone"
        var versionId: String
        var outputDirectory: String
        var acquireLicense = false
    }
    private struct Package: Decodable { var path: String; var bundleId: String; var displayVersion: String; var name: String }

    /// Compte connecté à l'App Store ; nil : pas connecté.
    @Published private(set) var account: String?
    @Published private(set) var checked = false
    @Published private(set) var signingIn = false
    @Published var needsCode = false
    @Published var error: String?
    @Published private(set) var progress: RestoreProgress?

    @Published private(set) var results: [RestoreApp] = []
    @Published private(set) var searching = false

    /// Classements déjà lus, par catégorie.
    @Published private(set) var charts: [StoreGenre: [RestoreApp]] = [:]
    @Published private(set) var chartProblem: String?
    private var chartTasks: [StoreGenre: Task<Void, Never>] = [:]

    @Published private(set) var versions: [RestoreVersion] = []
    @Published private(set) var loadingVersions = false
    /// L'app est gratuite et n'a jamais été prise avec ce compte.
    @Published private(set) var canGetFree = false
    /// Version en cours de téléchargement.
    @Published private(set) var downloading: String?

    private var current: RestoreApp?
    private var operation: RestoreOperation?
    private var wanted: [String] = []
    private var asked = Set<String>()
    private var details: Task<Void, Never>?
    private let audio = SilentAudio()

    // MARK: Compte

    func check() async {
        guard !checked else { return }
        account = try? await RestoreCore.shared.call("accountInfo", as: Account.self).email
        checked = true
    }

    func signIn(email: String, password: String, code: String) async {
        guard !signingIn else { return }
        signingIn = true
        error = nil
        defer { signingIn = false }
        do {
            let login = Login(email: email.trimmingCharacters(in: .whitespaces), password: password, code: code.trimmingCharacters(in: .whitespaces))
            account = try await tracked("login", login, as: Account.self).email
            needsCode = false
            AppModel.shared.append("App Store : connecté.")
        } catch let problem as RestoreError where ["authCodeRequired", "invalidAuthCode"].contains(problem.kind) {
            needsCode = true
            error = code.isEmpty
                ? String(localized: "Tape le code à 6 chiffres envoyé par Apple. S'il n'arrive pas, vérifie ton mot de passe.")
                : String(localized: "Ce code ne marche pas. Vérifie ton mot de passe, puis demande un nouveau code.")
        } catch { report(error) }
    }

    func signOut() async {
        _ = try? await RestoreCore.shared.call("logout", as: RestoreNothing.self)
        account = nil
        needsCode = false
        error = nil
        results = []
    }

    // MARK: Recherche

    func search(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searching = true
        error = nil
        defer { searching = false }
        // Lien de l'App Store (« …/id123456 ») ou numéro : l'app exacte. Sinon, par nom.
        let link = text.range(of: #"(?<=/id)\d+"#, options: .regularExpression).map { String(text[$0]) }
        let id = link ?? (Int64(text) != nil ? text : nil)
        var items = [URLQueryItem(name: "country", value: Self.country)]
        items += id.map { [URLQueryItem(name: "id", value: $0)] }
            ?? [URLQueryItem(name: "term", value: text), URLQueryItem(name: "entity", value: "software"), URLQueryItem(name: "limit", value: "25")]
        var address = URLComponents(string: "https://itunes.apple.com/" + (id == nil ? "search" : "lookup"))
        address?.queryItems = items
        do {
            guard let url = address?.url, let root = try await SourceClient.json(url) as? [String: Any] else { return }
            results = (root["results"] as? [[String: Any]] ?? []).compactMap { app in
                guard let id = (app["trackId"] as? NSNumber)?.int64Value, let bundleID = app["bundleId"] as? String else { return nil }
                return RestoreApp(id: id, bundleID: bundleID, name: app["trackName"] as? String ?? bundleID, developer: app["artistName"] as? String ?? "",
                                  icon: (app["artworkUrl512"] as? String ?? app["artworkUrl100"] as? String).flatMap(URL.init(string:)),
                                  isFree: (app["price"] as? NSNumber)?.doubleValue == 0)
            }
            if results.isEmpty { error = String(localized: "Aucune app trouvée.") }
        } catch { report(error) }
    }

    func clearSearch() {
        results = []
        error = nil
    }

    // MARK: Catalogue

    static let country = HomeCountry.code(region: Locale.current.region?.identifier)
    /// « France », dans la langue de l'app.
    static var countryName: String { Locale.current.localizedString(forRegionCode: country) ?? country.uppercased() }

    /// Les apps les plus téléchargées d'une catégorie, dans le pays de l'iPhone.
    ///
    /// Dans sa propre tâche : SwiftUI peut annuler celle de l'écran pendant qu'il s'affiche, et le
    /// catalogue restait alors sur « Chargement… » (3.5.0).
    func loadChart(_ genre: StoreGenre, force: Bool = false) async {
        guard force || charts[genre] == nil else { return }
        if let running = chartTasks[genre] { return await running.value }
        let task = Task { await readChart(genre) }
        chartTasks[genre] = task
        await task.value
        chartTasks[genre] = nil
    }

    private func readChart(_ genre: StoreGenre) async {
        chartProblem = nil
        let start = Date()
        do {
            guard let url = genre.chart(country: Self.country) else { return }
            let list = ChartApp.parse(try await SourceClient.json(url)).map {
                RestoreApp(id: $0.id, bundleID: $0.bundleID, name: $0.name, developer: $0.developer, icon: $0.icon, isFree: $0.isFree)
            }
            guard !list.isEmpty else { throw EngineError(message: String(localized: "Le classement est vide pour cette catégorie.")) }
            charts[genre] = list
            AppModel.shared.append("Classement App Store (\(genre), \(Self.country)) : \(list.count) apps en \(String(format: "%.1f", Date().timeIntervalSince(start))) s.")
        } catch {
            chartProblem = error.localizedDescription
            AppModel.shared.append("Classement App Store (\(genre)), erreur : \(error.localizedDescription)")
        }
    }

    // MARK: Versions

    func open(_ app: RestoreApp, getFree: Bool = false) async {
        guard downloading == nil else { return }
        if current != app { versions = [] }
        current = app
        error = nil
        canGetFree = false
        wanted = []
        asked = []
        loadingVersions = true
        defer { loadingVersions = false }
        let query = Query(appId: app.id, bundleId: app.bundleID)
        do {
            if getFree { _ = try await RestoreCore.shared.call("getLicence", query, as: RestoreNothing.self) }
            let list = try await RestoreCore.shared.call("listVersions", query, as: Versions.self).versions
            guard current == app else { return }
            // Apple donne des numéros sans nom : on reprend ceux déjà connus, puis l'historique public.
            var known = Self.cached(app.id)
            if list.contains(where: { known[$0] == nil }) {
                for item in await Self.history(app.id) where known[item.id] == nil { known[item.id] = item }
            }
            guard current == app else { return }
            versions = list.reversed().map { known[$0] ?? RestoreVersion(id: $0) }
            Self.save(versions, app.id)
        } catch let problem as RestoreError where problem.kind == "licenseRequired" && app.isFree && !getFree {
            canGetFree = true
            error = String(localized: "Tu n'as jamais pris cette app gratuite avec ce compte.")
        } catch { report(error) }
    }

    /// Une ligne sans nom s'affiche : on demande son numéro de version à Apple, un à la fois.
    func appeared(_ version: RestoreVersion) {
        guard version.name == nil, asked.insert(version.id).inserted else { return }
        wanted.append(version.id)
        guard details == nil else { return }
        details = Task {
            while !wanted.isEmpty, downloading == nil, let app = current {
                let id = wanted.removeFirst()
                let query = Query(appId: app.id, bundleId: app.bundleID, versionId: id)
                guard let found = try? await RestoreCore.shared.call("versionMetadata", query, as: Details.self), current == app,
                      let i = versions.firstIndex(where: { $0.id == id }), !found.displayVersion.isEmpty else { continue }
                versions[i].name = found.displayVersion
                versions[i].date = found.releaseDate.flatMap { ISO8601DateFormatter().date(from: $0) }
                Self.save(versions, app.id)
            }
            details = nil
        }
    }

    // MARK: Télécharger puis installer

    private static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Restauration", isDirectory: true)

    func install(_ version: RestoreVersion, of app: RestoreApp) async {
        guard downloading == nil else { return }
        downloading = version.id
        error = nil
        wanted = []
        // Solo reste actif pendant le téléchargement, même en arrière-plan.
        audio.start()
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            downloading = nil
            audio.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        // Un dossier par version : un téléchargement coupé reprend où il en était, les autres sont effacés.
        let files = FileManager.default
        let target = Self.folder.appendingPathComponent(version.id, isDirectory: true)
        for old in (try? files.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent != version.id {
            try? files.removeItem(at: old)
        }
        do {
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            AppModel.shared.append("App Store : téléchargement de « \(app.name) » \(version.name ?? version.id)…")
            let request = Download(appId: app.id, bundleId: app.bundleID, versionId: version.id, outputDirectory: target.path)
            let package = try await tracked("download", request, as: Package.self)
            let icon = target.appendingPathComponent("icone.png")
            if let url = app.icon, let data = try? await URLSession.shared.data(from: url).0 { try? data.write(to: icon) }
            let window = DirectInstall(name: app.name, bundleID: package.bundleId, version: package.displayVersion, ipa: URL(fileURLWithPath: package.path),
                                       iconURL: files.fileExists(atPath: icon.path) ? icon : nil, isTrial: false, fromAppStore: true)
            if try await window.run() == .installed { try? files.removeItem(at: target) }
        } catch let problem as RestoreError where problem.kind == "cancelled" {
            AppModel.shared.append("App Store : téléchargement arrêté.")
        } catch let problem as RestoreError where problem.kind == "passwordTokenExpired" || problem.kind == "notSignedIn" {
            account = nil
            report(problem)
        } catch { report(error) }
    }

    func cancel() { operation?.cancel() }

    // MARK: Interne

    private func report(_ problem: Error) {
        error = problem.localizedDescription
        AppModel.shared.append("App Store, erreur : \(problem.localizedDescription)")
    }

    /// Lance une demande longue en suivant son avancée.
    private func tracked<Value: Decodable>(_ method: String, _ arguments: some Encodable, as type: Value.Type) async throws -> Value {
        let operation = RestoreOperation()
        self.operation = operation
        progress = RestoreProgress(phase: "preparing", done: 0, total: 0)
        let watch = Task { [weak self] in
            while !Task.isCancelled {
                if let now = operation.progress, now.phase != "idle", self?.progress != now { self?.progress = now }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        defer {
            watch.cancel()
            progress = nil
            self.operation = nil
        }
        return try await RestoreCore.shared.call(method, arguments, as: type, operation: operation)
    }

    // MARK: Noms des versions

    private static func cacheURL(_ id: Int64) -> URL { RestoreCore.directory.appendingPathComponent("versions-\(id).json") }

    private static func cached(_ id: Int64) -> [String: RestoreVersion] {
        guard let data = try? Data(contentsOf: cacheURL(id)), let list = try? JSONDecoder().decode([RestoreVersion].self, from: data) else { return [:] }
        return Dictionary(list.filter { $0.name != nil }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private static func save(_ list: [RestoreVersion], _ id: Int64) {
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: cacheURL(id), options: .atomic) }
    }

    /// Historique public (apis.bilin.eu.org) : reçoit seulement le numéro de l'app sur l'App Store.
    private static func history(_ id: Int64) async -> [RestoreVersion] {
        guard let url = URL(string: "https://apis.bilin.eu.org/history/\(id)"), let root = try? await SourceClient.json(url) as? [String: Any],
              let rows = root["data"] as? [[String: Any]] else { return [] }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        return rows.compactMap { row in
            guard let id = row["external_identifier"], let name = row["bundle_version"] else { return nil }
            let date = (row["created_at"] ?? row["release_date"]) as? String
            return RestoreVersion(id: "\(id)", name: "\(name)", date: date.flatMap { format.date(from: String($0.prefix(10))) })
        }
    }
}

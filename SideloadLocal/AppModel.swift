import Foundation
import UIKit
import BackgroundTasks
import UserNotifications

/// Question posée à l'utilisateur pendant une opération (code 2FA, certificats).
struct Prompt: Identifiable {
    enum Kind { case twoFactor, certificates, appIDs }
    let id = UUID()
    let kind: Kind
    let text: String
    let answer: (String?) -> Void
}

/// Nouvelle version de Sideload Local publiée sur GitHub.
struct AppUpdate: Identifiable, Equatable {
    var id: String { version }
    let version: String
    let notes: String
    let ipaURL: URL
    let pageURL: URL?
    var size: Int64 = 0
}

struct DuplicateImport: Identifiable {
    let id = UUID()
    let new: SideloadedApp
    let existing: SideloadedApp
}

enum DuplicateChoice { case replace, keepBoth, cancel }

enum UpdatePhase: Equatable {
    case idle, checking, upToDate
    case available(AppUpdate)
    case downloading(Double)
    case ready(AppUpdate)
    case installing(AppUpdate)
    case failed(String)
}

struct UpdateLogLine: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let isError: Bool
}

/// Suit l'avancement d'un téléchargement (fraction 0…1).
final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in onProgress(progress.fractionCompleted) }
    }
}

struct AppIDItem: Identifiable, Hashable {
    let id: String
    let bundleID: String
    let name: String
    let expires: String
}

struct CertificateItem: Identifiable, Hashable {
    var id: String { serial }
    let serial: String
    let name: String
    let machine: String
    let expires: String
    let ours: Bool
}

@MainActor
final class AppModel: ObservableObject {
    /// Instance unique : partagée par l'interface, l'action Raccourcis et la tâche d'arrière-plan.
    static let shared = AppModel()

    /// Re-signature automatique (à l'ouverture et en arrière-plan).
    @Published var autoRefresh: Bool = UserDefaults.standard.object(forKey: "autoRefresh") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoRefresh, forKey: "autoRefresh"); scheduleBackgroundRefresh() }
    }
    /// Combien de jours avant l'expiration re-signer (1 = la veille).
    @Published var refreshDaysBefore: Int = UserDefaults.standard.object(forKey: "refreshDaysBefore") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(refreshDaysBefore, forKey: "refreshDaysBefore"); scheduleBackgroundRefresh() }
    }
    /// Résumé de la dernière re-signature automatique.
    @Published private(set) var lastAutoSummary = ""
    /// État de la mise à jour de Sideload Local (écran Mises à jour).
    @Published private(set) var updatePhase: UpdatePhase = .idle
    /// Dernière version trouvée sur GitHub, plus récente que celle installée (bannière verte).
    @Published private(set) var latestKnownUpdate: AppUpdate?
    /// Journal de la mise à jour, affiché dans l'écran Mises à jour.
    @Published private(set) var updateLog: [UpdateLogLine] = []
    @Published var showUpdates = false
    /// IPA importée alors que la même app est déjà dans la liste.
    @Published var duplicate: DuplicateImport?
    /// Fenêtre « Mise à jour disponible » (une fois par version).
    @Published var updateAlert: AppUpdate?
    private var lastUpdateCheck: Date?
    /// IPA téléchargée et vérifiée, prête à être appliquée.
    private var downloadedUpdate: SideloadedApp?
    private var autoRunning = false
    private var lastAutoAttempt: Date?
    @Published private(set) var appIDs: [AppIDItem] = []
    @Published private(set) var appIDsLeft: String?
    @Published private(set) var certificates: [CertificateItem] = []
    @Published private(set) var accountError: String?
    @Published private(set) var accountLoading = false
    @Published var apps: [SideloadedApp] = LibraryStore.load()
    @Published var deviceIP: String = UserDefaults.standard.string(forKey: "ip") ?? "10.7.0.1"
    @Published var anisetteURL: String = UserDefaults.standard.string(forKey: "anisette") ?? "https://ani.iloader.app"
    @Published private(set) var hasPairing = PairingStore.load() != nil
    @Published private(set) var appleID: String? = Credentials.email
    @Published private(set) var loggedIn = false
    @Published private(set) var busyApp: UUID?
    @Published private(set) var step = ""
    @Published private(set) var progress = 0.0
    @Published var prompt: Prompt?
    @Published var tab = 0
    @Published private(set) var loginError: String?
    @Published private(set) var log: [String] = []

    /// Journal détaillé (cœur Rust + interface), affiché dans Réglages › Journal.
    static var journalURL: URL { appSupport.appendingPathComponent("journal.log") }

    init() {
        sl_log_init(Self.journalURL.path)
        let info = Bundle.main.infoDictionary
        append("Sideload Local \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleIdentifier"] ?? "?")), iOS \(UIDevice.current.systemVersion)")
        loadMissingIcons()
        if let pending = UserDefaults.standard.string(forKey: "pendingSelfUpdate") {
            UserDefaults.standard.removeObject(forKey: "pendingSelfUpdate")
            let now = info?["CFBundleShortVersionString"] as? String ?? "?"
            append(now != pending ? "Sideload Local mis à jour : \(pending) → \(now)." : "Sideload Local réinstallé (\(now)).")
        }
        append("Appairage : \(hasPairing ? "présent" : "absent"), IP \(deviceIP), anisette \(anisetteURL), identifiant Apple : \(Credentials.email.map(Self.censor) ?? "aucun")")
    }

    /// « ya***@icloud.com » : le journal peut être partagé.
    static func censor(_ email: String) -> String {
        let parts = email.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return "***" }
        return "\(parts[0].prefix(2))***@\(parts[1])"
    }

    private lazy var engine = makeEngine()
    private var engineAnisetteURL = ""

    private func makeEngine() -> Engine {
        engineAnisetteURL = anisetteURL
        return Engine(dataDirectory: appSupport.appendingPathComponent("isideload", isDirectory: true), anisetteURL: anisetteURL)
    }

    /// Identifiant Apple tel qu'Apple l'attend : sans espaces, en minuscules.
    static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Retire le suffixe d'équipe (10 caractères A-Z/0-9) ajouté à la signature.
    static func baseBundleID(_ id: String) -> String {
        guard let dot = id.lastIndex(of: ".") else { return id }
        let suffix = id[id.index(after: dot)...]
        let isTeam = suffix.count == 10 && suffix.allSatisfy { ($0.isUppercase || $0.isNumber) && $0.isASCII }
        return isTeam ? String(id[..<dot]) : id
    }

    var isBusy: Bool { busyApp != nil }

    func append(_ line: String) {
        sl_log(line)
        log.append("\(Date().formatted(date: .omitted, time: .standard))  \(line)")
        if log.count > 80 { log.removeFirst(log.count - 80) }
    }

    // MARK: - Fichiers

    /// Icônes des apps ajoutées avant la version 1.3 : lues une fois dans leur IPA.
    private func loadMissingIcons() {
        let missing = apps.filter { $0.iconFile == nil }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) {
            var updated: [SideloadedApp] = []
            for var app in missing where LibraryStore.readInfo(&app) && app.iconFile != nil {
                updated.append(app)
            }
            guard !updated.isEmpty else { return }
            await MainActor.run {
                for app in updated {
                    if let i = self.apps.firstIndex(where: { $0.id == app.id }) { self.apps[i].iconFile = app.iconFile }
                }
                LibraryStore.save(self.apps)
            }
        }
    }

    func importPairing(_ url: URL) {
        do {
            try PairingStore.save(from: url)
            UserDefaults.standard.removeObject(forKey: "rpPort")
            hasPairing = true
            append("Fichier d'appairage importé.")
        } catch { append("Erreur : \(error.localizedDescription)") }
    }

    func importIPA(_ url: URL) {
        do {
            let app = try LibraryStore.importIPA(url)
            // Une nouvelle version de Sideload Local : mise à jour sur place, pas une app de plus.
            if isSelf(app) {
                append("IPA de Sideload Local : mise à jour sous l'identifiant actuel (\(selfBaseID)).")
                Task { await updateSelf(from: app) }
                return
            }
            // Déjà dans la liste : on demande s'il faut remplacer l'ancienne version.
            if let existing = apps.first(where: { isSameApp($0, app) }) {
                append("« \(app.name) » est déjà dans tes apps : remplacer ou garder les deux ?")
                duplicate = DuplicateImport(new: app, existing: existing)
                return
            }
            apps.insert(app, at: 0)
            LibraryStore.save(apps)
            append("IPA ajoutée : \(app.name)")
        } catch { append("Erreur : \(error.localizedDescription)") }
    }

    /// Même app : même identifiant d'origine, ou même identifiant installé (sans le suffixe d'équipe).
    private func isSameApp(_ a: SideloadedApp, _ b: SideloadedApp) -> Bool {
        if let x = a.sourceBundleID, let y = b.sourceBundleID, !x.isEmpty { return x == y }
        if let x = a.bundleID.map(Self.baseBundleID), let y = b.sourceBundleID { return x == y }
        return false
    }

    /// Réponse à la fenêtre « déjà dans tes apps ».
    func resolveDuplicate(_ choice: DuplicateChoice) {
        guard let dup = duplicate else { return }
        duplicate = nil
        switch choice {
        case .replace:
            guard busyApp != dup.existing.id, let index = apps.firstIndex(where: { $0.id == dup.existing.id }) else {
                append("Remplacement impossible pendant l'installation de cette app.")
                discard(dup.new)
                return
            }
            // On garde l'entrée (identifiant, date d'installation) et on change l'IPA.
            var updated = apps[index]
            try? FileManager.default.removeItem(at: updated.ipaURL)
            if let icon = updated.iconURL { try? FileManager.default.removeItem(at: icon) }
            updated.fileName = dup.new.fileName
            updated.iconFile = dup.new.iconFile
            updated.sourceBundleID = dup.new.sourceBundleID
            updated.name = dup.new.name
            apps[index] = updated
            LibraryStore.save(apps)
            append("« \(updated.name) » remplacée par la nouvelle version.")
            // Déjà sur l'iPhone : on installe tout de suite la nouvelle version par-dessus.
            if updated.installedAt != nil {
                Task { await install(updated) }
            }
        case .keepBoth:
            apps.insert(dup.new, at: 0)
            LibraryStore.save(apps)
            append("IPA ajoutée : \(dup.new.name)")
        case .cancel:
            discard(dup.new)
            append("Import annulé.")
        }
    }

    private func discard(_ app: SideloadedApp) {
        try? FileManager.default.removeItem(at: app.ipaURL)
        if let icon = app.iconURL { try? FileManager.default.removeItem(at: icon) }
    }

    func remove(_ app: SideloadedApp) {
        guard busyApp != app.id else { return }
        try? FileManager.default.removeItem(at: app.ipaURL)
        if let icon = app.iconURL { try? FileManager.default.removeItem(at: icon) }
        apps.removeAll { $0.id == app.id }
        LibraryStore.save(apps)
    }

    func saveSettings() {
        deviceIP = deviceIP.trimmingCharacters(in: .whitespacesAndNewlines)
        anisetteURL = anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if anisetteURL.isEmpty { anisetteURL = "https://ani.iloader.app" }
        UserDefaults.standard.set(deviceIP, forKey: "ip")
        UserDefaults.standard.set(anisetteURL, forKey: "anisette")
        // Nouveau serveur anisette : nouveau moteur (et nouvelle connexion) tout de suite.
        if anisetteURL != engineAnisetteURL, !isBusy {
            engine = makeEngine()
            loggedIn = false
            append("Serveur anisette : \(anisetteURL)")
        }
    }

    // MARK: - Compte Apple

    func login(email: String, password: String) async {
        guard !isBusy else { return }
        let email = Self.normalize(email)
        busyApp = UUID()
        defer { busyApp = nil; step = "" }
        do {
            try await signIn(email: email, password: password)
            Credentials.save(email: email, password: password)
            appleID = email
            loginError = nil
        } catch {
            loginError = error.localizedDescription
            report(error)
        }
    }

    func logout() {
        Credentials.delete()
        appleID = nil
        loggedIn = false
        append("Identifiant Apple oublié.")
    }

    private func signIn(email: String, password: String) async throws {
        step = "Connexion à l'identifiant Apple…"
        append("Connexion de \(Self.censor(email))…")
        try await engine.login(email: email, password: password, prompts: makePrompts())
        loggedIn = true
        append("Connecté.")
    }

    // MARK: - Compte développeur (identifiants d'app, certificats)

    private func account(_ what: String, _ work: () async throws -> Void) async {
        guard !isBusy else { return }
        busyApp = UUID()
        accountLoading = true
        accountError = nil
        defer { busyApp = nil; accountLoading = false; step = "" }
        do {
            try await ensureLoggedIn()
            try await work()
        } catch {
            accountError = error.localizedDescription
            append("Erreur (\(what)) : \(error.localizedDescription)")
        }
    }

    private func rows(_ text: String) -> [[String]] {
        text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    }

    func loadAppIDs() async {
        await account("identifiants d'app") {
            var items: [AppIDItem] = []
            for r in rows(try await engine.listAppIDs()) {
                if r.first == "restants", r.count >= 2 { appIDsLeft = r[1] }
                else if r.count >= 4 { items.append(AppIDItem(id: r[0], bundleID: r[1], name: r[2], expires: r[3])) }
            }
            appIDs = items
        }
    }

    func deleteAppID(_ item: AppIDItem) async {
        await account("suppression d'identifiant") {
            append("Suppression de l'identifiant \(item.bundleID)…")
            try await engine.deleteAppID(item.id)
            appIDs.removeAll { $0.id == item.id }
            append("Identifiant \(item.bundleID) supprimé.")
        }
    }

    func loadCertificates() async {
        await account("certificats") {
            certificates = rows(try await engine.listCertificates()).compactMap { r in
                r.count >= 5 ? CertificateItem(serial: r[0], name: r[1], machine: r[2], expires: r[3], ours: r[4] == "1") : nil
            }
        }
    }

    func revoke(_ cert: CertificateItem) async {
        await account("révocation") {
            append("Révocation du certificat de « \(cert.machine) »…")
            try await engine.revokeCertificate(cert.serial)
            certificates.removeAll { $0.serial == cert.serial }
            append("Certificat de « \(cert.machine) » révoqué.")
        }
    }

    // MARK: - Installation

    /// Signe et installe (ou re-signe) une app de la bibliothèque.
    /// Identifiant (sans le suffixe d'équipe) sous lequel Sideload Local est installé.
    var selfBaseID: String { Self.baseBundleID(Bundle.main.bundleIdentifier ?? "") }

    /// Vrai si cette IPA est Sideload Local lui-même (version d'origine ou déjà installée).
    func isSelf(_ app: SideloadedApp) -> Bool {
        let original = Bundle.main.object(forInfoDictionaryKey: "SLBaseBundleIdentifier") as? String
        let ids = [app.sourceBundleID, app.bundleID.map(Self.baseBundleID)].compactMap { $0 }
        return ids.contains { $0 == selfBaseID || $0 == original }
    }

    /// Installe une nouvelle IPA de Sideload Local par-dessus l'app actuelle, sous le
    /// même identifiant : pas de deuxième copie, pas de nouvel identifiant consommé.
    /// iOS ferme l'app à la fin de l'installation : c'est normal.
    @discardableResult
    func updateSelf(from app: SideloadedApp) async -> Bool {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        if isBusy { append("Une installation est en cours : rajoute l'IPA de Sideload Local quand elle est finie.") }
        let ok = await run(UUID()) {
            let dir = try await self.engine.prepareApp(app.ipaURL, bundleID: self.selfBaseID)
            UserDefaults.standard.set(current, forKey: "pendingSelfUpdate")
            self.append("Mise à jour de Sideload Local… (l'app va se fermer)")
            _ = try await self.signAndInstall(dir, reuse: self.selfBaseID)
        }
        // On n'arrive ici que si iOS n'a pas fermé l'app (échec ou installation différée).
        if !ok { UserDefaults.standard.removeObject(forKey: "pendingSelfUpdate") }
        try? FileManager.default.removeItem(at: app.ipaURL)
        if let icon = app.iconURL { try? FileManager.default.removeItem(at: icon) }
        apps.removeAll { $0.id == app.id }
        LibraryStore.save(apps)
        return ok
    }

    @discardableResult
    func install(_ app: SideloadedApp) async -> Bool {
        if isSelf(app) { return await updateSelf(from: app) }
        return await run(app.id) {
            let reuse = app.bundleID.map(Self.baseBundleID)
            let (bundleID, name) = try await self.signAndInstall(app.ipaURL, reuse: reuse)
            if let index = self.apps.firstIndex(where: { $0.id == app.id }) {
                self.apps[index].bundleID = bundleID
                if !name.isEmpty { self.apps[index].name = name }
                self.apps[index].installedAt = Date()
                LibraryStore.save(self.apps)
            }
            self.append("Installée : \(name.isEmpty ? app.name : name) (\(bundleID))")
        }
    }

    /// Re-signe Sideload Local lui-même pour 7 jours de plus. iOS ferme l'app à la fin.
    @discardableResult
    func refreshSelf() async -> Bool {
        await run(UUID()) {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("self/SideloadLocal.app")
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: copy)
            // Remet l'identifiant d'origine : la signature y rajoute l'équipe, comme la première fois.
            // On garde l'identifiant actuel sans le suffixe d'équipe : c'est celui déjà
            // créé sur le compte (même s'il a été emprunté à une autre app), donc pas
            // de nouvel identifiant d'app consommé.
            let infoURL = copy.appendingPathComponent("Info.plist")
            guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any] else {
                throw EngineError(message: "Info.plist de Sideload Local illisible.")
            }
            let current = info["CFBundleIdentifier"] as? String ?? ""
            let base = Self.baseBundleID(current)
            info["CFBundleIdentifier"] = base != current ? base : (info["SLBaseBundleIdentifier"] as? String ?? current)
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: infoURL)
            self.append("Re-signature de Sideload Local (\(info["CFBundleIdentifier"] ?? "?"))… (l'app va se fermer)")
            _ = try await self.signAndInstall(copy, reuse: base)
        }
    }

    /// Date d'expiration du profil de Sideload Local (lue dans embedded.mobileprovision).
    var selfExpiresAt: Date? { Self.provisioningExpiry }

    private static let provisioningExpiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    /// Vrai si le travail a réussi.
    private func run(_ id: UUID, _ work: @escaping () async throws -> Void) async -> Bool {
        guard !isBusy else { return false }
        guard hasPairing else { append("Importe d'abord GPSLocal-iPhone.plist (Réglages)."); return false }
        busyApp = id
        progress = 0
        let task = UIApplication.shared.beginBackgroundTask(withName: "install")
        defer {
            busyApp = nil
            step = ""
            UIApplication.shared.endBackgroundTask(task)
        }
        do {
            try await ensureLoggedIn()
            try await work()
            return true
        } catch {
            report(error)
            lastError = error.localizedDescription
            return false
        }
    }

    private var lastError = ""

    private func ensureLoggedIn() async throws {
        if loggedIn { return }
        guard let stored = Credentials.email, let password = Credentials.password(for: stored) else {
            tab = 1
            throw EngineError(message: "Connecte-toi d'abord à ton identifiant Apple.")
        }
        let email = Self.normalize(stored)
        if email != stored {
            // Ancien enregistrement avec majuscules ou espaces : on le corrige.
            Credentials.save(email: email, password: password)
            appleID = email
        }
        try await signIn(email: email, password: password)
    }

    /// `reuse` : identifiant d'app déjà utilisé par cette app, choisi d'office s'il
    /// faut en réutiliser un (sinon la question est posée à chaque re-signature).
    private func signAndInstall(_ ipa: URL, reuse: String? = nil) async throws -> (String, String) {
        guard let pairing = PairingStore.load() else { throw EngineError(message: "Fichier d'appairage absent.") }
        saveSettings()
        let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "rpPort")) ?? 0
        let known = saved != 0 ? saved : PairingStore.defaultPort(pairing)
        do {
            return try await engine.install(ipa: ipa, pairing: pairing, ip: deviceIP, port: known, prompts: makePrompts(reuse: reuse))
        } catch let error as EngineError where error.message.contains("Tunnel Remote Pairing") {
            // Le port a peut-être changé (redémarrage) : on cherche par Bonjour.
            for port in await RemotePairingDiscovery.ports() where port != known {
                append("Essai du port \(port)…")
                if let result = try? await engine.install(ipa: ipa, pairing: pairing, ip: deviceIP, port: port, prompts: makePrompts(reuse: reuse)) {
                    UserDefaults.standard.set(Int(port), forKey: "rpPort")
                    return result
                }
            }
            throw error
        }
    }

    private func report(_ error: Error) {
        let text = error.localizedDescription
        append("Erreur : \(text)")
        if text.contains("PermissionDenied") || text.contains("not permitted") {
            append("→ Autorise Sideload Local dans Réglages › Confidentialité et sécurité › Réseau local.")
        } else if text.contains("Tunnel Remote Pairing") {
            append("→ Vérifie que LocalDevVPN est connecté (adresse 10.7.0.1) et que le fichier d'appairage est le dernier créé.")
        } else if text.contains("anisette") || text.contains("provision") {
            append("→ Le serveur anisette est injoignable : un profil DNS, un bloqueur ou un contrôle parental le bloque peut-être. Essaie un autre serveur dans Réglages (ex. https://ani.sidestore.io) ou désactive le filtre.")
        } else if text.contains("Vérification de l'appairage") {
            append("→ L'iPhone ne fait plus confiance à ce fichier d'appairage (réinitialisation, mise à jour, autre ordinateur). Branche l'iPhone, touche « Se fier », refais GPSLocal-iPhone.plist avec gpslocal-pair puis importe-le dans Réglages.")
        } else if text.contains("-20970") || text.contains("-22406") {
            append("→ Apple refuse l'identifiant ou le mot de passe. Vérifie le mot de passe (pas un mot de passe d'app) et l'adresse e-mail complète.")
            loggedIn = false
        } else if text.contains("Connexion à l'identifiant Apple") {
            append("→ Vérifie l'identifiant et le mot de passe dans l'onglet Compte.")
            loggedIn = false
        } else if text.contains("maximum number of installed apps") {
            append("→ Compte gratuit : 3 apps installées au maximum sur l'iPhone. Supprime de l'écran d'accueil une app installée avec ce compte, puis réessaie.")
        } else if text.contains("identifiant d'app disponible") {
            append("→ Supprime une app de Sideload Local dont tu n'as plus besoin et réinstalle à la place, ou attends la date indiquée.")
        } else if text.contains("Session développeur") {
            loggedIn = false // la session a peut-être expiré : nouvelle connexion au prochain essai
        }
    }

    // MARK: - Questions posées par le cœur

    /// Relie les rappels du cœur Rust (fil d'arrière-plan) à l'interface.
    private func makePrompts(reuse: String? = nil) -> EnginePrompts {
        let prompts = EnginePrompts()
        prompts.progress = { [weak self] text, fraction in
            DispatchQueue.main.async {
                if self?.step != text { self?.append("Étape : \(text)"); self?.updateStepChanged(text) }
                self?.step = text
                self?.progress = fraction
            }
        }
        prompts.twoFactor = { [weak self] info in self?.ask(.twoFactor, info) }
        prompts.certificates = { [weak self] list in self?.ask(.certificates, list) }
        prompts.appIDs = { [weak self] list in
            // L'app utilise déjà un identifiant de la liste : on le reprend sans demander.
            if let reuse, list.split(separator: "\n").contains(where: { $0.split(separator: "\t").first.map(String.init) == reuse }) {
                DispatchQueue.main.async { self?.append("Identifiant d'app réutilisé : \(reuse)") }
                return reuse
            }
            return self?.ask(.appIDs, list)
        }
        return prompts
    }

    /// Appelé hors du fil principal : affiche la question et attend la réponse.
    nonisolated private func ask(_ kind: Prompt.Kind, _ text: String) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var answer: String?
        DispatchQueue.main.async {
            // En arrière-plan personne ne peut répondre : on annule et on prévient.
            if UIApplication.shared.applicationState == .background {
                self.append("Question \(kind) en arrière-plan : annulée")
                Self.notify("Sideload Local a besoin de toi",
                            kind == .twoFactor ? "Apple demande un code de validation : ouvre Sideload Local et re-signe tes apps."
                                               : "Ouvre Sideload Local pour terminer la re-signature.")
                answer = nil
                semaphore.signal()
                return
            }
            self.append("Question affichée : \(kind)")
            self.prompt = Prompt(kind: kind, text: text) { value in
                DispatchQueue.main.async { self.append(value == nil ? "Réponse : annulé" : "Réponse donnée") }
                answer = value
                semaphore.signal()
            }
        }
        semaphore.wait()
        return answer
    }

    // MARK: - Re-signature automatique

    static let backgroundTaskID = "local.sideloadlocal.refresh"

    enum Trigger: String { case open = "ouverture de l'app", shortcut = "Raccourcis", background = "arrière-plan", manual = "bouton" }

    /// Date à partir de laquelle une app qui expire à `expires` est re-signée.
    func refreshDate(_ expires: Date) -> Date { expires.addingTimeInterval(-Double(refreshDaysBefore) * 86_400) }

    var appsToRefresh: [SideloadedApp] {
        // Sideload Local lui-même est re-signé à part, en dernier.
        apps.filter { app in !isSelf(app) && (app.expiresAt.map { refreshDate($0) <= Date() } ?? false) }
    }

    var selfNeedsRefresh: Bool { selfExpiresAt.map { refreshDate($0) <= Date() } ?? false }

    /// Prochaine re-signature prévue (apps installées et Sideload Local).
    var nextAutoRefresh: Date? {
        ([selfExpiresAt] + apps.map(\.expiresAt)).compactMap { $0 }.map(refreshDate).min()
    }

    /// Re-signe ce qui expire bientôt, puis Sideload Local lui-même en dernier
    /// (iOS ferme l'app pendant sa propre mise à jour). Vrai si tout a réussi.
    @discardableResult
    func autoRefreshNow(_ trigger: Trigger) async -> Bool {
        if trigger == .open || trigger == .background {
            guard autoRefresh else { return true }
        }
        if trigger == .open, let last = lastAutoAttempt, Date().timeIntervalSince(last) < 15 * 60 { return true }
        guard !autoRunning, !isBusy else { lastAutoSummary = "Une opération est déjà en cours."; return false }
        guard hasPairing, Credentials.email != nil else {
            lastAutoSummary = "Importe le fichier d'appairage et connecte ton identifiant Apple d'abord."
            if trigger != .open { append(lastAutoSummary) }
            return false
        }
        let due = appsToRefresh
        let selfDue = selfNeedsRefresh
        guard !due.isEmpty || selfDue else {
            lastAutoSummary = "Rien à re-signer pour l'instant."
            if trigger != .open { append(lastAutoSummary) }
            scheduleBackgroundRefresh()
            return true
        }
        lastAutoAttempt = Date()
        autoRunning = true
        defer { autoRunning = false; scheduleBackgroundRefresh() }
        append("Re-signature automatique (\(trigger.rawValue)) : \(due.count) app(s)\(selfDue ? " + Sideload Local" : "")")

        var done: [String] = []
        for app in due {
            guard await install(app) else {
                lastAutoSummary = "Échec pour \(app.name) : \(lastError)"
                Self.notify("Re-signature impossible", "\(app.name) : \(lastError)")
                return false
            }
            done.append(app.name)
        }
        lastAutoSummary = done.isEmpty ? "" : "Re-signée(s) : \(done.joined(separator: ", "))."
        if selfDue {
            if UIApplication.shared.applicationState != .active {
                Self.notify("Sideload Local re-signé", (lastAutoSummary + " Sideload Local se met à jour.").trimmingCharacters(in: .whitespaces))
            }
            // Si tout va bien, iOS ferme l'app ici.
            guard await refreshSelf() else {
                lastAutoSummary += " Échec pour Sideload Local : \(lastError)"
                Self.notify("Re-signature de Sideload Local impossible", lastError)
                return false
            }
        } else if UIApplication.shared.applicationState != .active {
            Self.notify("Apps re-signées", lastAutoSummary)
        }
        return true
    }

    /// À appeler au lancement, avant la fin du démarrage de l'app.
    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: nil) { task in
            let work = Task { @MainActor in
                let ok = await AppModel.shared.autoRefreshNow(.background)
                task.setTaskCompleted(success: ok)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    /// Demande à iOS de lancer la re-signature en arrière-plan à la prochaine échéance.
    func scheduleBackgroundRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
        guard autoRefresh, let next = nextAutoRefresh else { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = max(next, Date().addingTimeInterval(15 * 60))
        do { try BGTaskScheduler.shared.submit(request) } catch { append("Arrière-plan non planifié : \(error.localizedDescription)") }
    }

    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    nonisolated static func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }


    // MARK: - Mises à jour depuis GitHub

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Dépôt GitHub (« propriétaire/nom ») : mises à jour et crédits. Dans Info.plist.
    static var repository: String {
        Bundle.main.object(forInfoDictionaryKey: "SLUpdateRepository") as? String ?? ""
    }

    /// Auteur affiché dans les crédits : le propriétaire du dépôt GitHub.
    static var author: String { String(repository.split(separator: "/").first ?? "") }

    /// Vrai si `a` est une version plus récente que `b` (1.10 > 1.9, 1.3.1 > 1.3).
    static func isNewer(_ a: String, than b: String) -> Bool {
        let parse = { (v: String) in v.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let x = parse(a), y = parse(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    var isUpdating: Bool {
        switch updatePhase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    private func logUpdate(_ text: String, error: Bool = false) {
        updateLog.append(UpdateLogLine(text: text, isError: error))
        if updateLog.count > 200 { updateLog.removeFirst(updateLog.count - 200) }
        append((error ? "Mise à jour, erreur : " : "Mise à jour : ") + text)
    }

    /// Regarde la dernière release GitHub. `manual` : bouton « Rechercher » ; sinon au plus
    /// une fois toutes les 6 h (à l'ouverture de l'app).
    func checkForUpdate(manual: Bool = false) async {
        guard !Self.repository.isEmpty, !isUpdating else { return }
        if case .ready = updatePhase { return }
        if !manual, let last = lastUpdateCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
        lastUpdateCheck = Date()
        if manual {
            updatePhase = .checking
            logUpdate("Recherche d'une mise à jour sur GitHub…")
        }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("SideloadLocal/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw EngineError(message: "GitHub a répondu \(status)") }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]],
                  let asset = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }),
                  let link = asset["browser_download_url"] as? String, let ipaURL = URL(string: link), ipaURL.scheme == "https"
            else { throw EngineError(message: "la dernière release n'a pas d'IPA") }
            let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            guard Self.isNewer(version, than: Self.currentVersion) else {
                latestKnownUpdate = nil
                updatePhase = .upToDate
                if manual { logUpdate("Tu as déjà la dernière version (\(Self.currentVersion)).") }
                return
            }
            let update = AppUpdate(version: version, notes: (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                   ipaURL: ipaURL, pageURL: (json["html_url"] as? String).flatMap(URL.init(string:)),
                                   size: asset["size"] as? Int64 ?? (asset["size"] as? Int).map(Int64.init) ?? 0)
            latestKnownUpdate = update
            updatePhase = .available(update)
            logUpdate("Mise à jour disponible : \(Self.currentVersion) → \(version).")
            // Fenêtre une seule fois par version (la bannière verte reste).
            if !manual, UserDefaults.standard.string(forKey: "alertedVersion") != version {
                UserDefaults.standard.set(version, forKey: "alertedVersion")
                updateAlert = update
            }
        } catch {
            if manual {
                updatePhase = .failed("Recherche impossible : \(error.localizedDescription)")
                logUpdate("Recherche impossible : \(error.localizedDescription)", error: true)
            } else {
                append("Recherche de mise à jour : \(error.localizedDescription)")
            }
        }
    }

    /// Étape 1 : télécharge l'IPA (barre de progression) et vérifie que c'est Sideload Local.
    func downloadUpdate(_ update: AppUpdate) async {
        guard !isUpdating else { return }
        guard !isBusy else { logUpdate("Une installation est en cours : réessaie quand elle est finie.", error: true); return }
        updatePhase = .downloading(0)
        logUpdate("Téléchargement de Sideload Local \(update.version)…")
        do {
            let delegate = DownloadProgress { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .downloading = self.updatePhase else { return }
                    self.updatePhase = .downloading(fraction)
                }
            }
            let (temp, response) = try await URLSession.shared.download(from: update.ipaURL, delegate: delegate)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw EngineError(message: "GitHub a répondu \(status)") }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("SideloadLocal-\(update.version).ipa")
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: temp, to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
            logUpdate("Téléchargée (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))).")
            let app = try LibraryStore.importIPA(file)
            // Sécurité : on n'installe par-dessus l'app que si c'est bien Sideload Local.
            guard isSelf(app) else {
                try? FileManager.default.removeItem(at: app.ipaURL)
                if let icon = app.iconURL { try? FileManager.default.removeItem(at: icon) }
                throw EngineError(message: "l'IPA téléchargée n'est pas Sideload Local (\(app.sourceBundleID ?? "?"))")
            }
            if let old = downloadedUpdate { try? FileManager.default.removeItem(at: old.ipaURL) }
            downloadedUpdate = app
            logUpdate("Vérifiée : c'est bien Sideload Local. Touche « Redémarrer » pour appliquer.")
            updatePhase = .ready(update)
        } catch {
            updatePhase = .failed("Téléchargement impossible : \(error.localizedDescription)")
            logUpdate("Téléchargement impossible : \(error.localizedDescription)", error: true)
        }
    }

    /// Étape 2 (« Redémarrer ») : signe et installe la nouvelle version par-dessus l'app.
    /// iOS ferme alors l'app ; on la rouvre et la nouvelle version est en place.
    func applyUpdate() async {
        guard case let .ready(update) = updatePhase, let app = downloadedUpdate else { return }
        guard !isBusy else { logUpdate("Une installation est en cours : réessaie quand elle est finie.", error: true); return }
        updatePhase = .installing(update)
        logUpdate("Installation de la version \(update.version)…")
        if await updateSelf(from: app) {
            downloadedUpdate = nil
            logUpdate("Version \(update.version) installée. Redémarrage de Sideload Local…")
            // iOS ferme normalement l'app tout seul ; sinon on la ferme : rouvre-la.
            UserDefaults.standard.synchronize()
            try? await Task.sleep(for: .seconds(1.5))
            exit(0)
        } else {
            downloadedUpdate = nil
            updatePhase = .failed("Installation impossible : \(lastError)")
            logUpdate("Installation impossible : \(lastError)", error: true)
            if lastError.contains("Tunnel") || lastError.contains("appairage") {
                logUpdate("Vérifie que LocalDevVPN est connecté, puis réessaie.", error: true)
            }
        }
    }

    /// Ouvre l'écran Mises à jour (onglet Réglages).
    func openUpdates() {
        tab = 2
        showUpdates = true
    }

    /// Recommence après un échec.
    func retryUpdate() async {
        if let update = latestKnownUpdate { await downloadUpdate(update) } else { await checkForUpdate(manual: true) }
    }

    /// Appelé par le cœur pendant l'installation : recopie les étapes dans le journal.
    func updateStepChanged(_ step: String) {
        if case .installing = updatePhase { logUpdate(step) }
    }

}

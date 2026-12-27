import SwiftUI
import WebKit

// MARK: - Lecture d'une IPA à distance

/// Fiche d'une IPA lue sur Internet sans la télécharger.
struct RemoteDetails {
    let name: String
    let bundleID: String
    let version: String
    /// Bibliothèques ajoutées à l'app (voir `InjectedTweaks`).
    let files: [String]
    let icon: URL?
    let size: Int64
}

actor RemoteIPA {
    static let shared = RemoteIPA()

    private var done: [URL: RemoteDetails] = [:]
    private var running: [URL: Task<RemoteDetails?, Never>] = [:]
    private var slots = 3
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Nil si le serveur ne sait pas envoyer un morceau de fichier, ou si ce n'est pas une IPA.
    func details(_ url: URL) async -> RemoteDetails? {
        // Un fichier Telegram se lit avec le compte, s'il y en a un.
        if TelegramLink.isTelegram(url), await !TelegramModel.shared.connected { return nil }
        if let known = done[url] { return known }
        if let task = running[url] { return await task.value }
        let task = Task { () -> RemoteDetails? in
            await enter()
            let result = try? await Self.read(url)
            leave()
            return result
        }
        running[url] = task
        let result = await task.value
        running[url] = nil
        if let result { done[url] = result }
        return result
    }

    /// Trois lectures à la fois au plus.
    private func enter() async {
        if slots > 0 { slots -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func leave() {
        if waiting.isEmpty { slots += 1 } else { waiting.removeFirst().resume() }
    }

    private static func read(_ url: URL) async throws -> RemoteDetails? {
        // La taille d'abord : le stockage de GitHub refuse « les N derniers octets » (bytes=-N).
        let total = try await part(url, range: "bytes=0-0", limit: 1).1
        guard total > 0 else { return nil }
        let tail = try await part(url, range: "bytes=\(max(0, total - RemoteZip.tailSize))-\(total - 1)", limit: RemoteZip.tailSize).0
        let pieces = try await RemoteZip.pieces(tail: tail, total: total) { range in
            try await part(url, range: "bytes=\(range.lowerBound)-\(range.upperBound - 1)", limit: range.count).0
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fiche-\(UUID().uuidString).ipa")
        defer { try? FileManager.default.removeItem(at: file) }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return nil }
        let handle = try FileHandle(forWritingTo: file)
        // Les trous ne prennent pas de place sur l'iPhone.
        try handle.truncate(atOffset: UInt64(total))
        for piece in pieces {
            try handle.seek(toOffset: UInt64(piece.offset))
            try handle.write(contentsOf: piece.data)
        }
        try handle.close()
        let icon = file.deletingPathExtension().appendingPathExtension("png")
        guard let info = readIPADetails(file, iconURL: icon) else { return nil }
        return RemoteDetails(name: info.name, bundleID: info.bundleID, version: info.version, files: info.fingerprint,
                             icon: FileManager.default.fileExists(atPath: icon.path) ? icon : nil, size: Int64(total))
    }

    /// Un morceau du fichier et la taille totale. S'arrête si le serveur veut tout envoyer.
    private static func part(_ url: URL, range: String, limit: Int) async throws -> (Data, Int) {
        if TelegramLink.isTelegram(url) {
            let ends = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            guard ends.count == 2 else { throw RemoteZip.Problem.unreadable }
            return try await TelegramModel.shared.read(url, ends[0]..<(ends[1] + 1))
        }
        var request = URLRequest(url: url)
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await SourceClient.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }) else {
            bytes.task.cancel()
            throw RemoteZip.Problem.unreadable
        }
        var data = Data()
        data.reserveCapacity(limit)
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit { bytes.task.cancel(); throw RemoteZip.Problem.tooBig }
        }
        return (data, total)
    }
}

// MARK: - Page affichée par JavaScript

/// Ouvre la page dans le moteur de Safari, sans l'afficher : certains sites sont vides sans JavaScript.
@MainActor
final class PageRenderer: NSObject, WKNavigationDelegate {
    private var finished: CheckedContinuation<Void, Never>?

    func html(_ url: URL) async -> String? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        view.navigationDelegate = self
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            self?.finish()
        }
        await withCheckedContinuation { continuation in
            finished = continuation
            view.load(URLRequest(url: url))
        }
        timeout.cancel()
        // Le temps que la page remplisse sa liste.
        try? await Task.sleep(for: .seconds(2.5))
        let result = try? await view.evaluateJavaScript("document.documentElement.outerHTML")
        view.navigationDelegate = nil
        return result as? String
    }

    private func finish() {
        finished?.resume()
        finished = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
}

// MARK: - Recherche des liens

/// Cherche tout ce qu'une adresse contient : sources, apps et fichiers de tweaks.
@MainActor
final class LinkScanner {
    private(set) var sources: [(link: String, catalog: SourceClient.Catalog)] = []
    /// Apps qui ne viennent d'aucune source : fichiers .ipa et dépôts GitHub.
    private(set) var apps: [StoreApp] = []
    private(set) var tweaks: [URL] = []
    var problem: String?
    /// Nom du canal ou de la page, s'il est connu.
    var title: String?
    private let link: String
    let step: (LocalizedStringKey) -> Void
    private var known = Set<URL>()

    init(link: String, step: @escaping (LocalizedStringKey) -> Void) {
        self.link = link
        self.step = step
    }

    var isEmpty: Bool { apps.isEmpty && sources.isEmpty && tweaks.isEmpty }

    func scan(_ url: URL) async {
        if TelegramLink.isTelegram(url) { return await scanTelegram(url) }
        step("Lecture de la page…")
        var pages: [URL] = []
        do {
            let page = try await Self.fetch(url)
            if Self.isJSON(page.data) {
                await resolve(LinkGrabber.Found(sources: [url]))
                if !isEmpty { return }
            }
            let found = LinkGrabber.read(String(decoding: page.data, as: UTF8.self), base: page.url)
            pages = found.pages
            step("Vérification des liens…")
            await resolve(found)
        } catch {
            problem = error.localizedDescription
        }
        if isEmpty {
            step("Ouverture de la page comme dans Safari…")
            if let html = await PageRenderer().html(url) {
                let found = LinkGrabber.read(html, base: url)
                pages += found.pages.filter { !pages.contains($0) }
                await resolve(found)
            }
        }
        if isEmpty, !pages.isEmpty {
            step("Recherche dans les autres pages du site…")
            await resolve(await Self.follow(pages))
        }
    }

    private func scanTelegram(_ url: URL) async {
        guard let channel = TelegramLink(url) else {
            problem = String(localized: "Ce lien ne donne pas le nom du canal. Si c'est une invitation, rejoins-le dans Telegram, puis connecte-toi avec Telegram dans Sources.")
            return
        }
        let posts = await readTelegram(channel)
        guard !posts.isEmpty else { return }
        let name = title ?? (channel.isPrivate ? "Telegram" : "@" + channel.channel)
        title = name
        add(Self.apps(posts, channel: channel, link: link, name: name))
        // Liens vers des sites, des sources ou des dépôts, écrits dans les messages.
        var found = LinkGrabber.Found()
        for post in posts { found.merge(LinkGrabber.read(([post.text] + post.links.map { "\"\($0)\"" }).joined(separator: "\n"), base: url)) }
        found.pages = []
        step("Vérification des liens…")
        await resolve(found)
        if isEmpty { problem = String(localized: "Aucune app trouvée dans les derniers messages de ce canal.") }
    }

    /// Vérifie chaque lien trouvé.
    private func resolve(_ found: LinkGrabber.Found) async {
        for url in found.tweaks where !tweaks.contains(url) { tweaks.append(url) }
        for (url, catalog) in await inParallel(Array(found.sources.prefix(12)), { try? await SourceClient.catalog($0) }) {
            let source = url.absoluteString
            guard let catalog, !catalog.apps.isEmpty, !sources.contains(where: { $0.link == source }) else { continue }
            sources.append((source, catalog))
            for app in catalog.apps { known.formUnion(app.versions.map(\.url)) }
        }
        let releases = await inParallel(Array(found.repositories.prefix(8))) { repository -> SourceVersions? in
            let name = repository.split(separator: "/").last.map(String.init) ?? repository
            return try? await SourceClient.githubVersions(repo: repository, appName: name)
        }
        for (repository, result) in releases {
            let parts = repository.split(separator: "/").map(String.init)
            guard let versions = result?.versions, !versions.isEmpty, parts.count == 2 else { continue }
            let latest = versions.first { !$0.prerelease } ?? versions[0]
            let app = SourceClient.CatalogApp(bundleID: latest.url.absoluteString, name: parts[1], developer: parts[0], subtitle: "",
                                              iconURL: URL(string: "https://github.com/\(parts[0]).png"), versions: [latest], about: latest.notes)
            add([StoreApp(app: app, link: link, sourceName: "GitHub", featured: false, repository: repository)])
        }
        var files = found.apps
        for manifest in found.manifests.prefix(20) {
            if let data = try? await Self.fetch(manifest).data, let url = LinkGrabber.package(inManifest: data) { files.append(url) }
        }
        add(files.prefix(100).map { url in
            let part = url.pathComponents.last { $0.lowercased().hasSuffix(".ipa") || $0.lowercased().hasSuffix(".tipa") } ?? url.lastPathComponent
            let name = (part as NSString).deletingPathExtension
            let version = AvailableVersion(version: "", url: url, notes: "", size: 0, sourceName: url.host ?? "")
            let app = SourceClient.CatalogApp(bundleID: url.absoluteString, name: name, developer: url.host ?? "", subtitle: "", iconURL: nil, versions: [version])
            return StoreApp(app: app, link: link, sourceName: url.host ?? "", featured: false, isFile: true)
        })
    }

    /// Un même fichier peut être dans la page et dans sa source : une seule fois, celle de la source.
    private func add(_ new: [StoreApp]) {
        apps += new.filter { item in item.app.versions.first.map { known.insert($0.url).inserted } ?? false }
    }

    private nonisolated static func follow(_ pages: [URL]) async -> LinkGrabber.Found {
        // D'abord les pages dont l'adresse parle d'apps ou de téléchargement.
        let words = ["ipa", "app", "download", "repo", "source", "release", "telecharg"]
        let sorted = pages.filter { url in words.contains { url.path.lowercased().contains($0) } } + pages
        var chosen: [URL] = []
        for page in sorted where !chosen.contains(page) && chosen.count < 12 { chosen.append(page) }
        let read = await inParallel(chosen) { page -> LinkGrabber.Found in
            guard let result = try? await fetch(page) else { return LinkGrabber.Found() }
            return LinkGrabber.read(String(decoding: result.data, as: UTF8.self), base: result.url)
        }
        var all = LinkGrabber.Found()
        for (_, found) in read { all.merge(found) }
        return all
    }

    /// Lit une page (5 Mo au plus) ; rend aussi son adresse après les redirections.
    nonisolated static func fetch(_ url: URL) async throws -> (data: Data, url: URL) {
        let (bytes, response) = try await SourceClient.session.bytes(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let host = url.host ?? "?"
        guard (200..<300).contains(status), response.expectedContentLength < 40_000_000 else {
            bytes.task.cancel()
            throw EngineError(message: status == 403 || status == 429 || status == 503
                              ? String(localized: "\(host) refuse la lecture automatique de cette page.") : "\(host) a répondu \(status)")
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= 5_000_000 { bytes.task.cancel(); break }
        }
        return (data, response.url ?? url)
    }

    private static func isJSON(_ data: Data) -> Bool {
        data.first { !" \n\r\t".utf8.contains($0) && $0 < 0x80 } == UInt8(ascii: "{")
    }
}

// MARK: - Pages gardées

/// Apps trouvées sur une page web, gardées sur l'iPhone : une page n'est relue qu'à la demande
/// ou une fois par jour.
struct SavedPage: Codable {
    let link: String
    var name: String
    var apps: [StoreApp]
    var tweaks: [URL]
    var date: Date
    /// Façon de lire la page : une ancienne est relue.
    var format: Int? = SavedPage.current

    static let current = 2
    var isOld: Bool { format != Self.current && URL(string: link).map(TelegramLink.isTelegram) == true }
}

enum PageStore {
    private static var directory: URL {
        let url = appSupport.appendingPathComponent("Pages", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var index: URL { directory.appendingPathComponent("pages.json") }

    static func load() -> [String: SavedPage] {
        guard let data = try? Data(contentsOf: index), let list = try? JSONDecoder().decode([SavedPage].self, from: data) else { return [:] }
        var pages: [String: SavedPage] = [:]
        for var page in list {
            // Le dossier de l'app change d'adresse après une mise à jour : on retrouve l'icône par son nom.
            page.apps = page.apps.map { item in
                guard let icon = item.app.iconURL, icon.isFileURL else { return item }
                return item.replacing(icon: directory.appendingPathComponent(icon.lastPathComponent))
            }
            pages[page.link] = page
        }
        return pages
    }

    static func save(_ pages: [String: SavedPage]) {
        if let data = try? JSONEncoder().encode(Array(pages.values)) { try? data.write(to: index, options: .atomic) }
        // Icônes qui ne servent plus à aucune page.
        let used = Set(pages.values.flatMap(\.apps).compactMap { $0.app.iconURL }.filter(\.isFileURL).map(\.lastPathComponent))
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where file.hasSuffix(".png") && !used.contains(file) {
            let url = directory.appendingPathComponent(file)
            // Une icône toute récente appartient peut-être à une page encore en cours de lecture.
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(created) > 3600 { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Range l'icône lue dans une IPA avec les pages.
    static func keep(icon: URL) -> URL? {
        let target = directory.appendingPathComponent("\(UUID().uuidString).png")
        do { try FileManager.default.copyItem(at: icon, to: target); return target } catch { return nil }
    }
}

extension StoreApp {
    private func with(_ app: SourceClient.CatalogApp, files: [String]?) -> StoreApp {
        StoreApp(app: app, link: link, sourceName: sourceName, featured: featured, repository: repository, isFile: isFile, files: files, tweaks: tweaks)
    }

    func replacing(icon: URL?) -> StoreApp {
        with(SourceClient.CatalogApp(bundleID: app.bundleID, name: app.name, developer: app.developer, subtitle: app.subtitle, iconURL: icon,
                                     versions: app.versions, about: app.about, category: app.category, screenshots: app.screenshots,
                                     minimumOS: app.minimumOS, tint: app.tint), files: files)
    }

    /// Fichier Telegram dont l'IPA a été lue : on connaît enfin sa vraie app. Un nom qui dit le tweak est gardé.
    func identified(bundleID: String, name: String, version number: String, files: [String], icon: URL?) -> StoreApp {
        var versions = app.versions
        if versions.first?.version.isEmpty == true { versions[0].version = number }
        return with(SourceClient.CatalogApp(bundleID: bundleID, name: name.isEmpty || app.name.contains("(") ? app.name : name, developer: app.developer,
                                            subtitle: app.subtitle, iconURL: icon ?? app.iconURL, versions: versions, about: app.about), files: files)
    }

    /// Un lien direct ou un dépôt n'annonce presque rien : on prend le contenu de l'IPA.
    func completed(with details: RemoteDetails) -> StoreApp {
        guard isFile || repository != nil, var version = app.versions.first else { return with(app, files: details.files) }
        if version.version.isEmpty { version.version = details.version }
        if version.size == 0 { version.size = details.size }
        let icon = details.icon.flatMap(PageStore.keep) ?? app.iconURL
        return with(SourceClient.CatalogApp(bundleID: details.bundleID, name: details.name.isEmpty ? app.name : details.name, developer: app.developer,
                                            subtitle: app.subtitle, iconURL: icon, versions: [version], about: app.about), files: details.files)
    }
}

// MARK: - Écran

/// Icône, nom, version, description et tweaks. Ce que la page ne dit pas est lu dans l'IPA.
struct GrabRow: View {
    let item: StoreApp
    let inspects: Bool
    @State private var details: RemoteDetails?
    @State private var reading = false

    var body: some View {
        let injected = InjectedTweaks(files: item.files ?? details?.files ?? [])
        let about = item.app.subtitle.isEmpty ? item.app.about : item.app.subtitle
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RemoteIcon(url: item.app.iconURL ?? details?.icon, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.headline).lineLimit(1)
                    Text(item.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                GetButton(item: item).buttonStyle(.borderless)
            }
            if !about.isEmpty { Text(about).font(.subheadline).foregroundStyle(.secondary).lineLimit(3) }
            if !injected.isEmpty {
                Label("Tweaks : \(injected.summary)", systemImage: "puzzlepiece.extension.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.purple).lineLimit(2)
            } else if reading {
                Text("Lecture de l'IPA…").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .background { NavigationLink(value: StoreRoute.app(item)) { EmptyView() }.opacity(0) }
        .task(id: inspects) {
            guard inspects, item.files == nil, details == nil, let url = item.app.versions.first?.url else { return }
            reading = true
            details = await RemoteIPA.shared.details(url)
            reading = false
        }
    }
}

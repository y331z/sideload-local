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

@MainActor
final class GrabModel: ObservableObject {
    struct Source: Identifiable {
        var id: String { link }
        let link: String
        let name: String
        let count: Int
    }

    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var sources: [Source] = []
    @Published private(set) var tweaks: [URL] = []
    /// Ce qui se passe en ce moment ; nil quand c'est fini.
    @Published private(set) var step: LocalizedStringKey?
    @Published private(set) var problem: String?
    @Published private(set) var skipped = 0
    private var started = false

    private var isEmpty: Bool { apps.isEmpty && sources.isEmpty && tweaks.isEmpty }

    func load(_ url: URL) async {
        guard !started else { return }
        started = true
        defer { step = nil }
        step = "Lecture de la page…"
        var pages: [URL] = []
        do {
            let page = try await Self.fetch(url)
            if Self.isJSON(page.data) {
                step = "Vérification des liens…"
                await resolve(LinkGrabber.Found(sources: [url]))
                if !isEmpty { return }
            }
            let found = LinkGrabber.read(String(decoding: page.data, as: UTF8.self), base: page.url)
            pages = found.pages
            step = "Vérification des liens…"
            await resolve(found)
        } catch {
            problem = error.localizedDescription
        }
        if isEmpty, !Task.isCancelled {
            step = "Ouverture de la page comme dans Safari…"
            if let html = await PageRenderer().html(url) {
                let found = LinkGrabber.read(html, base: url)
                pages += found.pages.filter { !pages.contains($0) }
                await resolve(found)
            }
        }
        if isEmpty, !pages.isEmpty, !Task.isCancelled {
            step = "Recherche dans les autres pages du site…"
            await resolve(await Self.follow(pages))
        }
        if !isEmpty { problem = nil }
    }

    /// Vérifie chaque lien et l'ajoute à la liste dès qu'il a répondu.
    private func resolve(_ found: LinkGrabber.Found) async {
        for url in found.tweaks where !tweaks.contains(url) { tweaks.append(url) }
        await withTaskGroup(of: (String, SourceClient.Catalog?).self) { group in
            for url in found.sources.prefix(12) { group.addTask { (url.absoluteString, try? await SourceClient.catalog(url)) } }
            for await (link, catalog) in group {
                guard let catalog, !catalog.apps.isEmpty, !sources.contains(where: { $0.link == link }) else { continue }
                sources.append(Source(link: link, name: catalog.name, count: catalog.apps.count))
                add(catalog.apps.filter { !$0.versions.isEmpty }.map { StoreApp(app: $0, link: link, sourceName: catalog.name, featured: false) })
            }
        }
        await withTaskGroup(of: (String, SourceVersions?).self) { group in
            for repository in found.repositories.prefix(8) {
                group.addTask {
                    let name = repository.split(separator: "/").last.map(String.init) ?? repository
                    return (repository, try? await SourceClient.githubVersions(repo: repository, appName: name))
                }
            }
            for await (repository, result) in group {
                let parts = repository.split(separator: "/").map(String.init)
                guard let versions = result?.versions, !versions.isEmpty, parts.count == 2 else { skipped += 1; continue }
                let latest = versions.first { !$0.prerelease } ?? versions[0]
                let app = SourceClient.CatalogApp(bundleID: latest.url.absoluteString, name: parts[1], developer: parts[0], subtitle: "",
                                                  iconURL: URL(string: "https://github.com/\(parts[0]).png"), versions: [latest], about: latest.notes)
                add([StoreApp(app: app, link: "https://github.com/\(repository)", sourceName: "GitHub", featured: false, repository: repository)])
            }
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
            return StoreApp(app: app, link: url.absoluteString, sourceName: url.host ?? "", featured: false, isFile: true)
        })
    }

    /// Un même fichier peut être dans la page et dans sa source : une seule ligne, la plus complète.
    private func add(_ new: [StoreApp]) {
        var seen = Set(apps.compactMap { $0.app.versions.first?.url })
        apps += new.filter { item in item.app.versions.first.map { seen.insert($0.url).inserted } ?? false }
    }

    private nonisolated static func follow(_ pages: [URL]) async -> LinkGrabber.Found {
        // D'abord les pages dont l'adresse parle d'apps ou de téléchargement.
        let words = ["ipa", "app", "download", "repo", "source", "release", "telecharg"]
        let sorted = pages.filter { url in words.contains { url.path.lowercased().contains($0) } } + pages
        var chosen: [URL] = []
        for page in sorted where !chosen.contains(page) && chosen.count < 12 { chosen.append(page) }
        return await withTaskGroup(of: LinkGrabber.Found.self) { group in
            for page in chosen {
                group.addTask {
                    guard let result = try? await fetch(page) else { return LinkGrabber.Found() }
                    return LinkGrabber.read(String(decoding: result.data, as: UTF8.self), base: result.url)
                }
            }
            var all = LinkGrabber.Found()
            for await found in group { all.merge(found) }
            return all
        }
    }

    /// Lit une page (5 Mo au plus) ; rend aussi son adresse après les redirections.
    private nonisolated static func fetch(_ url: URL) async throws -> (data: Data, url: URL) {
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

// MARK: - Écran

/// Tout ce qu'une page contient : apps, sources et tweaks.
struct GrabView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var grab = GrabModel()
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var query = ""
    let url: URL

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespaces)
        let shown = text.isEmpty ? grab.apps : grab.apps.filter { $0.matches(text) }
        NavigationStack {
            List {
                if let step = grab.step {
                    HStack(spacing: 10) { ProgressView(); Text(step).foregroundStyle(.secondary) }
                }
                if text.isEmpty, !grab.sources.isEmpty {
                    Section("Sources") { ForEach(grab.sources) { source($0) } }
                }
                if !shown.isEmpty {
                    Section("Apps (\(shown.count))") {
                        // Lire chaque IPA d'une grande liste coûte des données : en Wi‑Fi seulement.
                        ForEach(shown) { GrabRow(item: $0, inspects: network.wifi || $0.isFile || $0.repository != nil) }
                    }
                }
                if text.isEmpty, !grab.tweaks.isEmpty {
                    Section {
                        ForEach(grab.tweaks, id: \.self) { file in
                            Link(destination: file) { Label(file.lastPathComponent, systemImage: "puzzlepiece.extension") }
                        }
                    } header: { Text("Fichiers de tweaks") } footer: { Text("Un .deb ou un .dylib s'ajoute à une app depuis son écran, avec « Modifier l'app ».") }
                }
                if grab.skipped > 0, grab.step == nil {
                    Text("\(grab.skipped) dépôt(s) sans IPA ignoré(s).").font(.caption).foregroundStyle(.secondary)
                }
            }
            .overlay {
                if grab.step == nil, grab.apps.isEmpty, grab.sources.isEmpty, grab.tweaks.isEmpty {
                    ContentUnavailableView {
                        Label("Aucune app sur cette page", systemImage: "link")
                    } description: {
                        Text(grab.problem ?? String(localized: "Solo n'a trouvé aucun lien vers une app, une source ou un dépôt."))
                    } actions: {
                        Link("Ouvrir dans Safari", destination: url)
                    }
                }
            }
            .navigationTitle(url.host ?? String(localized: "Liens trouvés"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Filtrer")
            .navigationDestination(for: StoreRoute.self) { StoreRouteView(route: $0) }
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Fermer") { dismiss() } } }
            .task { await grab.load(url) }
        }
    }

    private func source(_ item: GrabModel.Source) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.headline).lineLimit(1)
                Text("\(item.count) apps").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if SourceStore.userSources.contains(item.link) {
                Text("Source ajoutée").font(.caption.bold()).foregroundStyle(.secondary)
            } else {
                Button("Ajouter la source") {
                    model.addUserSource(item.link)
                    model.append("Source ajoutée : \(item.name) (\(item.count) app(s)).")
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
    }
}

/// Icône, nom, version, description et tweaks. Ce que la page ne dit pas est lu dans l'IPA.
private struct GrabRow: View {
    let item: StoreApp
    let inspects: Bool
    @State private var details: RemoteDetails?
    @State private var reading = false

    /// Un lien direct ou un dépôt n'annonce presque rien : on prend le contenu de l'IPA.
    private var complete: StoreApp {
        guard let details, item.isFile || item.repository != nil else { return item }
        var version = item.app.versions[0]
        if version.version.isEmpty { version.version = details.version }
        if version.size == 0 { version.size = details.size }
        let app = SourceClient.CatalogApp(bundleID: details.bundleID, name: details.name.isEmpty ? item.app.name : details.name,
                                          developer: item.app.developer, subtitle: item.app.subtitle, iconURL: details.icon ?? item.app.iconURL,
                                          versions: [version], about: item.app.about)
        return StoreApp(app: app, link: item.link, sourceName: item.sourceName, featured: false, repository: item.repository, isFile: item.isFile)
    }

    var body: some View {
        let shown = complete
        let injected = InjectedTweaks(files: details?.files ?? [])
        let about = shown.app.subtitle.isEmpty ? shown.app.about : shown.app.subtitle
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RemoteIcon(url: shown.app.iconURL ?? details?.icon, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shown.app.name).font(.headline).lineLimit(1)
                    Text(shown.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                GetButton(item: shown).buttonStyle(.borderless)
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
        .background { NavigationLink(value: StoreRoute.app(shown)) { EmptyView() }.opacity(0) }
        .task(id: inspects) {
            guard inspects, details == nil, let url = item.app.versions.first?.url else { return }
            reading = true
            details = await RemoteIPA.shared.details(url)
            reading = false
        }
    }
}

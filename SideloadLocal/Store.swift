import SwiftUI

/// Icône ou image venant d'Internet.
struct RemoteIcon: View {
    let url: URL?
    let size: CGFloat
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    private var image: UIImage? { url.flatMap { loadedURL == $0 ? loaded : RemoteIconCache.cached($0) } }

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
            .task(id: url) {
                guard let url, let image = await RemoteIconCache.load(url) else { return }
                loaded = image
                loadedURL = url
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Une app du Store, avec la source d'où elle vient.
struct StoreApp: Identifiable, Hashable, Codable {
    var id: String { "\(link)#\(app.bundleID)#\(app.versions.first?.url.absoluteString ?? "")" }
    let app: SourceClient.CatalogApp
    let link: String
    let sourceName: String
    let featured: Bool
    /// Trouvée par un lien : dépôt GitHub, ou fichier .ipa direct (`isFile`).
    var repository: String?
    var isFile = false
    /// Bibliothèques ajoutées, si l'IPA a déjà été lue.
    var files: [String]?

    /// Où chercher ses prochaines versions.
    var updateSource: UpdateSource? {
        if isFile { return nil }
        return repository.map { UpdateSource(kind: .github, location: $0) } ?? UpdateSource(kind: .altstore, location: link)
    }

    /// Ce qui suffit à distinguer deux apps : SwiftUI compare toute la liste à chaque affichage,
    /// et lire chaque description et chaque note de version serait trop long.
    static func == (a: StoreApp, b: StoreApp) -> Bool {
        a.app.bundleID == b.app.bundleID && a.app.name == b.app.name && a.app.iconURL == b.app.iconURL && a.link == b.link
            && a.app.versions.first?.url == b.app.versions.first?.url && a.app.versions.first?.version == b.app.versions.first?.version
            && a.app.versions.count == b.app.versions.count && a.files == b.files
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(link)
        hasher.combine(app.bundleID)
        hasher.combine(app.versions.first?.url)
    }

    var date: Date? { app.versions.first?.date }
    /// « Auteur 1.2.0 »
    var caption: String {
        [app.developer.isEmpty ? sourceName : app.developer, app.versions.first?.version ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func matches(_ query: String) -> Bool { rank(query) != nil }

    /// Place dans les résultats : nom qui commence par le texte, nom qui le contient, puis auteur, puis description.
    func rank(_ query: String) -> Int? {
        if let range = app.name.localizedStandardRange(of: query) { return range.lowerBound == app.name.startIndex ? 0 : 1 }
        if app.developer.localizedStandardContains(query) || app.bundleID.localizedStandardContains(query) { return 2 }
        return app.subtitle.localizedStandardContains(query) || app.about.localizedStandardContains(query) ? 3 : nil
    }
}

/// Catalogue de toutes les sources, lues en même temps.
@MainActor
final class StoreModel: ObservableObject {
    static let shared = StoreModel()

    private struct Content {
        let name: String
        var apps: [StoreApp]
    }

    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var loading = false
    /// Sources qui n'ont pas répondu.
    @Published private(set) var failed: [String] = []
    /// Nom annoncé par chaque source lue.
    @Published private(set) var names: [String: String] = [:]
    /// Lien en cours d'ajout : son site, et ce que Solo est en train d'y faire.
    @Published private(set) var adding: String?
    @Published private(set) var addingStep: LocalizedStringKey = "Lecture de la page…"
    /// Résultat du dernier ajout, affiché quelques secondes.
    @Published private(set) var notice: String?

    /// Dernier contenu lu de chaque source. Une source qui ne répond pas garde le sien.
    private var contents: [String: Content] = [:]
    private var pages: [String: SavedPage]
    private var loadedLinks: [String] = []
    private var loadedAt = Date.distantPast
    private var running: Task<Void, Never>?

    private init() {
        pages = PageStore.load()
        for (link, page) in pages { contents[link] = Content(name: page.name, apps: page.apps) }
    }

    func tweaks(_ link: String) -> [URL] { pages[link]?.tweaks ?? [] }

    /// La lecture a sa propre tâche : SwiftUI annule celle d'un écran qu'on quitte ou qui se
    /// redessine pendant « tirer pour actualiser », et toutes les sources échouaient d'un coup.
    func load(force: Bool = false) async {
        if let running { await running.value }
        let links = SourceStore.userSources
        guard force || links != loadedLinks || Date().timeIntervalSince(loadedAt) > 3600 else { return }
        // Un autre appel a pu démarrer pendant l'attente.
        if let running { return await running.value }
        let task = Task { await read(links, force: force) }
        running = task
        await task.value
    }

    private func read(_ links: [String], force: Bool) async {
        loading = true
        defer { loading = false; running = nil }
        let stale = Date().addingTimeInterval(-24 * 3600)
        let websites = links.filter { pages[$0] != nil }
        var unreachable: [String] = []
        var unknown: [String] = []
        let answers = await inParallel(links.filter { pages[$0] == nil }) { link -> Result<SourceClient.Catalog, Error> in
            guard let url = URL(string: link) else { return .failure(EngineError(message: "Lien invalide.")) }
            do { return .success(try await SourceClient.catalog(url)) } catch { return .failure(error) }
        }
        for (link, result) in answers {
            switch result {
            case .success(let catalog): contents[link] = Self.content(catalog, link)
            case .failure(let error):
                // Une page web, pas une source (par exemple après la restauration d'une sauvegarde).
                if (error as NSError).domain == NSCocoaErrorDomain, contents[link] == nil { unknown.append(link) } else { unreachable.append(link) }
            }
        }
        rebuild()
        for link in unknown + websites.filter({ force || (pages[$0]?.date ?? .distantPast) < stale }) {
            guard let url = URL(string: link) else { continue }
            let scanner = LinkScanner(link: link) { _ in }
            await scanner.scan(url)
            if scanner.apps.isEmpty, scanner.tweaks.isEmpty { unreachable.append(link) } else { await keep(scanner, link: link, url: url) }
        }
        failed = links.filter { unreachable.contains($0) }.map { SourceStore.name($0) }
        loadedLinks = links
        loadedAt = Date()
        rebuild()
    }

    private static func content(_ catalog: SourceClient.Catalog, _ link: String) -> Content {
        var seen = Set<String>()
        let apps = catalog.apps.filter { app in
            !app.versions.isEmpty && seen.insert(app.bundleID + "#" + app.name + "#" + (app.versions.first?.version ?? "")).inserted
        }
        return Content(name: catalog.name, apps: apps.map {
            StoreApp(app: $0, link: link, sourceName: catalog.name, featured: catalog.featured.contains($0.bundleID))
        })
    }

    /// Met le Store à jour, dans l'ordre des sources.
    private func rebuild() {
        let links = SourceStore.userSources
        names = contents.mapValues(\.name)
        apps = links.flatMap { contents[$0]?.apps ?? [] }
    }

    // MARK: Ajouter un lien

    /// Site ou source : tout ce qu'on y trouve va directement dans le Store. Rend l'erreur s'il n'y a rien.
    func add(_ url: URL) async -> String? {
        guard adding == nil else { return String(localized: "Une autre opération est en cours.") }
        let link = url.absoluteString
        adding = url.host ?? link
        addingStep = "Lecture de la page…"
        notice = nil
        defer { adding = nil }
        let scanner = LinkScanner(link: link) { [weak self] in self?.addingStep = $0 }
        await scanner.scan(url)
        guard !scanner.isEmpty else {
            return scanner.problem ?? String(localized: "Solo n'a trouvé aucun lien vers une app, une source ou un dépôt.")
        }
        var count = 0
        for (link, catalog) in scanner.sources {
            let content = Self.content(catalog, link)
            contents[link] = content
            count += content.apps.count
            AppModel.shared.addUserSource(link)
            AppModel.shared.append("Source ajoutée : \(catalog.name) (\(content.apps.count) app(s)).")
        }
        if !scanner.apps.isEmpty || !scanner.tweaks.isEmpty {
            count += scanner.apps.count
            AppModel.shared.addUserSource(link)
            await keep(scanner, link: link, url: url)
        }
        rebuild()
        show(String(localized: "\(count) app(s) dans le Store depuis \(url.host ?? link)."))
        return nil
    }

    private func show(_ text: String) {
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if notice == text { notice = nil }
        }
    }

    /// Garde les apps d'une page : visibles tout de suite, puis complétées une à une (nom, icône, tweaks).
    private func keep(_ scanner: LinkScanner, link: String, url: URL) async {
        let name = url.host ?? link
        // Déjà lues la dernière fois : pas besoin de relire leur IPA.
        let before = Dictionary((pages[link]?.apps ?? []).compactMap { item in item.app.versions.first.map { ($0.url, item) } }, uniquingKeysWith: { a, _ in a })
        let list = scanner.apps.map { item in item.app.versions.first.flatMap { before[$0.url] } ?? item }
        contents[link] = Content(name: name, apps: list)
        pages[link] = SavedPage(link: link, name: name, apps: list, tweaks: scanner.tweaks, date: Date())
        rebuild()
        PageStore.save(pages)
        Task { await complete(link) }
    }

    private func complete(_ link: String) async {
        let missing = (contents[link]?.apps ?? []).filter { $0.files == nil }.compactMap { $0.app.versions.first?.url }
        guard !missing.isEmpty else { return }
        // Trois IPA à la fois (limite de RemoteIPA) ; chaque ligne se complète dès que la sienne est lue.
        let reading = missing.map { file in (file, Task { await RemoteIPA.shared.details(file) }) }
        for (file, task) in reading {
            // La source a pu être supprimée entre-temps.
            guard let details = await task.value, let i = contents[link]?.apps.firstIndex(where: { $0.app.versions.first?.url == file }),
                  let item = contents[link]?.apps[i] else { continue }
            contents[link]?.apps[i] = item.completed(with: details)
            rebuild()
        }
        guard let list = contents[link]?.apps, pages[link] != nil else { return }
        pages[link]?.apps = list
        PageStore.save(pages)
    }

    /// Source supprimée : ses apps quittent le Store tout de suite.
    func remove(_ link: String) {
        contents[link] = nil
        if pages.removeValue(forKey: link) != nil { PageStore.save(pages) }
        failed.removeAll { $0 == SourceStore.name(link) }
        loadedLinks = SourceStore.userSources
        rebuild()
    }
}

enum StoreCategory {
    /// Ordre des onglets du Store.
    static let order = ["social", "entertainment", "photo-video", "games", "utilities", "lifestyle", "developer", ""]

    static func color(_ id: String) -> Color {
        switch id {
        case "social": return Color(red: 0.72, green: 0.20, blue: 0.62)
        case "entertainment": return Color(red: 0.90, green: 0.20, blue: 0.24)
        case "photo-video": return Color(red: 0.95, green: 0.55, blue: 0.10)
        case "games": return Color(red: 0.42, green: 0.30, blue: 0.98)
        case "utilities": return Color(red: 0.10, green: 0.52, blue: 0.96)
        case "lifestyle": return Color(red: 0.16, green: 0.68, blue: 0.38)
        case "developer": return Color(red: 0.05, green: 0.62, blue: 0.68)
        default: return Color(red: 0.45, green: 0.48, blue: 0.56)
        }
    }

    /// Couleur d'une source, « #1DB954 » ou « 1DB954 ».
    static func hex(_ text: String) -> Color? {
        let digits = text.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// Nom et symbole des catégories du format AltStore.
    static func info(_ id: String) -> (name: String, symbol: String) {
        switch id {
        case "games": return (String(localized: "Jeux"), "gamecontroller.fill")
        case "social": return (String(localized: "Réseaux sociaux"), "person.2.fill")
        case "entertainment": return (String(localized: "Divertissement"), "play.tv.fill")
        case "photo-video": return (String(localized: "Photo et vidéo"), "camera.fill")
        case "utilities": return (String(localized: "Utilitaires"), "wrench.and.screwdriver.fill")
        case "developer": return (String(localized: "Développement"), "hammer.fill")
        case "lifestyle": return (String(localized: "Style de vie"), "leaf.fill")
        case "": return (String(localized: "Autres"), "square.grid.2x2.fill")
        default: return (id.capitalized, "square.grid.2x2.fill")
        }
    }
}

/// Toutes les pages du Store. Une seule façon de les ouvrir : mélanger des liens directs et
/// des liens par valeur renvoyait au début dès qu'on touchait une app.
enum StoreRoute: Hashable {
    case store(searching: Bool), sources, restore, restoreApp(RestoreApp)
    case downloads, updates, all, favorites
    case category(String)
    case catalog(String)
    case app(StoreApp)
}

struct StoreRouteView: View {
    let route: StoreRoute

    var body: some View {
        switch route {
        case .downloads: DownloadsView()
        case .store(let searching): StorePage(searching: searching)
        case .sources: SourcesPage()
        case .restore: RestoreView()
        case .restoreApp(let app): RestoreAppView(app: app)
        case .updates: AppUpdatesView()
        case .favorites: FavoritesPage()
        case .all: StoreListView(category: nil)
        case .category(let id): StoreListView(category: id)
        case .catalog(let link): CatalogView(link: link)
        case .app(let item): StoreAppView(item: item)
        }
    }
}

/// Toutes les apps, ou celles d'une catégorie.
private struct StoreListView: View {
    @ObservedObject private var store = StoreModel.shared
    let category: String?

    private var apps: [StoreApp] {
        store.apps.filter { category == nil || $0.app.category == category }
            .sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
    }

    var body: some View {
        List(apps) { StoreRow(item: $0) }
            .navigationTitle(category.map { StoreCategory.info($0).name } ?? String(localized: "Toutes les apps"))
            .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Lignes (l'accueil du Store est dans Discover.swift)

struct StoreRow: View {
    let item: StoreApp

    var body: some View {
        NavigationLink(value: StoreRoute.app(item)) {
            HStack(spacing: 12) {
                RemoteIcon(url: item.app.iconURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.subheadline.bold()).lineLimit(1)
                    Text(item.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                GetButton(item: item)
            }
        }
    }
}

/// « Obtenir », avancée du téléchargement, « Mettre à jour » ou « Ajoutée ».
struct GetButton: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var downloads = DownloadManager.shared
    let item: StoreApp
    /// Version choisie dans la fiche ; nil : la dernière.
    var version: AvailableVersion?

    var body: some View {
        if let download = downloads.item(for: item.app.bundleID) {
            switch download.state {
            case .running:
                ProgressView(value: download.fraction).progressViewStyle(.circular).controlSize(.small)
            case .waiting:
                ProgressView().controlSize(.small)
            default:
                Button("Reprendre") { downloads.resume(download.id) }.buttonStyle(.bordered).controlSize(.small)
            }
        } else if let mine = model.apps.first(where: { $0.sourceBundleID == item.app.bundleID && $0.hasIPA && $0.custom?.isCopy != true }) {
            if let latest = item.app.versions.first, version == nil || version == latest, mine.displayVersion.map({ VersionCompare.compare(latest.version, to: $0) == .newer }) ?? false {
                Button("Mettre à jour") {
                    if let source = item.updateSource, mine.source != source { model.setSource(source, for: mine) }
                    Task { await model.installVersion(latest, for: mine, explicit: false) }
                }
                .buttonStyle(.accent).controlSize(.small).disabled(model.isBusy)
            } else if let version, mine.displayVersion != version.version {
                // Choisie à la main : une version plus ancienne est permise, l'IPA actuelle est gardée.
                Button("Installer cette version") {
                    if let source = item.updateSource, mine.source != source { model.setSource(source, for: mine) }
                    Task { await model.installVersion(version, for: mine, explicit: true) }
                }
                .buttonStyle(.accent).disabled(model.isBusy)
            } else {
                Text("Ajoutée").font(.caption.bold()).foregroundStyle(.secondary)
            }
        } else {
            Button("Obtenir") { if let v = version ?? item.app.versions.first { downloads.add(item.app, version: v, source: item.updateSource) } }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).fontWeight(.semibold)
        }
    }
}

// MARK: - Fiche d'une app

struct StoreAppView: View {
    let item: StoreApp
    @State private var fullText = false
    @State private var shot: Int?
    @State private var injected: InjectedTweaks?
    @State private var chosenID = ""

    /// Version choisie dans le menu ; la dernière au départ.
    private var chosen: AvailableVersion? { app.versions.first { $0.id == chosenID } ?? app.versions.first }
    private var app: SourceClient.CatalogApp { item.app }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header.padding(.horizontal)

                if !app.screenshots.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Array(app.screenshots.enumerated()), id: \.offset) { index, url in
                                Button { shot = index } label: {
                                    AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { Color(.secondarySystemFill).frame(width: 180) }
                                        .frame(height: 380)
                                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                }
                                .accessibilityLabel("Capture \(index + 1)")
                            }
                        }
                        .padding(.horizontal)
                    }
                }

                if !app.about.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(app.about).font(.callout).lineLimit(fullText ? nil : 5)
                        if app.about.count > 220 { Button(fullText ? "Réduire" : "Lire la suite") { fullText.toggle() }.font(.callout) }
                    }
                    .padding(.horizontal)
                }

                if let latest = chosen {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Nouveautés").font(.title3.bold())
                        Text(["Version \(latest.version)", latest.date?.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if !latest.notes.isEmpty { Text(latest.notes).font(.callout) }
                    }
                    .padding(.horizontal)
                }

                VStack(spacing: 10) {
                    if !app.developer.isEmpty { fact("Développeur", app.developer) }
                    if let chosen { fact("Version", chosen.version) }
                    if let minimum = app.minimumOS, !minimum.isEmpty { fact("iOS minimum", compatibility(minimum)) }
                    fact("Jailbreak", jailbreak)
                    fact("Source", item.sourceName)
                    if let injected {
                        fact("Tweaks injectés", injected.tweaks.isEmpty ? String(localized: "Aucun détecté") : injected.tweaks.joined(separator: ", "))
                        if !injected.engines.isEmpty { fact("Moteur de tweaks", injected.engines.joined(separator: ", ")) }
                    }
                    if !app.category.isEmpty { fact("Catégorie", StoreCategory.info(app.category).name) }
                    if let size = chosen?.size, size > 0 { fact("Taille", ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    fact("Identifiant", app.bundleID)
                }
                .padding(.horizontal)
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { FavoriteButton(item: item) } }
        // Lus dans l'IPA à distance (quelques centaines de Ko), sans la télécharger.
        .task(id: chosen?.url) {
            injected = nil
            guard let url = chosen?.url, let details = await RemoteIPA.shared.details(url), !Task.isCancelled else { return }
            injected = InjectedTweaks(files: details.files)
        }
        .sheet(isPresented: Binding(get: { shot != nil }, set: { if !$0 { shot = nil } })) {
            TabView(selection: Binding(get: { shot ?? 0 }, set: { shot = $0 })) {
                ForEach(Array(app.screenshots.enumerated()), id: \.offset) { index, url in
                    AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { ProgressView() }.tag(index)
                }
            }
            .tabViewStyle(.page)
            .background(Color.black)
            .presentationDragIndicator(.visible)
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            RemoteIcon(url: app.iconURL, size: 120).padding(.bottom, 8)
            Text(app.name).font(.title.bold()).multilineTextAlignment(.center)
            if !app.developer.isEmpty { Text(app.developer).font(.subheadline).foregroundStyle(.secondary) }
            GetButton(item: item, version: chosen).controlSize(.large).padding(.top, 8)
            if app.versions.count > 1 { versionMenu.padding(.top, 6) }
        }
        .frame(maxWidth: .infinity)
    }

    /// Toutes les versions, la plus récente en premier.
    private var versionMenu: some View {
        Menu {
            Picker("Version", selection: Binding(get: { chosen?.id ?? "" }, set: { chosenID = $0 })) {
                ForEach(app.versions) { version in
                    Text([version.version, version.date?.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }.joined(separator: " · ")).tag(version.id)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Version \(chosen?.version ?? "")").lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color(.secondarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint("\(app.versions.count) versions")
    }

    private func compatibility(_ minimum: String) -> String {
        let tooOld = VersionCompare.compare(minimum, to: UIDevice.current.systemVersion) == .newer
        return tooOld ? String(localized: "\(minimum) (trop récent pour ton iPhone)") : String(localized: "\(minimum) (compatible)")
    }

    /// Les sources ne donnent pas cette information : on se fie à la description de l'app.
    private var jailbreak: String {
        let text = [app.name, app.subtitle, app.about].joined(separator: " ").lowercased()
        return text.contains("jailbr") || text.contains("trollstore")
            ? String(localized: "Mentionné : lis la description")
            : String(localized: "Pas nécessaire")
    }

    private func fact(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(value).multilineTextAlignment(.trailing)
            }
            .font(.subheadline)
            Divider()
        }
    }
}

struct UpdateAllButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.appsWithUpdates.count > 1 || model.batch != nil {
            Button { Task { await model.updateAll() } } label: { Label("Tout mettre à jour", systemImage: "square.and.arrow.down.on.square") }
                .disabled(model.isBusy || model.batch != nil)
        }
    }
}

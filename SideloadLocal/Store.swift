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
    /// Ligne d'un titre du Store (voir `TitleIndex`) ; nil pour une app précise d'une source.
    var group: String?
    /// « 9.2.10 · 4 tweaks · 2 sources »
    var note: String?
    /// Tweaks annoncés dans un message Telegram.
    var tweaks: [String]?

    var isTelegram: Bool { app.versions.first?.telegram != nil }

    /// Tweak et numéro de tweak, par rapport au titre de l'app.
    func variant(_ title: String) -> (tweak: String, build: String) {
        // Telegram : « Halide Photos and Video » est le nom complet de l'app, pas un tweak. Seules les parenthèses comptent.
        guard isTelegram, !app.name.contains("("), app.name.lowercased().hasPrefix(title.lowercased()) else { return VariantName.parse(app.name, title: title) }
        let names = tweaks ?? InjectedTweaks(files: files ?? []).tweaks
        return (names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : ""), "")
    }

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
            && a.group == b.group && a.note == b.note
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(link)
        hasher.combine(app.bundleID)
        hasher.combine(app.versions.first?.url)
    }

    var date: Date? { app.versions.first?.date }
    /// « Auteur 1.2.0 »
    var caption: String {
        note ?? [app.developer.isEmpty ? sourceName : app.developer, app.versions.first?.version ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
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

    /// Toutes les apps de toutes les sources.
    @Published private(set) var apps: [StoreApp] = []
    /// Les mêmes, une seule ligne par titre.
    @Published private(set) var titles: [StoreApp] = []
    private(set) var index = TitleIndex()
    private(set) var titleByID: [String: StoreApp] = [:]
    var choiceCache: [String: [StoreChoice]] = [:]
    @Published private(set) var loading = false
    /// Sources qui n'ont pas répondu.
    @Published private(set) var failed: [String] = []
    /// Nom annoncé par chaque source lue.
    @Published private(set) var names: [String: String] = [:]
    /// Lien en cours d'ajout : son site, et ce que Solo est en train d'y faire.
    @Published private(set) var adding: String?
    @Published private(set) var addingLink: String?
    @Published private(set) var addingStep: LocalizedStringKey = "Lecture de la page…"
    /// Résultat du dernier ajout, affiché quelques secondes.
    @Published private(set) var notice: String?

    /// Dernier contenu lu de chaque source. Une source qui ne répond pas garde le sien.
    private var contents: [String: Content] = [:]
    private var pages: [String: SavedPage]
    private var loadedLinks: [String] = []
    private var loadedAt = Date.distantPast
    private var running: Task<Void, Never>?
    private var inspecting = Set<URL>()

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
        let old = Set(websites.filter { pages[$0]?.isOld == true })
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
        for link in unknown + websites.filter({ force || old.contains($0) || (pages[$0]?.date ?? .distantPast) < stale }) {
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
        let all = links.flatMap { contents[$0]?.apps ?? [] }
        index = TitleIndex(all)
        choiceCache = [:]
        titleByID = Dictionary(index.titles.compactMap { item in item.group.map { ($0, item) } }, uniquingKeysWith: { a, _ in a })
        apps = all
        titles = index.titles
    }

    // MARK: Ajouter un lien

    /// Site ou source : tout ce qu'on y trouve va directement dans le Store. Rend l'erreur s'il n'y a rien.
    func add(_ url: URL) async -> String? {
        guard adding == nil else { return String(localized: "Une autre opération est en cours.") }
        // « t.me/s/nom/123 » et « t.me/nom » : le même canal.
        let url = TelegramLink(url)?.url ?? url
        let link = url.absoluteString
        adding = url.host ?? link
        addingLink = link
        addingStep = "Lecture de la page…"
        notice = nil
        defer { adding = nil; addingLink = nil }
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
        let name = scanner.title ?? url.host ?? link
        // Déjà lues la dernière fois : pas besoin de relire leur IPA.
        let before = Dictionary((pages[link]?.apps ?? []).compactMap { item in item.app.versions.first.map { ($0.url, item) } }, uniquingKeysWith: { a, _ in a })
        let list = scanner.apps.map { item in
            guard let known = item.app.versions.first.flatMap({ before[$0.url] }), !item.isTelegram || known.files != nil else { return item }
            return known
        }
        contents[link] = Content(name: name, apps: list)
        pages[link] = SavedPage(link: link, name: name, apps: list, tweaks: scanner.tweaks, date: Date())
        rebuild()
        PageStore.save(pages)
        Task { await complete(link) }
    }

    /// Fichier Telegram téléchargé : son app est maintenant connue.
    func identify(_ file: URL, bundleID: String, name: String, version: String, files: [String]) {
        for (link, page) in pages {
            guard let i = page.apps.firstIndex(where: { $0.app.versions.first?.url == file }) else { continue }
            let item = page.apps[i].identified(bundleID: bundleID, name: name, version: version, files: files, icon: nil)
            pages[link]?.apps[i] = item
            if let j = contents[link]?.apps.firstIndex(where: { $0.app.versions.first?.url == file }) { contents[link]?.apps[j] = item }
            rebuild()
            PageStore.save(pages)
        }
    }

    /// Lit l'intérieur des IPA postées sur Telegram (quelques centaines de Ko chacune) : vraie app, icône, version et tweaks.
    /// Elles rejoignent alors la ligne de leur app.
    func inspectTelegram(_ items: [StoreApp]) async {
        guard TelegramModel.shared.connected else { return }
        let wanted = items.filter { $0.isTelegram && $0.files == nil }.compactMap { item in item.app.versions.first.map { (link: item.link, file: $0.url) } }
            .filter { inspecting.insert($0.file).inserted }
        guard !wanted.isEmpty else { return }
        let reading = wanted.map { place in (place, Task { await RemoteIPA.shared.details(place.file) }) }
        var shown = Date(), changed = Set<String>()
        func show() {
            for link in changed { if let list = contents[link]?.apps, pages[link] != nil { pages[link]?.apps = list } }
            guard !changed.isEmpty else { return }
            rebuild()
            PageStore.save(pages)
            changed = []
            shown = Date()
        }
        for (place, task) in reading {
            let details = await task.value
            inspecting.remove(place.file)
            guard let details, let i = contents[place.link]?.apps.firstIndex(where: { $0.app.versions.first?.url == place.file }),
                  let item = contents[place.link]?.apps[i] else { continue }
            contents[place.link]?.apps[i] = item.identified(bundleID: details.bundleID, name: details.name, version: details.version, files: details.files,
                                                            icon: details.icon.flatMap(PageStore.keep))
            changed.insert(place.link)
            // Pas à chaque fichier : reclasser tout le Store prend du temps.
            if Date().timeIntervalSince(shown) > 1.5 { show() }
        }
        show()
    }

    /// Fichiers Telegram d'un titre, ou trouvés par une recherche, dont on ne connaît pas encore la vraie app.
    func unknownTelegram(_ text: String) -> [StoreApp] {
        Array(apps.lazy.filter { $0.isTelegram && $0.files == nil && $0.rank(text) ?? 3 < 3 }.prefix(20))
    }

    private func complete(_ link: String) async {
        // En Wi-Fi, les fichiers les plus récents d'un canal sont lus d'avance ; les autres le sont en cherchant.
        if NetworkMonitor.shared.wifi { await inspectTelegram(Array((contents[link]?.apps ?? []).filter { $0.isTelegram && $0.files == nil }.prefix(80))) }
        let missing = (contents[link]?.apps ?? []).filter { $0.files == nil }.compactMap { $0.app.versions.first?.url }.filter { !TelegramLink.isTelegram($0) }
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
    case store(searching: Bool), sources, telegram, restore, restoreApp(RestoreApp)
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
        case .telegram: TelegramView()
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
        store.titles.filter { category == nil || $0.app.category == category }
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
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared

    var body: some View {
        NavigationLink(value: StoreRoute.app(item)) {
            HStack(spacing: 12) {
                RemoteIcon(url: item.app.iconURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.subheadline.bold()).lineLimit(1)
                    Text(item.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if store.needsChoice(item), model.owned(store.bundles(item)) == nil { ChooseLabel() } else { GetButton(item: item) }
            }
        }
    }
}

extension AppModel {
    /// L'app de la bibliothèque qui a l'un de ces identifiants.
    func owned(_ bundles: Set<String>) -> SideloadedApp? {
        apps.first { $0.hasIPA && $0.custom?.isCopy != true && bundles.contains($0.sourceBundleID ?? "") }
    }
}

/// « Obtenir », avancée du téléchargement, « Mettre à jour », « Installer cette version » ou « Ajoutée ».
struct GetButton: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var store = StoreModel.shared
    @ObservedObject private var telegram = TelegramModel.shared
    let item: StoreApp
    /// IPA choisie dans la fiche ; nil : celle que propose la ligne.
    var choice: StoreChoice?

    var body: some View {
        let bundles: Set<String> = choice == nil ? store.bundles(item) : [choice?.app.app.bundleID ?? ""]
        let mine = model.owned(bundles)
        let target = choice ?? store.preferred(item, mine)
        if let download = downloads.items.last(where: { bundles.contains($0.bundleID) && $0.state != .done }) {
            switch download.state {
            case .running:
                ProgressView(value: download.fraction).progressViewStyle(.circular).controlSize(.small)
            case .waiting:
                ProgressView().controlSize(.small)
            default:
                Button("Reprendre") { downloads.resume(download.id) }.buttonStyle(.bordered).controlSize(.small)
            }
        } else if let target, target.version.telegram != nil, !telegram.connected, mine.map({ $0.displayVersion != target.version.version }) ?? true {
            OpenInTelegramButton(url: target.version.url, full: choice != nil)
        } else if let mine {
            if let target {
                let same = store.isSame(target, mine)
                let exact = same && mine.displayVersion == target.version.version && (mine.variant ?? store.variantName(target.app)) == store.variantName(target.app)
                if same, mine.displayVersion.map({ VersionCompare.compare(target.version.version, to: $0) == .newer }) ?? false {
                    install("Mettre à jour", target, mine, explicit: false).controlSize(.small)
                } else if !exact, choice != nil || (item.group == nil && !same) {
                    // Autre tweak, autre source ou version plus ancienne : choisi à la main, l'IPA actuelle est gardée.
                    install(choice == nil ? "Installer" : "Installer cette version", target, mine, explicit: true)
                } else {
                    added
                }
            } else {
                added
            }
        } else {
            Button("Obtenir") {
                if let target { downloads.add(target.app, version: target.version, title: item.group == nil ? target.app.app.name : item.app.name) }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).fontWeight(.semibold)
        }
    }

    private var added: some View { Text("Ajoutée").font(.caption.bold()).foregroundStyle(.secondary) }

    private func install(_ title: LocalizedStringKey, _ target: StoreChoice, _ mine: SideloadedApp, explicit: Bool) -> some View {
        Button(title) { Task { await model.installVersion(target.version, for: mine, explicit: explicit, variant: target.app) } }
            .buttonStyle(.accent).disabled(model.isBusy)
    }
}

// MARK: - Fiche d'une app

struct StoreAppView: View {
    let item: StoreApp
    @State private var fullText = false
    @State private var shot: Int?
    @State private var injected: InjectedTweaks?
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared
    /// Choix faits dans les menus ; vides au départ.
    @State private var tweak = ""
    @State private var link = ""
    @State private var choiceID = ""

    /// Ce que proposent les trois menus, et l'IPA qui en résulte.
    private struct Selection {
        var tweaks: [StoreChoice] = []
        var sources: [StoreChoice] = []
        var versions: [StoreChoice] = []
        var chosen: StoreChoice?
    }

    private var selection: Selection {
        let all = store.choices(item)
        // Au départ : ce qu'on a déjà, sinon le plus récent.
        let start = store.preferred(item, model.owned(store.bundles(item))) ?? all.first
        func first(_ list: [StoreChoice], by key: (StoreChoice) -> String) -> [StoreChoice] {
            var seen = Set<String>()
            return list.filter { seen.insert(key($0)).inserted }
        }
        var result = Selection()
        result.tweaks = first(all) { $0.tweakKey }
        let wantedTweak = tweak.isEmpty ? start?.tweakKey : tweak == Self.unnamed ? "" : tweak
        let ofTweak = all.filter { $0.tweakKey == wantedTweak }
        result.sources = first(ofTweak) { $0.app.link }
        let wantedLink = ofTweak.contains { $0.app.link == link } ? link : ofTweak.contains { $0.app.link == start?.app.link } ? start?.app.link : ofTweak.first?.app.link
        result.versions = ofTweak.filter { $0.app.link == wantedLink }
        result.chosen = result.versions.first { $0.id == choiceID } ?? (tweak.isEmpty && link.isEmpty ? result.versions.first { $0.id == start?.id } : nil) ?? result.versions.first
        return result
    }

    /// Valeur du menu pour un tweak sans nom.
    private static let unnamed = "?"
    private var choice: StoreChoice? { selection.chosen }
    private var chosen: AvailableVersion? { choice?.version }
    /// Textes et images de l'IPA choisie.
    private var app: SourceClient.CatalogApp { choice?.app.app ?? item.app }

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
                    fact("Source", choice?.app.sourceName ?? item.sourceName)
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
            RemoteIcon(url: app.iconURL ?? item.app.iconURL, size: 120).padding(.bottom, 8)
            Text(item.group == nil ? app.name : item.app.name).font(.title.bold()).multilineTextAlignment(.center)
            if !app.developer.isEmpty { Text(app.developer).font(.subheadline).foregroundStyle(.secondary) }
            GetButton(item: item, choice: choice).controlSize(.large).padding(.top, 8)
            choiceMenus.padding(.top, 14)
        }
        .frame(maxWidth: .infinity)
    }

    /// Tweak, puis source, puis version : chaque menu ne montre que ce qui existe avec le précédent.
    @ViewBuilder private var choiceMenus: some View {
        let now = selection
        if let chosen = now.chosen, now.tweaks.count > 1 || now.sources.count > 1 || now.versions.count > 1 || !chosen.tweak.isEmpty {
            VStack(spacing: 0) {
                if now.tweaks.count > 1 || !chosen.tweak.isEmpty {
                    ChoiceMenu(title: "Tweak", options: now.tweaks.map { (id: $0.tweakKey.isEmpty ? Self.unnamed : $0.tweakKey,
                                                                              label: $0.tweak.isEmpty ? String(localized: "Non précisé") : $0.tweak) },
                               selection: Binding(get: { chosen.tweakKey.isEmpty ? Self.unnamed : chosen.tweakKey }, set: { tweak = $0; choiceID = "" }))
                    Divider()
                }
                ChoiceMenu(title: "Source", options: now.sources.map { (id: $0.app.link, label: $0.app.sourceName) },
                           selection: Binding(get: { chosen.app.link }, set: { value in tweak = chosen.tweakKey.isEmpty ? Self.unnamed : chosen.tweakKey; link = value; choiceID = "" }))
                Divider()
                ChoiceMenu(title: "Version", options: now.versions.map { (id: $0.id, label: label($0)) },
                           selection: Binding(get: { chosen.id }, set: { value in
                               tweak = chosen.tweakKey.isEmpty ? Self.unnamed : chosen.tweakKey
                               link = chosen.app.link
                               choiceID = value
                           }))
            }
            .padding(.horizontal, 16)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            if now.tweaks.count > 1 {
                Text("Chaque choix est une app complète : le tweak est déjà dedans.").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
            }
        }
    }

    /// « 9.2.10 (1.0.5 b5) · 24 déc. 2026 »
    private func label(_ choice: StoreChoice) -> String {
        [(choice.version.version.isEmpty ? String(localized: "Version inconnue") : choice.version.version) + (choice.build.isEmpty ? "" : " (\(choice.build))"), choice.version.date?.formatted(date: .abbreviated, time: .omitted)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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

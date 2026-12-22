import SwiftUI

/// Icône ou image venant d'Internet.
struct RemoteIcon: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { Color(.secondarySystemFill) }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Une app du Store, avec la source d'où elle vient.
struct StoreApp: Identifiable, Hashable {
    var id: String { "\(link)#\(app.bundleID)" }
    let app: SourceClient.CatalogApp
    let link: String
    let sourceName: String
    let featured: Bool

    var date: Date? { app.versions.first?.date }

    func matches(_ query: String) -> Bool {
        [app.name, app.developer, app.subtitle, app.bundleID, app.about].contains { $0.localizedStandardContains(query) }
    }
}

/// Catalogue de toutes les sources, lues en même temps.
@MainActor
final class StoreModel: ObservableObject {
    static let shared = StoreModel()
    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var loading = false
    /// Sources qui n'ont pas répondu.
    @Published private(set) var failed: [String] = []
    /// Nom annoncé par chaque source lue.
    @Published private(set) var names: [String: String] = [:]
    private var loadedLinks: [String] = []
    private var loadedAt = Date.distantPast

    func load(force: Bool = false) async {
        let links = SourceStore.userSources
        guard !loading, force || links != loadedLinks || Date().timeIntervalSince(loadedAt) > 3600 else { return }
        loading = true
        defer {
            loading = false
            // Source ajoutée ou supprimée pendant la lecture : on relit.
            if SourceStore.userSources != links { Task { await load() } }
        }
        let results = await withTaskGroup(of: (Int, String, SourceClient.Catalog?).self) { group in
            for (i, link) in links.enumerated() {
                group.addTask {
                    guard let url = URL(string: link) else { return (i, link, nil) }
                    return (i, link, try? await SourceClient.catalog(url))
                }
            }
            var all: [(Int, String, SourceClient.Catalog?)] = []
            for await result in group { all.append(result) }
            return all.sorted { $0.0 < $1.0 }
        }
        var list: [StoreApp] = []
        var bad: [String] = []
        for (_, link, catalog) in results {
            guard let catalog else { bad.append(SourceStore.name(link)); continue }
            names[link] = catalog.name
            var seen = Set<String>()
            for app in catalog.apps where !app.versions.isEmpty && seen.insert(app.bundleID).inserted {
                list.append(StoreApp(app: app, link: link, sourceName: catalog.name, featured: catalog.featured.contains(app.bundleID)))
            }
        }
        apps = list
        failed = bad
        loadedLinks = links
        loadedAt = Date()
    }
}

enum StoreCategory {
    /// Nom et symbole des catégories du format AltStore.
    static func info(_ id: String) -> (name: String, symbol: String) {
        switch id {
        case "games": return (String(localized: "Jeux"), "gamecontroller.fill")
        case "social": return (String(localized: "Réseaux sociaux"), "bubble.left.and.bubble.right.fill")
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
    case downloads, sources, all
    case category(String)
    case catalog(String)
    case app(StoreApp)
}

struct StoreRouteView: View {
    let route: StoreRoute

    var body: some View {
        switch route {
        case .downloads: DownloadsView()
        case .sources: SourcesView()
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

// MARK: - Accueil du Store

struct StoreView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var query = ""
    @State private var adding = false

    private var featured: [StoreApp] {
        let chosen = store.apps.filter(\.featured)
        return Array((chosen.isEmpty ? store.apps.filter { !$0.app.screenshots.isEmpty } : chosen).prefix(10))
    }
    private var recent: [StoreApp] {
        Array(store.apps.filter { $0.date != nil }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.prefix(10))
    }
    private var categories: [String] {
        Array(Set(store.apps.map(\.app.category))).sorted { StoreCategory.info($0).name < StoreCategory.info($1).name }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty { home } else { results }
            }
            .navigationTitle("Store")
            .homeButton()
            .searchable(text: $query, prompt: "Apps, développeurs")
            .navigationDestination(for: StoreRoute.self) { StoreRouteView(route: $0) }
            .modifier(AddSourceSheet(isPresented: $adding))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }.accessibilityLabel("Ajouter une source")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: StoreRoute.downloads) {
                        Image(systemName: downloads.active.isEmpty ? "arrow.down.circle" : "arrow.down.circle.fill")
                    }
                    .accessibilityLabel("Téléchargements")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: StoreRoute.sources) { Image(systemName: "shippingbox") }.accessibilityLabel("Mes sources")
                }
            }
            .task(id: SourceStore.userSources) { await store.load() }
            // Retour de « Mes sources » : une source a pu être ajoutée.
            .onAppear { Task { await store.load() } }
            .refreshable {
                await store.load(force: true)
                await model.checkAppUpdates(manual: true)
            }
        }
    }

    @ViewBuilder private var results: some View {
        let found = store.apps.filter { $0.matches(query) }
        if found.isEmpty { ContentUnavailableView.search(text: query) }
        ForEach(found) { StoreRow(item: $0) }
    }

    @ViewBuilder private var home: some View {
        if !model.appsWithUpdates.isEmpty {
            Section {
                NavigationLink(value: StoreRoute.sources) {
                    HStack {
                        Label("Mises à jour des apps", systemImage: "arrow.down.app")
                        Spacer()
                        Text("\(model.appsWithUpdates.count)").foregroundStyle(.secondary)
                    }
                }
                UpdateAllButton()
            }
        }
        if store.apps.isEmpty {
            Section {
                if store.loading {
                    HStack { ProgressView(); Text("Lecture des sources…").foregroundStyle(.secondary) }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "bag").font(.largeTitle).foregroundStyle(.secondary)
                        Text(SourceStore.userSources.isEmpty ? "Ajoute une source pour remplir le Store." : "Aucune app dans tes sources.").font(.headline)
                        Text("Une source est un lien AltStore ou SideStore (.json) qui donne une liste d'apps.").font(.caption).foregroundStyle(.secondary)
                        Button("Ajouter une source") { adding = true }.buttonStyle(.borderedProminent)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
            }
        }
        if !store.failed.isEmpty {
            Label("Sources injoignables : \(store.failed.joined(separator: ", "))", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
        if !featured.isEmpty {
            Section("À la une") {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) { ForEach(featured) { FeaturedCard(item: $0) } }.padding(.horizontal, 16)
                }
                .frame(height: 214)
                .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
            }
        }
        if !recent.isEmpty { Section("Nouveautés") { ForEach(recent.prefix(5)) { StoreRow(item: $0) } } }
        if categories.count > 1 {
            Section("Catégories") {
                ForEach(categories, id: \.self) { id in
                    NavigationLink(value: StoreRoute.category(id)) { Label(StoreCategory.info(id).name, systemImage: StoreCategory.info(id).symbol) }
                }
            }
        }
        if !store.apps.isEmpty {
            Section {
                NavigationLink(value: StoreRoute.all) {
                    HStack { Text("Toutes les apps"); Spacer(); Text("\(store.apps.count)").foregroundStyle(.secondary) }
                }
            }
        }
    }
}

private struct FeaturedCard: View {
    let item: StoreApp

    var body: some View {
        NavigationLink(value: StoreRoute.app(item)) {
            VStack(alignment: .leading, spacing: 10) {
                AsyncImage(url: item.app.screenshots.first ?? item.app.iconURL) { $0.resizable().scaledToFill() } placeholder: { Color(.tertiarySystemFill) }
                    .frame(width: 260, height: 146)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                HStack(spacing: 10) {
                    RemoteIcon(url: item.app.iconURL, size: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.app.name).font(.subheadline.bold()).lineLimit(1)
                        Text(item.app.subtitle.isEmpty ? item.sourceName : item.app.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .frame(width: 260, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}

struct StoreRow: View {
    let item: StoreApp

    var body: some View {
        NavigationLink(value: StoreRoute.app(item)) {
            HStack(spacing: 12) {
                RemoteIcon(url: item.app.iconURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.subheadline.bold()).lineLimit(1)
                    Text(item.app.subtitle.isEmpty ? item.app.developer : item.app.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
            if let latest = item.app.versions.first, mine.displayVersion.map({ VersionCompare.compare(latest.version, to: $0) == .newer }) ?? false {
                Button("Mettre à jour") {
                    let source = UpdateSource(kind: .altstore, location: item.link)
                    if mine.source != source { model.setSource(source, for: mine) }
                    Task { await model.installVersion(latest, for: mine, explicit: false) }
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(model.isBusy)
            } else {
                Text("Ajoutée").font(.caption.bold()).foregroundStyle(.secondary)
            }
        } else {
            Button("Obtenir") { if let v = item.app.versions.first { downloads.add(item.app, version: v, sourceURL: item.link) } }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).fontWeight(.bold)
        }
    }
}

// MARK: - Fiche d'une app

struct StoreAppView: View {
    let item: StoreApp
    @State private var fullText = false
    @State private var shot: Int?

    private var app: SourceClient.CatalogApp { item.app }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    RemoteIcon(url: app.iconURL, size: 96)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name).font(.title2.bold())
                        if !app.developer.isEmpty { Text(app.developer).font(.subheadline).foregroundStyle(.secondary) }
                        GetButton(item: item).padding(.top, 4)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal)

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

                if let latest = app.versions.first {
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
                    if let latest = app.versions.first { fact("Version", latest.version) }
                    if let minimum = app.minimumOS, !minimum.isEmpty { fact("iOS minimum", compatibility(minimum)) }
                    fact("Jailbreak", jailbreak)
                    fact("Source", item.sourceName)
                    if !app.category.isEmpty { fact("Catégorie", StoreCategory.info(app.category).name) }
                    if let size = app.versions.first?.size, size > 0 { fact("Taille", ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    fact("Identifiant", app.bundleID)
                }
                .padding(.horizontal)
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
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

// MARK: - Ajouter une source

/// Feuille du bouton « + » : un lien, ou une source proposée.
struct AddSourceSheet: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Binding var isPresented: Bool
    /// Lien à lire une fois la feuille fermée : l'aperçu s'ouvre dans sa propre feuille.
    @State private var pending: String?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            if let link = pending { pending = nil; model.startLink(link) }
        }) {
            AddSourceView { link in pending = link; isPresented = false }.environmentObject(model)
        }
    }
}

struct AddSourceView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let open: (String) -> Void
    @State private var link = ""

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Lien de la source", text: $link)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit { if !trimmed.isEmpty { open(trimmed) } }
                        PasteButton(payloadType: String.self) { texts in
                            Task { @MainActor in link = texts.first ?? link }
                        }
                        .labelStyle(.iconOnly).buttonBorderShape(.capsule)
                    }
                    Button("Ajouter") { open(trimmed) }.disabled(trimmed.isEmpty || model.isBusy)
                } footer: { InfoNote {
                    Text("Une source AltStore / SideStore (lien .json) donne une liste d'apps à installer. Un lien GitHub (github.com/…/…) ajoute la dernière .ipa du dépôt à Mes apps et le garde comme source. Un dépôt qui ne publie que des .deb ne peut pas servir : un .deb est un tweak pour iPhone jailbreaké, pas une app.")
                } }
                Section("Sources proposées") {
                    ForEach(SourceStore.builtin) { source in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name)
                                Text(source.about).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if SourceStore.userSources.contains(source.link) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Ajoutée")
                            } else {
                                Button { model.addUserSource(source.link) } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                                    .buttonStyle(.borderless).accessibilityLabel("Ajouter")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Ajouter une source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Fermer") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

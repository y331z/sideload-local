import SwiftUI
import ImageIO

/// Page ouverte depuis la bibliothèque. Une page poussée, pas une feuille : la demande de code
/// d'Apple s'ouvre elle-même dans une feuille et ne pourrait pas passer par-dessus.
enum SidePanel: String, Hashable, Identifiable {
    case account
    var id: String { rawValue }
}

// MARK: - Icônes venant d'Internet

/// Icônes déjà téléchargées : pas de clignotement en changeant de catégorie ou en défilant.
enum RemoteIconCache {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 400
        return cache
    }()

    static func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    static func load(_ url: URL) async -> UIImage? {
        if let image = cached(url) { return image }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 300]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: small)
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

// MARK: - Carte à onglets

/// Carte dont l'onglet choisi dépasse en haut, comme un intercalaire.
struct TabCardShape: Shape {
    /// Position de l'onglet (décimale pendant l'animation).
    var index: Double
    let slots: Int
    let tabHeight: Double
    var radius = 24.0

    var animatableData: Double {
        get { index }
        set { index = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let width = Double(rect.width), height = Double(rect.height)
        let slot = width / Double(max(slots, 1))
        let left = min(max(index * slot, 0), width - slot), right = left + slot
        // Contre un bord, l'onglet prolonge le côté de la carte : plus d'arrondi ni de creux.
        let a = min(radius, left / 2), b = min(radius, (width - right) / 2)
        let r = min(radius, slot / 2)
        let k = 0.5523

        var path = Path()
        var here = CGPoint(x: 0, y: tabHeight + a)
        path.move(to: here)
        func line(_ x: Double, _ y: Double) {
            here = CGPoint(x: x, y: y)
            path.addLine(to: here)
        }
        func corner(_ cx: Double, _ cy: Double, to x: Double, _ y: Double) {
            let start = here
            here = CGPoint(x: x, y: y)
            path.addCurve(to: here,
                          control1: CGPoint(x: start.x + (cx - start.x) * k, y: start.y + (cy - start.y) * k),
                          control2: CGPoint(x: x + (cx - x) * k, y: y + (cy - y) * k))
        }
        corner(0, tabHeight, to: a, tabHeight)
        line(left - a, tabHeight)
        corner(left, tabHeight, to: left, tabHeight - a)
        line(left, r)
        corner(left, 0, to: left + r, 0)
        line(right - r, 0)
        corner(right, 0, to: right, r)
        line(right, tabHeight - b)
        corner(right, tabHeight, to: right + b, tabHeight)
        line(width - b, tabHeight)
        corner(width, tabHeight, to: width, tabHeight + b)
        line(width, height - radius)
        corner(width, height, to: width - radius, height)
        line(radius, height)
        corner(0, height, to: 0, height - radius)
        path.closeSubpath()
        return path.offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

/// Une catégorie à la fois : ses trois dernières apps, et le reste derrière « 12 apps ».
private struct CategoryCard: View {
    let apps: [StoreApp]
    @AppStorage("storeCategory") private var saved = ""
    private let tabHeight = 48.0

    private var categories: [String] {
        let present = Set(apps.map(\.app.category))
        let known = StoreCategory.order.filter(present.contains)
        // Catégories inconnues : rangées à la fin. Neuf onglets au plus, tout reste dans le menu.
        return known + present.subtracting(known).sorted()
    }

    var body: some View {
        let all = categories
        let tabs = Array(all.prefix(8))
        let current = all.contains(saved) ? saved : all.first ?? ""
        let slots = max(tabs.count, 6)
        let position = tabs.firstIndex(of: current) ?? tabs.count - 1
        let info = StoreCategory.info(current)
        let inside = apps.filter { $0.app.category == current }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        let color = StoreCategory.color(current)
        let shape = TabCardShape(index: Double(max(position, 0)), slots: slots, tabHeight: tabHeight)

        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<slots, id: \.self) { slot in
                    if slot < tabs.count {
                        tab(tabs[slot], selected: slot == position)
                    } else {
                        Color.clear.frame(maxWidth: .infinity).accessibilityHidden(true)
                    }
                }
            }
            .frame(height: tabHeight)

            VStack(spacing: 14) {
                HStack {
                    Menu {
                        ForEach(all, id: \.self) { id in
                            Button { choose(id) } label: { Label(StoreCategory.info(id).name, systemImage: StoreCategory.info(id).symbol) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(info.name).font(.title3.bold()).lineLimit(1)
                            Image(systemName: "chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 12)
                    NavigationLink(value: StoreRoute.category(current)) {
                        HStack(spacing: 4) {
                            Text("\(inside.count) apps")
                            Image(systemName: "chevron.right").font(.footnote.bold())
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
                DiscoverRows(items: Array(inside.prefix(3)))
                    .id(current)
                    .transition(.opacity)
            }
            .padding(16)
        }
        .buttonStyle(.plain)
        .background {
            shape.fill(Color(.secondarySystemGroupedBackground))
                .overlay { shape.fill(LinearGradient(colors: [color.opacity(0.42), color.opacity(0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)) }
                .overlay { shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.5) }
        }
    }

    private func tab(_ id: String, selected: Bool) -> some View {
        Button { choose(id) } label: {
            Image(systemName: StoreCategory.info(id).symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(StoreCategory.info(id).name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ id: String) {
        withAnimation(.snappy(duration: 0.3)) { saved = id }
    }
}

// MARK: - Lignes et tuiles

/// Icône, nom, auteur et version ; à droite « Obtenir », ou la date.
private struct DiscoverRows: View {
    let items: [StoreApp]
    var dates = false
    @ObservedObject private var favorites = FavoriteStore.shared
    @ObservedObject private var store = StoreModel.shared
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                let choose = !dates && store.needsChoice(item) && model.owned(store.bundles(item)) == nil
                HStack(spacing: 12) {
                    NavigationLink(value: StoreRoute.app(item)) {
                        HStack(spacing: 14) {
                            RemoteIcon(url: item.app.iconURL, size: 50)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(item.app.name).font(.body.weight(.medium)).lineLimit(1)
                                    if favorites.contains(item) { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).accessibilityLabel("Favori") }
                                }
                                Text(item.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if choose { ChooseLabel() }
                            if dates, let date = item.date {
                                Text(date.formatted(.dateTime.day().month(.abbreviated)))
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { FavoriteMenuItem(item: item) }
                    if !dates, !choose { GetButton(item: item) }
                }
                .padding(.vertical, 8)
                if item.id != items.last?.id { Divider().padding(.leading, 64) }
            }
        }
    }
}

private struct FeaturedTile: View {
    let item: StoreApp

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let tint = item.app.tint.flatMap(StoreCategory.hex) ?? StoreCategory.color(item.app.category)
        NavigationLink(value: StoreRoute.app(item)) {
            HStack(spacing: 12) {
                RemoteIcon(url: item.app.iconURL, size: 46)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(item.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background {
                shape.fill(Color(.secondarySystemGroupedBackground))
                    .overlay { shape.fill(LinearGradient(colors: [tint.opacity(0.38), tint.opacity(0.03)], startPoint: .leading, endPoint: .trailing)) }
                    .overlay { shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5) }
            }
            .contentShape(shape)
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - Accueil

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var path: [StoreRoute] = []
    @State private var settingUp = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HStack(spacing: 10) {
                        Text("Accueil").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        if !downloads.items.isEmpty {
                            RoundButton(systemImage: "arrow.down", label: "Téléchargements") { path = [.downloads] }
                        }
                        RoundButton(systemImage: "magnifyingglass", label: "Rechercher") { path = [.store(searching: true)] }
                    }
                    HStack(spacing: 10) {
                        action("Store", "bag.fill", .store(searching: false))
                        action("Sources", "shippingbox.fill", .sources)
                        action("Favoris", "star.fill", .favorites)
                        action("Restaurer", "clock.arrow.circlepath", .restore)
                    }
                    content
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            // L'heure et la batterie restent lisibles quand la page défile dessous.
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0).background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: .top)
            }
            .toolbar(.hidden, for: .navigationBar)
            // Un lien vient d'être ajouté : on montre le Store, où ses apps arrivent.
            .onChange(of: store.adding) { _, host in if host != nil { path = [.store(searching: false)] } }
            .navigationDestination(for: StoreRoute.self) { StoreRouteView(route: $0) }
            .navigationDestination(isPresented: $settingUp) { SetupView() }
            .task { await store.load() }
            #if targetEnvironment(simulator)
            .onAppear(perform: showTestedScreen)
            #endif
        }
    }

    #if targetEnvironment(simulator)
    /// simulateur.sh ouvre chaque écran avec « -ecran … » pour vérifier qu'il s'affiche.
    private func showTestedScreen() {
        switch UserDefaults.standard.string(forKey: "ecran") {
        case "store": path = [.store(searching: false)]
        case "sources": path = [.sources]
        case "restaurer": path = [.restore]
        case "bibliotheque": model.tab = 0
        case "reglages": model.tab = 5
        case "favoris": path = [.favorites]
        case "telegram":
            path = [.telegram]
            Task { await TelegramModel.shared.probe() }
        case "fiche":
            // Une app avec plusieurs versions, mise en favori pour l'essai suivant.
            Task {
                await store.load()
                guard let app = (store.titles.first { store.needsChoice($0) } ?? store.titles.first { store.choices($0).count > 1 }) else { return }
                if !FavoriteStore.shared.contains(app) { FavoriteStore.shared.toggle(app) }
                path = [.app(app)]
            }
        case "gps": SoloModel.shared.open(.tool(.gps))
        default: break
        }
    }
    #endif

    private func action(_ title: LocalizedStringKey, _ symbol: String, _ route: StoreRoute) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return Button { path = [route] } label: {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 24, weight: .semibold)).foregroundStyle(.tint).frame(height: 28)
                Text(title).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background(Color(.secondarySystemGroupedBackground), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5) }
            .contentShape(shape)
        }
        .buttonStyle(PressStyle())
    }

    @ViewBuilder private var content: some View {
        CopiedLinkBanner()
        if let update = model.latestKnownUpdate {
            NoticeRow(text: "Solo \(update.version) est disponible", symbol: "arrow.down.circle.fill", tint: .green) { model.openUpdates() }
        }
        if !model.isReady {
            NoticeRow(text: "Pour commencer : prépare Solo en quelques étapes", symbol: "sparkles", tint: .orange) { settingUp = true }
        }
        OnThisPhone()
        if !model.appsWithUpdates.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                NavigationLink(value: StoreRoute.updates) {
                    HStack {
                        Label("Mises à jour des apps", systemImage: "arrow.down.app")
                        Spacer()
                        Text("\(model.appsWithUpdates.count)").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                UpdateAllButton()
            }
            .modifier(StoreCard())
        }
        RecentlyAdded()
    }
}

// MARK: - Store

/// Apps de toutes les sources, avec la recherche en haut.
struct StorePage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared
    @State private var query = ""
    @State private var searching: Bool

    /// `searching` : ouvre directement le clavier (loupe de l'accueil).
    init(searching: Bool) { _searching = State(initialValue: searching) }

    private var featured: [StoreApp] {
        let chosen = store.titles.filter(\.featured)
        let list = (chosen.isEmpty ? store.titles.filter { !$0.app.screenshots.isEmpty } : chosen).prefix(6)
        // Deux par ligne : pas de tuile seule à la fin.
        return Array(list.count > 1 ? list.prefix(list.count / 2 * 2) : list)
    }
    private var recent: [StoreApp] {
        Array(store.titles.filter { $0.date != nil }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.prefix(8))
    }

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespaces)
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                if text.isEmpty { discover } else { results(text) }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Store")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Rechercher une app")
        .task(id: SourceStore.userSources) { await store.load() }
        .refreshable {
            await uninterrupted {
                await store.load(force: true)
                await model.checkAppUpdates(manual: true)
            }
        }
    }

    @ViewBuilder private func results(_ text: String) -> some View {
        // Les apps dont le nom correspond d'abord ; celles qui en parlent dans leur description ensuite.
        let found = Array(store.search(text).prefix(60))
        if found.isEmpty { ContentUnavailableView.search(text: text) } else { DiscoverRows(items: found).modifier(StoreCard())
                // Fichiers Telegram de cette recherche : lus maintenant, ils rejoignent la ligne de leur app.
                .task(id: text) {
                    try? await Task.sleep(for: .seconds(0.7))
                    guard !Task.isCancelled else { return }
                    let unknown = store.unknownTelegram(text)
                    Task { await store.inspectTelegram(unknown) }
                }
        }
    }

    @ViewBuilder private var discover: some View {
        if let host = store.adding {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ajout de \(host)").font(.body.weight(.medium)).lineLimit(1)
                    Text(store.addingStep).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .modifier(StoreCard())
        } else if let notice = store.notice {
            Label(notice, systemImage: "checkmark.circle.fill").font(.subheadline.weight(.medium)).foregroundStyle(.green)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(StoreCard())
        }
        if store.apps.isEmpty, store.adding == nil { empty }
        if !store.failed.isEmpty {
            Label("Sources injoignables : \(store.failed.joined(separator: ", "))", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
        if !store.apps.isEmpty { CategoryCard(apps: store.titles) }
        if !featured.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("À la une").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("Choix des sources").font(.subheadline).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                    ForEach(featured) { FeaturedTile(item: $0) }
                }
            }
        }
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    NavigationLink(value: StoreRoute.all) {
                        HStack(spacing: 6) {
                            Text("Nouveautés").font(.title2.bold())
                            Image(systemName: "chevron.right").font(.headline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Toutes les apps")
                    Spacer()
                    Text("\(store.titles.count) apps").font(.subheadline).foregroundStyle(.secondary)
                }
                DiscoverRows(items: recent, dates: true).modifier(StoreCard())
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if store.loading {
            HStack(spacing: 10) { ProgressView(); Text("Lecture des sources…").foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity).padding(.vertical, 60)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "bag").font(.largeTitle).foregroundStyle(.secondary)
                Text(SourceStore.userSources.isEmpty ? "Ajoute une source pour remplir le Store." : "Aucune app dans tes sources.").font(.headline)
                Text("Une source est un lien AltStore ou SideStore (.json) qui donne une liste d'apps.").font(.caption).foregroundStyle(.secondary)
                NavigationLink(value: StoreRoute.sources) { Text("Ajouter une source") }.buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .modifier(StoreCard())
        }
    }
}

// MARK: - Sources

struct SourcesPage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = StoreModel.shared
    @ObservedObject private var telegram = TelegramModel.shared
    @State private var link = ""

    var body: some View {
        let links = SourceStore.userSources
        let proposed = SourceStore.builtin.filter { !links.contains($0.link) }
        List {
            Section {
                HStack(spacing: 10) {
                    TextField("Colle un lien", text: $link)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(addLink)
                    Button("Ajouter", action: addLink)
                        .buttonStyle(.accent).buttonBorderShape(.capsule)
                        .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || store.adding != nil)
                }
            } footer: { Text("Un site, une source, un dépôt GitHub ou un canal Telegram (t.me/nom) : ses apps arrivent dans le Store.") }
            Section {
                NavigationLink(value: StoreRoute.telegram) {
                    HStack {
                        Label("Telegram", systemImage: "paperplane.fill")
                        Spacer()
                        Text(telegram.connected ? "Connecté" : "Se connecter").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } footer: { Text(telegram.connected ? "Choisis tes canaux, même privés." : "Facultatif : sans connexion, colle l'adresse d'un canal public plus haut.") }
            Section {
                ForEach(links, id: \.self) { link in
                    let apps = store.apps.filter { $0.link == link }
                    NavigationLink(value: StoreRoute.catalog(link)) {
                        HStack(spacing: 12) {
                            RemoteIcon(url: apps.first?.app.iconURL, size: 40)
                            Text(SourceStore.name(link)).lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(apps.count) apps").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { $0.map { links[$0] }.forEach(model.removeUserSource) }
            } header: { Text("Mes sources") } footer: { Text("Glisse une source vers la gauche pour la supprimer.") }
            if !proposed.isEmpty {
                Section("Sources proposées") {
                    ForEach(proposed) { source in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name)
                                Text(source.about).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { model.addUserSource(source.link) } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                                .buttonStyle(.borderless).accessibilityLabel("Ajouter")
                        }
                    }
                }
            }
        }
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: links) { await store.load() }
        .refreshable { await store.load(force: true) }
    }

    private func addLink() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        link = ""
        model.startLink(text)
    }
}

struct StoreCard: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        content
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5) }
    }
}

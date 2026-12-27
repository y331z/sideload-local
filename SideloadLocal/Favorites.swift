import SwiftUI

/// Apps du Store marquées d'une étoile.
@MainActor
final class FavoriteStore: ObservableObject {
    static let shared = FavoriteStore()
    nonisolated static let key = "storeFavorites"

    /// Copie légère de chaque app : la page s'affiche même avant la lecture des sources.
    @Published private(set) var items: [StoreApp] = []

    private init() { reload() }

    /// Relit les favoris (lancement, ou restauration d'une sauvegarde).
    func reload() {
        let text = UserDefaults.standard.string(forKey: Self.key) ?? ""
        var seen = Set<String>()
        items = ((try? JSONDecoder().decode([StoreApp].self, from: Data(text.utf8))) ?? []).filter { seen.insert($0.favoriteKey).inserted }
    }

    func contains(_ item: StoreApp) -> Bool {
        let store = StoreModel.shared, key = store.groupID(item)
        return items.contains { store.groupID($0) == key }
    }

    func toggle(_ item: StoreApp) {
        let store = StoreModel.shared, key = store.groupID(item)
        if contains(item) { items.removeAll { store.groupID($0) == key } } else { items.insert((store.title(item) ?? item).light, at: 0) }
        save()
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    func move(from: IndexSet, to: Int) {
        items.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: Self.key) }
    }
}

extension StoreApp {
    /// Un favori est un titre, quels que soient le tweak, la source et la version.
    var favoriteKey: String { group ?? app.bundleID }

    fileprivate var light: StoreApp {
        var versions = Array(app.versions.prefix(1))
        for i in versions.indices { versions[i].notes = "" }
        let small = SourceClient.CatalogApp(bundleID: app.bundleID, name: app.name, developer: app.developer, subtitle: String(app.subtitle.prefix(200)),
                                            iconURL: app.iconURL, versions: versions, category: app.category, minimumOS: app.minimumOS, tint: app.tint)
        return StoreApp(app: small, link: link, sourceName: sourceName, featured: false, repository: repository, isFile: isFile, group: group)
    }
}

/// Étoile de la fiche d'une app.
struct FavoriteButton: View {
    let item: StoreApp
    @ObservedObject private var favorites = FavoriteStore.shared

    var body: some View {
        let on = favorites.contains(item)
        Button { favorites.toggle(item) } label: {
            Image(systemName: on ? "star.fill" : "star").foregroundStyle(on ? Color.yellow : Color.primary)
        }
        .accessibilityLabel(on ? "Retirer des favoris" : "Ajouter aux favoris")
    }
}

/// Même action, dans le menu d'un appui long.
struct FavoriteMenuItem: View {
    let item: StoreApp
    @ObservedObject private var favorites = FavoriteStore.shared

    var body: some View {
        let on = favorites.contains(item)
        Button { favorites.toggle(item) } label: {
            Label(on ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: on ? "star.slash" : "star")
        }
    }
}

struct FavoritesPage: View {
    @ObservedObject private var favorites = FavoriteStore.shared
    @ObservedObject private var store = StoreModel.shared

    var body: some View {
        List {
            ForEach(favorites.items, id: \.favoriteKey) { StoreRow(item: store.title($0) ?? $0) } // la ligne à jour, si ses sources sont lues
                .onDelete { favorites.remove(at: $0) }
                .onMove { favorites.move(from: $0, to: $1) }
        }
        .overlay {
            if favorites.items.isEmpty {
                ContentUnavailableView("Aucun favori", systemImage: "star", description: Text("Ouvre une app du Store et touche l'étoile en haut à droite."))
            }
        }
        .navigationTitle("Favoris")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !favorites.items.isEmpty { EditButton() } }
        .task { await store.load() }
        .refreshable { await store.load(force: true) }
    }
}

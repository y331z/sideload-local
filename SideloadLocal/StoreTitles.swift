import SwiftUI

/// Une IPA précise : cette app, ce tweak, cette source, cette version.
struct StoreChoice: Identifiable, Hashable {
    let app: StoreApp
    let version: AvailableVersion
    /// Tweak annoncé dans le nom ; vide si la source ne le dit pas.
    let tweak: String
    /// Numéro du tweak (« 1.0.5 b5 »).
    let build: String

    var id: String { app.link + "#" + app.app.name + "#" + version.id }
    var tweakKey: String { tweak.lowercased() }
}

/// Toutes les apps du Store, une par titre.
struct TitleIndex {
    /// Une ligne par titre, celle de sa version la plus récente.
    var titles: [StoreApp] = []
    /// Toutes les apps de chaque titre.
    var variants: [String: [StoreApp]] = [:]
    /// Identifiant d'app → titre.
    var groupOf: [String: String] = [:]
    /// Titres proposés avec plusieurs tweaks : il faut choisir.
    var several: Set<String> = []

    init() {}

    init(_ apps: [StoreApp]) {
        // 1. Même identifiant d'app : la même app d'origine, tweakée ou non.
        var order: [String] = []
        for app in apps {
            let bundle = app.app.bundleID
            if variants[bundle] == nil { order.append(bundle) }
            variants[bundle, default: []].append(app)
        }
        // 2. Même titre, autre identifiant (certaines sources le changent).
        var byTitle: [String: String] = [:]
        var names: [String: String] = [:]
        var kept: [String] = []
        for bundle in order {
            let group = variants[bundle] ?? []
            let title = VariantName.title(group.map(\.app.name))
            let key = title.lowercased()
            // « Fruit Ninja 2.0 » raccourci par nous ne suffit pas : le nom exact doit exister.
            let exact = group.contains { VariantName.withoutBrackets($0.app.name).lowercased() == key }
            if exact, let other = byTitle[key] {
                variants[other, default: []] += group
                variants[bundle] = nil
                groupOf[bundle] = other
            } else {
                if exact { byTitle[key] = bundle }
                groupOf[bundle] = bundle
                names[bundle] = title
                kept.append(bundle)
            }
        }
        // 3. La ligne affichée.
        for id in kept {
            guard let group = variants[id], let first = group.first else { continue }
            if group.count == 1 {
                titles.append(Self.line(first, id: id, name: first.app.name, group: group, note: nil))
                continue
            }
            let title = names[id] ?? first.app.name
            var tweaks = Set<String>()
            var latest = first
            for app in group {
                tweaks.insert(app.variant(title).tweak.lowercased())
                if let a = app.app.versions.first, let b = latest.app.versions.first, VersionSort.isNewer((a.version, a.date), than: (b.version, b.date)) { latest = app }
            }
            if tweaks.count > 1 { several.insert(id) }
            let sources = Set(group.map(\.link)).count
            let note = [latest.app.versions.first?.version ?? "", tweaks.count > 1 ? String(localized: "\(tweaks.count) tweaks") : "",
                        sources > 1 ? String(localized: "\(sources) sources") : ""].filter { !$0.isEmpty }.joined(separator: " · ")
            titles.append(Self.line(latest, id: id, name: title, group: group, note: note))
        }
    }

    private static func line(_ item: StoreApp, id: String, name: String, group: [StoreApp], note: String?) -> StoreApp {
        let app = item.app
        let category = app.category.isEmpty ? group.first { !$0.app.category.isEmpty }?.app.category ?? "" : app.category
        let lead = SourceClient.CatalogApp(bundleID: id, name: name, developer: app.developer, subtitle: app.subtitle,
                                           iconURL: app.iconURL ?? group.first { $0.app.iconURL != nil }?.app.iconURL,
                                           versions: app.versions, about: app.about, category: category, screenshots: app.screenshots,
                                           minimumOS: app.minimumOS, tint: app.tint)
        return StoreApp(app: lead, link: item.link, sourceName: item.sourceName, featured: group.contains(where: \.featured),
                        repository: item.repository, isFile: item.isFile, files: item.files, group: id, note: note)
    }
}

extension StoreModel {
    /// Titre auquel appartient une app (ou elle-même si sa source n'est pas encore lue).
    func groupID(_ item: StoreApp) -> String { index.groupOf[item.app.bundleID] ?? item.group ?? item.app.bundleID }

    /// La ligne à jour d'un titre.
    func title(_ item: StoreApp) -> StoreApp? { titleByID[groupID(item)] }

    func needsChoice(_ item: StoreApp) -> Bool { item.group.map { index.several.contains($0) } ?? false }

    /// Nom complet, avec le tweak, gardé dans la bibliothèque : « Halide (Ombre 1.0.5) ».
    func variantName(_ item: StoreApp) -> String {
        guard item.isTelegram else { return item.app.name }
        let title = titleByID[groupID(item)]?.app.name ?? VariantName.title([item.app.name])
        let name = item.variant(title)
        let detail = [name.tweak, name.build].filter { !$0.isEmpty }.joined(separator: " ")
        return detail.isEmpty ? title : "\(title) (\(detail))"
    }

    /// Tous les identifiants d'app d'un titre ; un seul pour une app précise.
    func bundles(_ item: StoreApp) -> Set<String> { item.group == nil ? [item.app.bundleID] : Set((index.variants[groupID(item)] ?? [item]).map(\.app.bundleID)) }

    /// Toutes les IPA d'un titre, de la plus récente à la plus ancienne.
    func choices(_ item: StoreApp) -> [StoreChoice] {
        let id = groupID(item)
        if let known = choiceCache[id] { return known }
        let variants = index.variants[id] ?? [item]
        let title = VariantName.title(variants.map(\.app.name))
        let list = variants.flatMap { app -> [StoreChoice] in
            let name = app.variant(title)
            return app.app.versions.map { StoreChoice(app: app, version: $0, tweak: name.tweak, build: name.build == $0.version ? "" : name.build) }
        }
        let sorted = list.sorted { a, b in
            if VersionSort.isNewer((a.version.version, a.version.date), than: (b.version.version, b.version.date)) { return true }
            if VersionSort.isNewer((b.version.version, b.version.date), than: (a.version.version, a.version.date)) { return false }
            return VersionSort.isNewer((a.build, nil), than: (b.build, nil))
        }
        // Sources pas encore lues : on ne retient pas cette réponse.
        if index.variants[id] != nil { choiceCache[id] = sorted }
        return sorted
    }

    /// Même tweak, de la même source, que l'app de la bibliothèque ?
    func isSame(_ choice: StoreChoice, _ mine: SideloadedApp) -> Bool { isSame(choice, mine, tweak: tweak(of: mine, in: choice.app)) }

    private func isSame(_ choice: StoreChoice, _ mine: SideloadedApp, tweak: String) -> Bool {
        choice.tweakKey == tweak && choice.app.app.bundleID == mine.sourceBundleID && (mine.source == nil || mine.source == choice.app.updateSource)
    }

    private func tweak(of mine: SideloadedApp, in item: StoreApp) -> String {
        VariantName.parse(mine.variant ?? mine.name, title: titleByID[groupID(item)]?.app.name ?? VariantName.title([item.app.name])).tweak.lowercased()
    }

    /// Ce que propose une ligne sans rien choisir. `mine` : l'app déjà dans la bibliothèque.
    func preferred(_ item: StoreApp, _ mine: SideloadedApp?) -> StoreChoice? {
        let all = choices(item)
        // Liste d'une source : exactement cette app.
        if item.group == nil {
            return all.first { $0.app.link == item.link && $0.app.app.name == item.app.name && $0.app.app.bundleID == item.app.bundleID }
                ?? item.app.versions.first.map { StoreChoice(app: item, version: $0, tweak: "", build: "") }
        }
        guard let mine else { return all.first }
        let tweak = tweak(of: mine, in: item)
        return all.first { isSame($0, mine, tweak: tweak) }
    }

    /// Titres qui correspondent à une recherche, y compris par le nom d'un tweak.
    func search(_ text: String) -> [StoreApp] {
        var levels: [[StoreApp]] = [[], [], [], []]
        for title in titles {
            var best = title.rank(text)
            if best != 0, let group = index.variants[title.group ?? ""], group.count > 1 {
                for app in group { if let rank = app.rank(text) { best = min(best ?? 3, max(rank, 1)) } }
            }
            if let best { levels[best].append(title) }
        }
        return Array(levels.joined())
    }
}

/// « Choisir » : plusieurs tweaks existent, la fiche s'ouvre pour en prendre un.
struct ChooseLabel: View {
    var body: some View {
        Text("Choisir").font(.body.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 7)
            .background(Color(.tertiarySystemFill), in: Capsule())
    }
}

/// Une ligne « Tweak   Ombre ⌄ » de la fiche.
struct ChoiceMenu: View {
    let title: LocalizedStringKey
    let options: [(id: String, label: String)]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            let label = options.first { $0.id == selection }?.label ?? options.first?.label ?? ""
            if options.count > 1 {
                Menu {
                    Picker(title, selection: $selection) { ForEach(options, id: \.id) { Text($0.label).tag($0.id) } }
                } label: {
                    HStack(spacing: 6) {
                        Text(label).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .fontWeight(.medium)
                    .foregroundStyle(Color.primary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Text(label).lineLimit(1).frame(minHeight: 44)
            }
        }
        .font(.subheadline)
    }
}

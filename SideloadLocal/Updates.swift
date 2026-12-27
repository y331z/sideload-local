import Foundation

// MARK: - Sources de mises à jour

/// Où chercher les nouvelles versions d'une app.
struct UpdateSource: Codable, Hashable {
    enum Kind: String, Codable { case github, altstore }
    var kind: Kind
    /// « propriétaire/dépôt » pour GitHub, URL du JSON pour une source AltStore.
    var location: String

    /// Nom court affiché (« GitHub · moi/gps-local », « Source · exemple.com »).
    var label: String {
        switch kind {
        case .github: return "GitHub · \(location)"
        case .altstore: return "Source · \(URL(string: location)?.host ?? location)"
        }
    }

    /// Lit un lien collé : dépôt GitHub (lien ou « moi/depot ») ou source AltStore (URL).
    static func parse(_ text: String) -> UpdateSource? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let url = URL(string: t), let host = url.host?.lowercased(), url.scheme?.hasPrefix("http") == true {
            if host == "github.com" || host == "www.github.com" {
                let parts = url.path.split(separator: "/").map(String.init)
                guard parts.count >= 2 else { return nil }
                return UpdateSource(kind: .github, location: "\(parts[0])/\(parts[1].replacingOccurrences(of: ".git", with: ""))")
            }
            return UpdateSource(kind: .altstore, location: t)
        }
        let parts = t.split(separator: "/")
        if parts.count == 2, !t.contains(" ") { return UpdateSource(kind: .github, location: t) }
        return nil
    }
}

/// Une version disponible dans une source.
struct AvailableVersion: Codable, Hashable, Identifiable {
    var id: String { url.absoluteString + "#" + version }
    var version: String
    var url: URL
    var date: Date?
    var notes: String
    var size: Int64
    var prerelease = false
    /// Nom de la source (affichage).
    var sourceName: String
}

/// Résultat d'une lecture de source.
struct SourceVersions {
    var versions: [AvailableVersion]
    /// Explication quand il n'y a rien d'installable (ex. que des .deb).
    var note: String?
}

// MARK: - Comparaison de versions

enum VersionOrder { case newer, same, older, unknown }

enum VersionCompare {
    /// Découpe « 7.5.1-9.2.2 » en groupes [[7,5,1],[9,2,2]] (séparateurs - _ espace +).
    static func groups(_ v: String) -> [[Int]] {
        let cleaned = v.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).lowercased()
        return cleaned.split(whereSeparator: { "-_ +".contains($0) }).map { group in
            group.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        }.filter { !$0.isEmpty }
    }

    private static func compareGroup(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// `candidate` comparée à `installed`. « newer » seulement si aucun des numéros ne
    /// baisse (ex. 7.5.1-9.2.2 → 7.6.0-9.2.2) ; si l'un monte et l'autre baisse, ou si
    /// le format change, c'est « unknown » : jamais proposé tout seul.
    static func compare(_ candidate: String, to installed: String) -> VersionOrder {
        let a = groups(candidate), b = groups(installed)
        guard !a.isEmpty, !b.isEmpty else { return candidate == installed ? .same : .unknown }
        guard a.count == b.count else { return .unknown }
        let results = zip(a, b).map { compareGroup($0, $1) }
        if results.allSatisfy({ $0 == 0 }) { return .same }
        if results.allSatisfy({ $0 >= 0 }) { return .newer }
        if results.allSatisfy({ $0 <= 0 }) { return .older }
        return .unknown
    }
}

// MARK: - Lecture des sources

enum SourceClient {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func json(_ url: URL) async throws -> Any {
        var request = URLRequest(url: url)
        request.setValue("application/json, application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("SideloadLocal/\(AppModel.currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 || status == 429 { throw EngineError(message: "\(url.host ?? "serveur") limite les demandes : réessaie plus tard.") }
        guard status == 200 else { throw EngineError(message: "\(url.host ?? "serveur") a répondu \(status)") }
        return try JSONSerialization.jsonObject(with: data)
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withFullDate]
        return iso.date(from: String(text.prefix(10)))
    }

    /// Texte recopié au format de Swift. Celui de JSONSerialization reste au format d'Objective-C :
    /// comparer des centaines d'apps bloquait l'interface plusieurs secondes.
    private static func text(_ value: Any?) -> String? {
        guard var text = value as? String else { return nil }
        text.makeContiguousUTF8()
        return text
    }

    private static func int64(_ value: Any?) -> Int64 {
        (value as? NSNumber)?.int64Value ?? 0
    }

    /// Versions de l'app `bundleID` (nom `appName`) dans la source, de la plus récente à la plus ancienne.
    static func versions(bundleID: String, appName: String, source: UpdateSource) async throws -> SourceVersions {
        switch source.kind {
        case .github: return try await githubVersions(repo: source.location, appName: appName)
        case .altstore:
            guard let url = URL(string: source.location) else { throw EngineError(message: "Lien de source invalide.") }
            let catalog = try await catalog(url)
            let candidates = catalog.apps.filter { $0.bundleID == bundleID }
            guard !candidates.isEmpty else {
                return SourceVersions(versions: [], note: "Cette source (\(catalog.name)) ne contient pas \(bundleID).")
            }
            // Plusieurs tweaks gardent le même identifiant : seulement les versions de celui qu'on a.
            let title = VariantName.title(candidates.map(\.name))
            let tweak = VariantName.parse(appName, title: title).tweak.lowercased()
            let same = candidates.count == 1 ? candidates : candidates.filter { VariantName.parse($0.name, title: title).tweak.lowercased() == tweak }
            let versions = same.count == 1 ? same[0].versions
                : same.flatMap(\.versions).sorted { VersionSort.isNewer(($0.version, $0.date), than: ($1.version, $1.date)) }
            return SourceVersions(versions: versions, note: versions.isEmpty ? "Aucune version de ce tweak dans cette source." : nil)
        }
    }

    /// Releases GitHub : chaque release avec une .ipa devient une version.
    static func githubVersions(repo: String, appName: String) async throws -> SourceVersions {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=40") else {
            throw EngineError(message: "Dépôt GitHub invalide.")
        }
        guard let releases = try await json(url) as? [[String: Any]] else { throw EngineError(message: "Réponse GitHub inattendue.") }
        var versions: [AvailableVersion] = []
        var debOnly = false
        let token = appName.lowercased().filter { $0.isLetter || $0.isNumber }
        for release in releases where (release["draft"] as? Bool) != true {
            let assets = release["assets"] as? [[String: Any]] ?? []
            let ipas = assets.filter { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
            if ipas.isEmpty {
                if assets.contains(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".deb") == true }) { debOnly = true }
                continue
            }
            // Plusieurs IPA : celle qui porte le nom de l'app, sinon la première.
            let asset = ipas.first { ($0["name"] as? String ?? "").lowercased().filter { $0.isLetter || $0.isNumber }.contains(token) && !token.isEmpty } ?? ipas[0]
            guard let link = asset["browser_download_url"] as? String, let file = URL(string: link), file.scheme == "https" else { continue }
            let tag = (release["tag_name"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            versions.append(AvailableVersion(version: tag.isEmpty ? (release["name"] as? String ?? "?") : tag,
                                             url: file, date: date(release["published_at"]),
                                             notes: (release["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                             size: int64(asset["size"]), prerelease: release["prerelease"] as? Bool ?? false,
                                             sourceName: "GitHub \(repo)"))
        }
        var note: String?
        if versions.isEmpty {
            note = debOnly
                ? "Ce dépôt ne publie que des .deb (tweaks pour iPhone jailbreaké), pas d'IPA. Un .deb ne s'installe pas tel quel : il faut une IPA où le tweak est déjà injecté (cherche une source AltStore ou une release .ipa de ce mod)."
                : "Aucune release avec un fichier .ipa dans ce dépôt."
        }
        return SourceVersions(versions: versions, note: note)
    }

    // MARK: Sources AltStore / SideStore

    struct CatalogApp: Identifiable, Hashable, Codable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let developer: String
        let subtitle: String
        let iconURL: URL?
        let versions: [AvailableVersion]
        var about = ""
        var category = ""
        var screenshots: [URL] = []
        /// iOS minimum de la dernière version.
        var minimumOS: String?
        /// Couleur choisie par la source (« #RRGGBB »).
        var tint: String?
    }

    struct Catalog {
        let name: String
        let apps: [CatalogApp]
        /// Identifiants mis en avant par la source.
        var featured: [String] = []
    }

    /// Captures : anciennes sources « screenshotURLs », nouvelles « screenshots » (liens,
    /// objets avec « imageURL », ou listes séparées iPhone / iPad).
    private static func screenshots(_ app: [String: Any]) -> [URL] {
        var raw = app["screenshots"] ?? app["screenshotURLs"]
        if let byDevice = raw as? [String: Any] { raw = byDevice["iphone"] ?? byDevice["ipad"] }
        return (raw as? [Any] ?? []).compactMap { item in
            let link = item as? String ?? (item as? [String: Any])?["imageURL"] as? String
            return link.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        }
    }

    /// Lit une source AltStore (format « apps » avec « versions », ou ancien format à plat).
    static func catalog(_ url: URL) async throws -> Catalog {
        guard let root = try await json(url) as? [String: Any] else { throw EngineError(message: "Ce lien n'est pas une source AltStore (JSON).") }
        let name = text(root["name"]) ?? url.host ?? "Source"
        let apps: [CatalogApp] = (root["apps"] as? [[String: Any]] ?? []).compactMap { app in
            guard let bundleID = text(app["bundleIdentifier"] ?? app["bundleID"]) else { return nil }
            var versions: [AvailableVersion] = []
            for v in app["versions"] as? [[String: Any]] ?? [] {
                guard let link = v["downloadURL"] as? String, let file = URL(string: link) else { continue }
                versions.append(AvailableVersion(version: text(v["version"]) ?? "?", url: file, date: date(v["date"]),
                                                 notes: text(v["localizedDescription"]) ?? "", size: int64(v["size"]),
                                                 sourceName: name))
            }
            if versions.isEmpty, let link = app["downloadURL"] as? String, let file = URL(string: link) {
                versions.append(AvailableVersion(version: text(app["version"]) ?? "?", url: file, date: date(app["versionDate"]),
                                                 notes: text(app["versionDescription"]) ?? "", size: int64(app["size"]),
                                                 sourceName: name))
            }
            let about = text(app["localizedDescription"]) ?? ""
            return CatalogApp(bundleID: bundleID, name: text(app["name"]) ?? bundleID,
                              developer: text(app["developerName"]) ?? "",
                              subtitle: text(app["subtitle"]) ?? about,
                              iconURL: (app["iconURL"] as? String).flatMap(URL.init(string:)), versions: versions,
                              about: about, category: (app["category"] as? String ?? "").lowercased(), screenshots: screenshots(app),
                              minimumOS: (app["versions"] as? [[String: Any]])?.first?["minOSVersion"] as? String ?? app["minOSVersion"] as? String,
                              tint: text(app["tintColor"]))
        }
        return Catalog(name: name, apps: grouped(apps), featured: root["featuredApps"] as? [String] ?? [])
    }

    /// Une seule app par nom, avec toutes ses versions, la plus récente en premier.
    static func grouped(_ apps: [CatalogApp]) -> [CatalogApp] {
        var order: [String] = []
        var groups: [String: [CatalogApp]] = [:]
        for app in apps {
            let key = app.bundleID + "|" + VersionSort.groupName(app.name, version: app.versions.first?.version ?? "")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(app)
        }
        return order.compactMap { key in
            guard let group = groups[key] else { return nil }
            // Une seule entrée : la source range déjà ses versions elle-même.
            if group.count == 1 { return group[0] }
            var seen = Set<URL>()
            let versions = group.flatMap(\.versions).filter { seen.insert($0.url).inserted }
                .sorted { VersionSort.isNewer(($0.version, $0.date), than: ($1.version, $1.date)) }
            // Description et icône : celles de l'entrée la plus récente.
            guard let latest = versions.first, let main = group.first(where: { $0.versions.contains(latest) }) else { return group[0] }
            return CatalogApp(bundleID: main.bundleID, name: main.name, developer: main.developer, subtitle: main.subtitle, iconURL: main.iconURL,
                              versions: versions, about: main.about, category: main.category,
                              screenshots: main.screenshots.isEmpty ? group.first { !$0.screenshots.isEmpty }?.screenshots ?? [] : main.screenshots,
                              minimumOS: main.minimumOS, tint: main.tint)
        }
    }

    /// Dépôts GitHub dont le nom ressemble à l'app et qui publient des .ipa (recherche automatique).
    static func searchGitHub(appName: String) async -> [UpdateSource] {
        let query = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
        guard let url = URL(string: "https://api.github.com/search/repositories?q=\(query)+ipa+in:name,description,readme&sort=stars&per_page=5"),
              let root = try? await json(url) as? [String: Any], let items = root["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { $0["full_name"] as? String }.map { UpdateSource(kind: .github, location: $0) }
    }
}

// MARK: - Sources enregistrées

enum SourceStore {
    struct Builtin: Identifiable, Hashable {
        var id: String { link }
        let name: String
        let about: String
        let link: String
    }

    /// Sources officielles, déjà là à la première ouverture. On peut les supprimer.
    static let builtin: [Builtin] = [
        Builtin(name: "AltStore", about: String(localized: "Delta et les apps de l'équipe AltStore"), link: "https://apps.altstore.io"),
        Builtin(name: "SideStore", about: String(localized: "L'app SideStore"), link: "https://apps.sidestore.io"),
        Builtin(name: "SideStore Team Picks", about: String(localized: "Émulateurs, jeux et outils choisis par SideStore"), link: "https://community-apps.sidestore.io/sidecommunity.json"),
        Builtin(name: "UTM", about: String(localized: "Machines virtuelles (Windows, Linux…)"), link: "https://alt.getutm.app"),
        Builtin(name: "DolphiniOS", about: String(localized: "Émulateur GameCube et Wii (JIT conseillé)"), link: "https://altstore.oatmealdome.me"),
        Builtin(name: "Provenance", about: String(localized: "Émulateur multi-consoles et iCube"), link: "https://provenance-emu.com/apps.json"),
        Builtin(name: "Manic EMU", about: String(localized: "Émulateur multi-consoles"), link: "https://apps.manicemu.site/altstore"),
        Builtin(name: "Geode", about: String(localized: "Mods pour Geometry Dash (il faut avoir le jeu)"), link: "https://ios-repo.geode-sdk.org/altsource/main.json"),
        Builtin(name: "iSH", about: String(localized: "Terminal Linux"), link: "https://ish.app/altstore.json"),
        Builtin(name: "iTorrent", about: String(localized: "Téléchargement de torrents"), link: "https://xitrix.github.io/iTorrent/AltStore.json"),
        Builtin(name: "LiveContainer", about: String(localized: "Lance des apps sans les installer une par une"), link: "https://github.com/LiveContainer/LiveContainer/releases/download/1.0/apps.json"),
        Builtin(name: "StikDebug", about: String(localized: "Active le JIT"), link: "https://stikdebug.xyz/index.json"),
        Builtin(name: "Aidoku", about: String(localized: "Lecteur de mangas"), link: "https://raw.githubusercontent.com/Aidoku/Aidoku/altstore/apps.json"),
        Builtin(name: "Feather", about: String(localized: "Signature d'apps avec un certificat"), link: "https://raw.githubusercontent.com/khcrysalis/Feather/main/app-repo.json"),
    ]

    /// Ajoute chaque source préinstallée une seule fois : supprimée, elle ne revient pas.
    static func installBuiltin() {
        let key = "builtinSourcesAdded"
        let done = UserDefaults.standard.stringArray(forKey: key) ?? []
        let new = builtin.map(\.link).filter { !done.contains($0) }
        guard !new.isEmpty else { return }
        let mine = userSources
        userSources = mine + new.filter { !mine.contains($0) }
        UserDefaults.standard.set(done + new, forKey: key)
    }

    /// Nom lisible d'une source : celui qu'elle annonce, sinon le nôtre, sinon son site.
    @MainActor static func name(_ link: String) -> String {
        StoreModel.shared.names[link] ?? builtin.first { $0.link == link }?.name ?? URL(string: link)?.host ?? link
    }

    /// Sources AltStore ajoutées par l'utilisateur.
    static var userSources: [String] {
        get { UserDefaults.standard.stringArray(forKey: "altSources") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "altSources") }
    }

    /// Liste de sources connues, rangée dans le dépôt GitHub de Solo
    /// (sources.json) : elle peut s'enrichir sans nouvelle version de l'app.
    static func knownSources() async -> [String] {
        guard !AppModel.repository.isEmpty,
              let url = URL(string: "https://raw.githubusercontent.com/\(AppModel.repository)/main/sources.json"),
              let list = try? await SourceClient.json(url) as? [String] else { return [] }
        return list
    }
}

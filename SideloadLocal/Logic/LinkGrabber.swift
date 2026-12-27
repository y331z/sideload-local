import Foundation

/// Liens utiles trouvés dans une page web, à la façon de JDownloader.
enum LinkGrabber {
    struct Found: Equatable {
        /// Fichiers .ipa ou .tipa.
        var apps: [URL] = []
        /// Fichiers .json qui sont peut-être des sources AltStore : à vérifier.
        var sources: [URL] = []
        /// Dépôts GitHub, « propriétaire/dépôt ».
        var repositories: [String] = []
        /// Fichiers .deb ou .dylib.
        var tweaks: [URL] = []
        /// Manifestes « itms-services », qui donnent l'adresse d'une .ipa.
        var manifests: [URL] = []
        /// Pages et scripts du même site, lus seulement si cette page ne donne rien.
        var pages: [URL] = []

        var isEmpty: Bool { apps.isEmpty && sources.isEmpty && repositories.isEmpty && tweaks.isEmpty && manifests.isEmpty }

        mutating func merge(_ other: Found) {
            func add<T: Hashable>(_ list: inout [T], _ new: [T]) {
                var seen = Set(list)
                list += new.filter { seen.insert($0).inserted }
            }
            add(&apps, other.apps)
            add(&sources, other.sources)
            add(&repositories, other.repositories)
            add(&tweaks, other.tweaks)
            add(&manifests, other.manifests)
            add(&pages, other.pages)
        }
    }

    private static let links = regex(#"\b(?:href|src)\s*=\s*["']([^"'<>]+)["']"#)
    private static let attributes = regex(#"\b(?:content|action|value|data-[a-z-]+)\s*=\s*["']([^"'<>]+)["']"#)
    private static let absolute = regex(#"([a-z][a-z0-9.+-]{2,30}:(?://|\?)[^\s"'`<>\\]+)"#)
    private static let relative = regex(#"["'`]([^"'`\s<>]+\.(?:ipa|tipa|json|deb|dylib|plist)(?:\?[^"'`\s<>]*)?)["'`]"#)
    /// Fichiers .json courants qui ne sont jamais des sources.
    private static let otherJSON: Set<String> = ["manifest.json", "package.json", "package-lock.json", "tsconfig.json", "asset-manifest.json", "composer.json"]
    /// Premières parties d'adresses GitHub qui ne sont pas des comptes.
    private static let githubPages: Set<String> = ["about", "apps", "collections", "contact", "customer-stories", "enterprise", "explore", "features",
                                                   "login", "join", "marketplace", "new", "notifications", "orgs", "pricing", "search", "security",
                                                   "settings", "signup", "site", "sponsors", "topics", "trending", "user-attachments"]

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    static func read(_ page: String, base: URL) -> Found {
        var text = page
        for (from, to) in [("\\/", "/"), ("\\u0026", "&"), ("\\u002F", "/"), ("&amp;", "&"), ("&#38;", "&"), ("&#x2F;", "/"), ("&#47;", "/")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        let whole = NSRange(text.startIndex..., in: text)
        var matches: [(Int, String)] = []
        var followable = Set<String>()
        for expression in [links, attributes, absolute, relative].compactMap({ $0 }) {
            for match in expression.matches(in: text, range: whole) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let link = String(text[range])
                matches.append((match.range(at: 1).location, link))
                if expression === links { followable.insert(link) }
            }
        }
        var found = Found()
        var seen = Set<String>()
        for (_, link) in matches.sorted(by: { $0.0 < $1.0 }) where seen.insert(link).inserted {
            var result = classify(link, base: base)
            if !followable.contains(link) { result.pages = [] }
            found.merge(result)
        }
        return found
    }

    /// Range un lien, y compris ceux des boutons « Ajouter à AltStore / SideStore / Feather… ».
    static func classify(_ link: String, base: URL) -> Found {
        let link = link.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ",;)"))
        guard !link.isEmpty, !link.hasPrefix("#") else { return Found() }
        let scheme = link.firstIndex(of: ":").map { link[..<$0].lowercased() } ?? ""
        if !scheme.isEmpty, !scheme.contains("/"), !scheme.contains("?"), scheme != "http", scheme != "https" {
            guard !["mailto", "tel", "javascript", "data", "blob", "about"].contains(scheme), let inner = embedded(link) else { return Found() }
            if scheme == "itms-services" { return Found(manifests: [inner]) }
            var result = classify(inner.absoluteString, base: base)
            // « altstore://source?url=… » : c'est une source, même sans .json à la fin.
            let action = link.dropFirst(scheme.count).prefix(while: { $0 != "?" }).lowercased()
            if result.isEmpty { if action.contains("install") { result.apps = [inner] } else { result.sources = [inner] } }
            result.pages = []
            return result
        }
        guard let url = URL(string: link, relativeTo: base)?.absoluteURL, let host = url.host?.lowercased(),
              url.scheme == "https" || url.scheme == "http" else { return Found() }
        let parts = url.path.split(separator: "/").map(String.init)
        let last = parts.last?.lowercased() ?? ""
        if parts.contains(where: { let name = $0.lowercased(); return name.hasSuffix(".ipa") || name.hasSuffix(".tipa") }) { return Found(apps: [url]) }
        if last.hasSuffix(".deb") || last.hasSuffix(".dylib") { return Found(tweaks: [url]) }
        if last.hasSuffix(".json") { return otherJSON.contains(last) ? Found() : Found(sources: [url]) }
        // Lien de redirection : « …?url=https%3A%2F%2F….ipa ».
        if url.query?.lowercased().contains("http") == true, let inner = embedded(link), inner != url {
            var result = classify(inner.absoluteString, base: base)
            result.pages = []
            if !result.isEmpty { return result }
        }
        if host == "github.com" || host == "www.github.com" {
            guard parts.count >= 2, !githubPages.contains(parts[0].lowercased()) else { return Found() }
            let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
            return Found(repositories: ["\(parts[0])/\(name)"])
        }
        let isPage = !last.contains(".") || [".html", ".htm", ".php", ".js"].contains { last.hasSuffix($0) }
        var clean = URLComponents(url: url, resolvingAgainstBaseURL: true)
        clean?.fragment = nil
        guard isPage, host == base.host?.lowercased(), let page = clean?.url, page != base else { return Found() }
        return Found(pages: [page])
    }

    /// Adresse http(s) placée à l'intérieur d'un autre lien, encodée ou non.
    static func embedded(_ link: String) -> URL? {
        // Paramètre « url=… » : lu tout seul, pour ne pas y coller les paramètres suivants.
        if let items = URLComponents(string: link)?.queryItems {
            for item in items { if let value = item.value, value.lowercased().hasPrefix("http"), let url = URL(string: value), url.host != nil { return url } }
        }
        var text = String(link.dropFirst())
        for _ in 0..<2 {
            if let start = text.range(of: "https?://", options: [.regularExpression, .caseInsensitive]),
               let url = URL(string: String(text[start.lowerBound...])), url.host != nil { return url }
            guard let decoded = text.removingPercentEncoding, decoded != text else { return nil }
            text = decoded
        }
        return nil
    }

    /// Adresse de la .ipa dans un manifeste « itms-services ».
    static func package(inManifest data: Data) -> URL? {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let assets = (root["items"] as? [[String: Any]])?.first?["assets"] as? [[String: Any]] else { return nil }
        return assets.first { $0["kind"] as? String == "software-package" }.flatMap { $0["url"] as? String }.flatMap(URL.init(string:))
    }

    /// Lien tapé à la main : « exemple.com/apps » devient « https://exemple.com/apps ».
    /// (« moi/depot » reste un dépôt GitHub : un compte GitHub n'a jamais de point.)
    static func completed(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // « @nomducanal » : un canal Telegram.
        if t.hasPrefix("@"), TelegramLink.isName(String(t.dropFirst())) { return "https://t.me/" + t.dropFirst() }
        guard !t.contains("://"), !t.contains(" "), let first = t.split(separator: "/").first, first.contains("."), !first.hasPrefix(".") else { return t }
        return "https://" + t
    }
}

/// Tweaks lus dans une IPA : les siens d'un côté, le moteur qui les charge de l'autre.
struct InjectedTweaks: Equatable {
    var tweaks: [String] = []
    var engines: [String] = []

    init(files: [String]) {
        let known = ["cydiasubstrate", "libsubstrate", "ellekit", "libellekit", "substitute", "libsubstitute", "orion", "libhooker", "libblackjack"]
        // Un .deb rangé dans l'app est un simple fichier (Feather fournit ElleKit ainsi), pas un tweak chargé.
        for file in files where !file.lowercased().hasSuffix(".deb") {
            let name = file.lowercased().hasSuffix(".dylib") ? String(file.dropLast(6)) : file
            if known.contains(where: { name.lowercased().hasPrefix($0) }) {
                if !engines.contains(name) { engines.append(name) }
            } else if !tweaks.contains(name) {
                tweaks.append(name)
            }
        }
    }

    var isEmpty: Bool { tweaks.isEmpty && engines.isEmpty }
    /// « RyukGram, FLEX », ou le moteur si on ne trouve que lui.
    var summary: String { (tweaks.isEmpty ? engines : tweaks).joined(separator: ", ") }
}

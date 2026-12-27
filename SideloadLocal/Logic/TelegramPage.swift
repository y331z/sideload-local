import Foundation

/// Message d'un canal Telegram, lu sur le site t.me ou avec le compte de l'utilisateur.
struct TelegramPost: Codable, Equatable {
    var id: Int
    /// Secondes depuis 1970.
    var date: Double
    var text: String
    var links: [String]
    /// Nom et taille du fichier joint ; vide s'il n'y en a pas.
    var file: String
    var size: Int64

    var isApp: Bool { file.lowercased().hasSuffix(".ipa") || file.lowercased().hasSuffix(".tipa") }
}

/// Adresse d'un canal : « t.me/nom », « t.me/s/nom », « t.me/nom/123 », « t.me/c/123456/7 ».
struct TelegramLink: Equatable {
    /// Nom public, ou « c/123456 » pour un canal privé.
    let channel: String
    let message: Int?

    var isPrivate: Bool { channel.hasPrefix("c/") }
    var url: URL { URL(string: "https://t.me/\(channel)")! }
    var preview: URL { URL(string: "https://t.me/s/\(channel)")! }
    func post(_ id: Int) -> URL { URL(string: "https://t.me/\(channel)/\(id)")! }

    private static let hosts: Set<String> = ["t.me", "www.t.me", "telegram.me", "www.telegram.me", "telegram.dog"]
    /// Premières parties d'adresses qui ne sont pas des canaux.
    private static let reserved: Set<String> = ["joinchat", "addstickers", "addemoji", "addlist", "addtheme", "share", "proxy", "socks", "login", "iv",
                                                "confirmphone", "setlanguage", "invoice", "giftcode", "contact", "boost", "bg"]

    static func isTelegram(_ url: URL) -> Bool { hosts.contains(url.host?.lowercased() ?? "") }

    init(channel: String, message: Int? = nil) {
        self.channel = channel
        self.message = message
    }

    init?(_ url: URL) {
        guard Self.isTelegram(url) else { return nil }
        var parts = url.path.split(separator: "/").map(String.init)
        if parts.first == "s" { parts.removeFirst() }
        guard let first = parts.first else { return nil }
        if first == "c" {
            guard parts.count > 1, Int64(parts[1]) != nil else { return nil }
            self.init(channel: "c/\(parts[1])", message: parts.count > 2 ? Int(parts[parts.count - 1]) : nil)
            return
        }
        // Un lien d'invitation (« +AbC… ») ne donne pas le nom du canal.
        guard !Self.reserved.contains(first.lowercased()), Self.isName(first) else { return nil }
        self.init(channel: first, message: parts.count > 1 ? Int(parts[parts.count - 1]) : nil)
    }

    static func isName(_ text: String) -> Bool {
        text.count >= 4 && text.first?.isLetter == true && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}

/// Aperçu public d'un canal (https://t.me/s/nom) : une vingtaine de messages par page.
enum TelegramPage {
    static func title(_ html: String) -> String? { capture(#"<meta property="og:title" content="([^"]*)""#, html).map(plain) }

    static func posts(_ html: String) -> [TelegramPost] {
        html.components(separatedBy: "data-post=\"").dropFirst().compactMap { part in
            guard let end = part.firstIndex(of: "\""), let id = part[..<end].split(separator: "/").last.flatMap({ Int($0) }) else { return nil }
            let body = String(part[end...])
            var links: [String] = []
            // Liens du message et de ses boutons ; le reste (auteur, photos…) mène à Telegram.
            for link in all(#"href="(https?://[^"]+)""#, body).map(plain) where !links.contains(link) && !(URL(string: link).map(TelegramLink.isTelegram) ?? false) {
                links.append(link)
            }
            let text = capture(#"(?s)js-message_text"[^>]*>(.*?)</div>"#, body).map(plain) ?? ""
            let file = capture(#"(?s)tgme_widget_message_document_title[^>]*>(.*?)</div>"#, body).map(plain) ?? ""
            let size = capture(#"(?s)tgme_widget_message_document_extra[^>]*>(.*?)</div>"#, body).map(plain) ?? ""
            let date = capture(#"<time[^>]*datetime="([^"]+)""#, body).flatMap { ISO8601DateFormatter().date(from: $0) }
            return TelegramPost(id: id, date: date?.timeIntervalSince1970 ?? 0, text: text, links: links, file: file, size: bytes(size))
        }
    }

    /// « 61.8 MB » en octets.
    static func bytes(_ text: String) -> Int64 {
        let parts = text.split(separator: " ")
        guard parts.count == 2, let value = Double(parts[0]) else { return 0 }
        let units: [String: Double] = ["B": 1, "KB": 1024, "MB": 1_048_576, "GB": 1_073_741_824]
        return Int64(value * (units[parts[1].uppercased()] ?? 0))
    }

    /// Texte sans balises HTML.
    static func plain(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (from, to) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#039;", "'"), ("&#33;", "!"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func all(_ pattern: String, _ text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
    }

    private static func capture(_ pattern: String, _ text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return Range(match.range(at: 1), in: text).map { String(text[$0]) }
    }
}

/// « Halide_3.5.2_Ombre_1.0.ipa » : app « Halide », version 3.5.2, tweak « Ombre 1.0 ».
enum FileTitle {
    static func read(_ file: String, text: String = "") -> (name: String, version: String) {
        var base = (file as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ")
        var extra: [String] = []
        // Ce qui est entre parenthèses parle du tweak.
        while let open = base.firstIndex(where: { "([".contains($0) }) {
            let close = base[open...].firstIndex { ")]".contains($0) } ?? base.endIndex
            extra.append(String(base[base.index(after: open)..<close]).trimmingCharacters(in: .whitespaces))
            base.replaceSubrange(open..<(close == base.endIndex ? close : base.index(after: close)), with: " ")
        }
        let words = base.replacingOccurrences(of: "-", with: " ").split(separator: " ").map(String.init).filter { !$0.hasPrefix("@") }
        let place = words.indices.first { number(words[$0]) != nil }
        var name = place.map { Array(words[..<$0]) } ?? words
        var rest = place.map { Array(words[($0 + 1)...]) } ?? []
        if name.isEmpty { (name, rest) = (rest, []) }
        let tweak = (rest + extra).filter { !$0.isEmpty }.joined(separator: " ")
        let title = name.isEmpty ? (file as NSString).deletingPathExtension : name.joined(separator: " ")
        return (tweak.isEmpty ? title : "\(title) (\(tweak))", place.flatMap { number(words[$0]) } ?? version(in: text))
    }

    /// « v3.5.2 » : « 3.5.2 ». Il faut un point : « 2 » seul peut être le nom d'un jeu.
    private static func number(_ word: String) -> String? {
        let text = word.lowercased().hasPrefix("v") ? String(word.dropFirst()) : word
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) } ? text : nil
    }

    /// « Version : 3.5.2 » dans le message.
    private static func version(in text: String) -> String {
        guard let range = text.range(of: #"(?i)\bv(?:ersion)?\s*[:.]?\s*\d+(?:\.\d+)+"#, options: .regularExpression),
              let digits = text[range].firstIndex(where: \.isNumber) else { return "" }
        return String(text[digits..<range.upperBound])
    }
}

/// Fiche d'une app écrite dans un message : « Version: 3.5.2 », « Bundle ID: com.exemple.app », « Tweaks: Ombre, Lune ».
struct PostInfo: Equatable {
    var title: String?
    var version = ""
    var bundleID: String?
    var tweaks: [String] = []

    var isEmpty: Bool { version.isEmpty && bundleID == nil }

    init(_ text: String) {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (i, line) in lines.enumerated() {
            if version.isEmpty, let found = Self.capture(#"(?i)^\W*version\s*[:：]\s*v?(\d[0-9A-Za-z.\-]*)"#, line) {
                version = found
                // Le nom de l'app est juste au-dessus.
                if i > 0, !lines[i - 1].contains(":") || lines[i - 1].count < 60 { title = Self.clean(lines[i - 1]) }
            }
            if bundleID == nil, let found = Self.capture(#"(?i)\bbundle\s*(?:id|identifier)?\s*[:：]\s*([0-9A-Za-z][0-9A-Za-z.\-_]+)"#, line), found.contains(".") {
                bundleID = found.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            }
            if tweaks.isEmpty, let found = Self.capture(#"(?i)\btweaks?\s*[:：]\s*(.+)$"#, line) {
                tweaks = found.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0.count < 40 }
            }
        }
    }

    /// Le message parle-t-il de ce fichier ?
    static func speaks(_ text: String, of name: String) -> Bool {
        let wanted = letters(VariantName.withoutBrackets(name))
        return wanted.count > 2 && letters(text).contains(wanted)
    }

    private static func letters(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Sans les émojis autour : « 🔥✅Halide (Ombre 1.0)✅🔥 » donne « Halide (Ombre 1.0) ».
    private static func clean(_ line: String) -> String? {
        let inside = line.drop { !($0.isLetter || $0.isNumber) }
        guard let end = inside.lastIndex(where: { $0.isLetter || $0.isNumber || ")]+!".contains($0) }) else { return nil }
        let text = String(inside[...end])
        return text.count > 1 ? text : nil
    }

    private static func capture(_ pattern: String, _ text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return Range(match.range(at: 1), in: text).map { String(text[$0]) }
    }
}

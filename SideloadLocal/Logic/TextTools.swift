import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Transformations de l'outil Texte. `nil` : le texte ne s'y prête pas.
enum TextTransform: String, CaseIterable, Identifiable {
    case uppercase, lowercase, capitalized, noAccents, trimLines, sortLines, uniqueLines
    case base64Encode, base64Decode, urlEncode, urlDecode, prettyJSON, sha256

    var id: String { rawValue }
    static let writing: [TextTransform] = [.uppercase, .lowercase, .capitalized, .noAccents]
    static let lines: [TextTransform] = [.trimLines, .sortLines, .uniqueLines]
    static let encoding: [TextTransform] = [.base64Encode, .base64Decode, .urlEncode, .urlDecode, .prettyJSON, .sha256]

    func apply(_ text: String) -> String? {
        switch self {
        case .uppercase: return text.uppercased()
        case .lowercase: return text.lowercased()
        case .capitalized: return text.capitalized
        case .noAccents: return text.folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr_FR"))
        case .trimLines:
            return lines(text).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
        case .sortLines: return lines(text).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: "\n")
        case .uniqueLines:
            var seen = Set<String>()
            return lines(text).filter { seen.insert($0).inserted }.joined(separator: "\n")
        case .base64Encode: return Data(text.utf8).base64EncodedString()
        case .base64Decode:
            // Accepte aussi la variante des liens (- et _) et le remplissage manquant.
            var clean = text.filter { !$0.isWhitespace }.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            clean += String(repeating: "=", count: (4 - clean.count % 4) % 4)
            return Data(base64Encoded: clean).flatMap { String(data: $0, encoding: .utf8) }
        case .urlEncode:
            return text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))
        case .urlDecode: return text.removingPercentEncoding
        case .prettyJSON:
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
            return String(data: data, encoding: .utf8)
        case .sha256: return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private func lines(_ text: String) -> [String] { text.components(separatedBy: .newlines) }
}

/// Compte des caractères, mots et lignes.
struct TextCount: Equatable {
    let characters: Int
    let words: Int
    let lines: Int

    init(_ text: String) {
        characters = text.count
        words = text.split { $0.isWhitespace || $0.isNewline }.count
        lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
    }
}

/// Mot de passe au hasard (générateur sûr du système), sans caractères qui se confondent.
enum PasswordMaker {
    static let letters = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ")
    static let digits = Array("23456789")
    static let symbols = Array("!?@#%&*+-=_")

    static func make(length: Int, digits useDigits: Bool, symbols useSymbols: Bool) -> String {
        let groups = [letters] + (useDigits ? [digits] : []) + (useSymbols ? [symbols] : [])
        let all = groups.flatMap { $0 }
        // Au moins un caractère de chaque sorte demandée.
        var result = groups.compactMap { $0.randomElement() }
        while result.count < length { result.append(all.randomElement() ?? "a") }
        return String(result.prefix(max(length, 1)).shuffled())
    }
}

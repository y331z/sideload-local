import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Compte à code temporaire (TOTP, RFC 6238), celui des QR codes « otpauth:// ».
struct OTPAccount: Codable, Identifiable, Hashable {
    enum Algorithm: String, Codable, CaseIterable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }

    enum Problem: Error, Equatable {
        case notOTP, counterBased, badSecret, unsupported
    }

    var id = UUID()
    var issuer: String
    var name: String
    var secret: Data
    var algorithm = Algorithm.sha1
    var digits = 6
    var period = 30

    init(issuer: String, name: String, secret: Data) {
        self.issuer = issuer
        self.name = name
        self.secret = secret
    }

    /// Saisie à la main : la clé secrète telle que le site l'affiche (espaces et minuscules acceptés).
    init(issuer: String, name: String, key: String) throws {
        guard let secret = Base32.decode(key), !secret.isEmpty else { throw Problem.badSecret }
        self.init(issuer: issuer.trimmingCharacters(in: .whitespacesAndNewlines), name: name.trimmingCharacters(in: .whitespacesAndNewlines), secret: secret)
    }

    /// Lien d'un QR code : otpauth://totp/Site:moi@exemple.com?secret=…&issuer=Site
    init(link: String) throws {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme?.lowercased() == "otpauth" else { throw Problem.notOTP }
        switch parts.host?.lowercased() {
        case "totp": break
        case "hotp": throw Problem.counterBased
        default: throw Problem.notOTP
        }
        let values = Dictionary((parts.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }) { first, _ in first }
        guard let secret = Base32.decode(values["secret"] ?? ""), !secret.isEmpty else { throw Problem.badSecret }
        let label = String(parts.path.drop { $0 == "/" })
        let pieces = label.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        self.init(issuer: values["issuer"].flatMap { $0.isEmpty ? nil : $0 } ?? (pieces.count == 2 ? pieces[0] : ""), name: pieces.last ?? "", secret: secret)
        if let text = values["algorithm"], !text.isEmpty {
            guard let known = Algorithm(rawValue: text.uppercased().replacingOccurrences(of: "-", with: "")) else { throw Problem.unsupported }
            algorithm = known
        }
        if let text = values["digits"], !text.isEmpty {
            guard let number = Int(text), (6...8).contains(number) else { throw Problem.unsupported }
            digits = number
        }
        if let text = values["period"], !text.isEmpty {
            guard let number = Int(text), (5...300).contains(number) else { throw Problem.unsupported }
            period = number
        }
    }

    /// Lien à remettre dans un QR code, pour passer le compte sur un autre appareil.
    var link: String {
        var parts = URLComponents()
        parts.scheme = "otpauth"
        parts.host = "totp"
        parts.path = "/" + (issuer.isEmpty ? name : "\(issuer):\(name)")
        parts.queryItems = [URLQueryItem(name: "secret", value: Base32.encode(secret))]
            + (issuer.isEmpty ? [] : [URLQueryItem(name: "issuer", value: issuer)])
            + [URLQueryItem(name: "algorithm", value: algorithm.rawValue), URLQueryItem(name: "digits", value: "\(digits)"), URLQueryItem(name: "period", value: "\(period)")]
        // « + » est un espace pour certains lecteurs.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.string ?? ""
    }

    func code(at date: Date) -> String {
        var counter = UInt64(max(0, date.timeIntervalSince1970) / Double(period)).bigEndian
        let message = Data(bytes: &counter, count: 8)
        let key = SymmetricKey(data: secret)
        let hash: [UInt8]
        switch algorithm {
        case .sha1: hash = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: hash = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: hash = Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
        let start = Int(hash[hash.count - 1] & 0x0F)
        let number = hash[start..<start + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7FFF_FFFF
        let text = String(Int(number) % [6: 1_000_000, 7: 10_000_000, 8: 100_000_000][digits, default: 1_000_000])
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    /// Secondes avant le prochain code.
    func remaining(at date: Date) -> Double {
        Double(period) - max(0, date.timeIntervalSince1970).truncatingRemainder(dividingBy: Double(period))
    }
}

/// Base32 (RFC 4648), l'écriture des clés secrètes.
enum Base32 {
    private static let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func decode(_ text: String) -> Data? {
        var bits = 0, value: UInt32 = 0
        var result = Data()
        for letter in text.uppercased() where !letter.isWhitespace && letter != "-" && letter != "=" {
            guard let index = letters.firstIndex(of: letter) else { return nil }
            value = value << 5 | UInt32(index)
            bits += 5
            if bits >= 8 {
                bits -= 8
                result.append(UInt8(value >> UInt32(bits) & 0xFF))
                value &= (1 << UInt32(bits)) - 1
            }
        }
        return result
    }

    static func encode(_ data: Data) -> String {
        var bits = 0, value: UInt32 = 0
        var result = ""
        for byte in data {
            value = value << 8 | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(letters[Int(value >> UInt32(bits) & 0x1F)])
                value &= (1 << UInt32(bits)) - 1
            }
        }
        if bits > 0 { result.append(letters[Int(value << UInt32(5 - bits) & 0x1F)]) }
        return result
    }
}

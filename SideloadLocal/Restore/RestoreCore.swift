import Foundation
import Security

// Moteur de PancakeRestore (alishat0, licence MIT ; voir Vendor/pancakerestore) : connexion à
// l'App Store, liste des versions et téléchargement chez Apple. Ce fichier est l'accès à ce moteur.

/// Erreur rendue par le moteur.
struct RestoreError: LocalizedError, Decodable {
    var kind: String
    var message: String

    var errorDescription: String? {
        switch kind {
        case "notSignedIn", "passwordTokenExpired": return String(localized: "Apple a fermé la session. Reconnecte-toi.")
        case "invalidCredentials": return String(localized: "Apple refuse cet identifiant ou ce mot de passe.")
        case "licenseRequired": return String(localized: "Ce compte n'a jamais téléchargé cette app. Prends-la une fois sur l'App Store avec le même compte, puis réessaie.")
        case "subscriptionRequired": return String(localized: "Cette app demande un abonnement sur ce compte.")
        case "appNotFound": return String(localized: "App introuvable sur l'App Store de ce compte.")
        case "cancelled": return String(localized: "Annulé.")
        case "temporarilyUnavailable": return String(localized: "L'App Store ne répond pas pour le moment. Réessaie plus tard.")
        default:
            return message.contains("HTTP 503")
                ? String(localized: "Apple limite les connexions depuis ce réseau. Attends quelques minutes, ou change entre Wi‑Fi et données mobiles.")
                : message
        }
    }
}

struct RestoreProgress: Decodable, Equatable {
    var phase: String
    var done: Int64
    var total: Int64

    var fraction: Double? { total > 1 ? min(1, Double(done) / Double(total)) : nil }

    var label: String {
        switch phase {
        case "downloadingComponents": return String(localized: "Téléchargement des composants d'Apple (une seule fois)…")
        case "signingIn": return String(localized: "Connexion à Apple…")
        case "listingVersions": return String(localized: "Recherche des versions…")
        case "acquiringLicense": return String(localized: "Ajout de l'app gratuite à ton compte…")
        case "downloading": return String(localized: "Téléchargement…")
        case "finishing": return String(localized: "Préparation de l'app…")
        default: return String(localized: "Préparation…")
        }
    }
}

struct RestoreNothing: Codable {}

/// Une demande en cours : permet de lire son avancée et de l'annuler.
final class RestoreOperation: @unchecked Sendable {
    let id = PRNewOperation()

    func cancel() { PRCancel(id) }

    var progress: RestoreProgress? { try? JSONDecoder().decode(RestoreProgress.self, from: RestoreCore.data(PRProgress(id))) }
}

final class RestoreCore: @unchecked Sendable {
    static let shared = RestoreCore()

    private struct Reply<Value: Decodable>: Decodable {
        var ok: Bool
        var result: Value?
        var error: RestoreError?
    }

    private let queue = DispatchQueue(label: "solo.restore", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var started = false

    /// Composants d'Apple (environ 240 Mo), session et cookies.
    static var directory: URL { appSupport.appendingPathComponent("AppStore", isDirectory: true) }

    /// Appelé hors du fil principal : la première ouverture lit des fichiers.
    private func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        var directory = Self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        let config = ["stateDirectory": directory.path, "keychainKey": try Self.key(), "homeDirectory": NSHomeDirectory(),
                      "temporaryDirectory": NSTemporaryDirectory()]
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        _ = try Self.decode(Self.data(json.withCString { PRInit($0) }), as: RestoreNothing.self)
        started = true
    }

    func call<Value: Decodable>(_ method: String, _ arguments: some Encodable = RestoreNothing(), as type: Value.Type,
                                operation: RestoreOperation = RestoreOperation()) async throws -> Value {
        let body = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        let reply: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try self.start()
                        let answer = method.withCString { name in body.withCString { PRCall(operation.id, name, $0) } }
                        continuation.resume(returning: Self.data(answer))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { operation.cancel() }
        return try Self.decode(reply, as: type)
    }

    fileprivate static func data(_ pointer: UnsafeMutablePointer<CChar>?) -> Data {
        guard let pointer else { return Data() }
        defer { PRFree(pointer) }
        return Data(bytes: pointer, count: strlen(pointer))
    }

    private static func decode<Value: Decodable>(_ data: Data, as type: Value.Type) throws -> Value {
        let reply = try JSONDecoder().decode(Reply<Value>.self, from: data)
        guard reply.ok else { throw reply.error ?? RestoreError(kind: "internal", message: "?") }
        if let result = reply.result { return result }
        if let nothing = RestoreNothing() as? Value { return nothing }
        throw RestoreError(kind: "internal", message: "Réponse vide.")
    }

    /// Clé qui chiffre la session et le mot de passe sur l'iPhone. Gardée dans le trousseau.
    private static func key() throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.solo.appstore",
                                    kSecAttrAccount as String: "cle"]
        var found: CFTypeRef?
        if SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &found) == errSecSuccess,
           let data = found as? Data { return String(decoding: data, as: UTF8.self) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw RestoreError(kind: "internal", message: "Clé impossible à créer.")
        }
        let value = bytes.map { String(format: "%02x", $0) }.joined()
        let status = SecItemAdd(query.merging([kSecValueData as String: Data(value.utf8),
                                               kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw RestoreError(kind: "internal", message: String(localized: "Le trousseau de l'iPhone a refusé l'enregistrement.")) }
        return value
    }
}

import Foundation
import Security

var appSupport: URL {
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// GPSLocal-iPhone.plist (créé par gpslocal-pair) : le même fichier que GPS Local.
enum PairingStore {
    static var url: URL { appSupport.appendingPathComponent("device.plist") }

    static func load() -> Data? { try? Data(contentsOf: url) }

    static func defaultPort(_ data: Data) -> UInt16 {
        let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        return (dict?["RemotePairingPort"] as? NSNumber)?.uint16Value ?? 49152
    }

    static func save(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        guard dict?["Format"] as? String == "GPSLocal/1", dict?["RemotePairing"] is Data else {
            throw EngineError(message: "Ce n'est pas un fichier GPSLocal-iPhone.plist (créé par gpslocal-pair).")
        }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}

/// Une app ajoutée à Sideload Local (l'IPA est gardée pour la re-signer tous les 7 jours).
struct SideloadedApp: Codable, Identifiable, Hashable {
    var id = UUID()
    var fileName: String
    var name: String
    var bundleID: String?
    var installedAt: Date?
    /// Icône extraite de l'IPA (PNG), dans le dossier de la bibliothèque.
    var iconFile: String?
    /// CFBundleIdentifier d'origine de l'IPA.
    var sourceBundleID: String?

    var ipaURL: URL { LibraryStore.directory.appendingPathComponent(fileName) }
    var iconURL: URL? { iconFile.map { LibraryStore.directory.appendingPathComponent($0) } }
    /// Les profils d'un compte Apple gratuit expirent au bout de 7 jours.
    var expiresAt: Date? { installedAt.map { $0.addingTimeInterval(7 * 24 * 3600) } }
}

enum LibraryStore {
    static var directory: URL {
        let url = appSupport.appendingPathComponent("IPA", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var indexURL: URL { appSupport.appendingPathComponent("apps.json") }

    static func load() -> [SideloadedApp] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([SideloadedApp].self, from: data)) ?? []
    }

    static func save(_ apps: [SideloadedApp]) {
        if let data = try? JSONEncoder().encode(apps) { try? data.write(to: indexURL, options: .atomic) }
    }

    /// Copie une IPA importée dans le dossier de l'app.
    static func importIPA(_ source: URL) throws -> SideloadedApp {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var app = SideloadedApp(fileName: UUID().uuidString + ".ipa",
                                name: source.deletingPathExtension().lastPathComponent)
        try FileManager.default.copyItem(at: source, to: app.ipaURL)
        // Vrai nom de l'app et son icône, lus dans l'IPA.
        readInfo(&app)
        // Ouverte depuis une autre app : iOS en a mis une copie dans Documents/Inbox.
        if source.pathComponents.contains("Inbox") { try? FileManager.default.removeItem(at: source) }
        return app
    }

    /// Remplit le nom (si l'IPA en déclare un) et l'icône. Faux si l'IPA est illisible.
    @discardableResult
    static func readInfo(_ app: inout SideloadedApp) -> Bool {
        let icon = app.fileName.replacingOccurrences(of: ".ipa", with: ".png")
        let iconURL = directory.appendingPathComponent(icon)
        guard let info = readIPAInfo(app.ipaURL, iconURL: iconURL) else { return false }
        if !info.name.isEmpty, app.installedAt == nil { app.name = info.name }
        if !info.bundleID.isEmpty { app.sourceBundleID = info.bundleID }
        app.iconFile = FileManager.default.fileExists(atPath: iconURL.path) ? icon : nil
        return true
    }
}

/// Identifiant Apple et mot de passe, dans le trousseau de l'iPhone (jamais ailleurs).
enum Credentials {
    private static let service = "local.sideloadlocal.appleid"

    static var email: String? {
        get { UserDefaults.standard.string(forKey: "appleID") }
        set { UserDefaults.standard.set(newValue, forKey: "appleID") }
    }

    static func password(for email: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: email, kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(email: String, password: String) {
        delete()
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: email, kSecValueData as String: Data(password.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(item as CFDictionary, nil)
        self.email = email
    }

    static func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        email = nil
    }
}

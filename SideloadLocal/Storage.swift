import Foundation
import Security

var appSupport: URL {
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// GPSLocal-iPhone.plist (créé sur l'iPhone ou par gpslocal-pair), commun à tous les modules.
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
        try save(try Data(contentsOf: source))
    }

    /// Copie à partager, sous le nom que Solo attend.
    static func copyToShare() -> URL? {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("GPSLocal-iPhone.plist")
        guard let data = try? Data(contentsOf: url),
              (try? data.write(to: copy, options: [.atomic, .completeFileProtection])) != nil else { return nil }
        return copy
    }

    static func save(_ data: Data) throws {
        let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        guard dict?["Format"] as? String == "GPSLocal/1", dict?["RemotePairing"] is Data else {
            throw EngineError(message: "Ce n'est pas un fichier GPSLocal-iPhone.plist (créé par gpslocal-pair).")
        }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}

/// Une app ajoutée à Solo (l'IPA est gardée pour la re-signer tous les 7 jours).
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
    /// Certificat utilisé : nil ou « apple » = identifiant Apple, sinon l'identifiant d'un certificat importé.
    var signer: String?
    /// Expiration réelle du profil (certificat importé, ou lue sur l'iPhone).
    var profileExpiresAt: Date?
    /// Trouvée déjà installée et signée sur l'iPhone (par Sideloadly, AltStore…).
    var onDevice: Bool?
    /// Certificat qui l'a signée, lu sur l'iPhone (ex. « Apple Development: … »).
    var deviceSigner: String?
    /// Où chercher ses nouvelles versions (GitHub ou source AltStore).
    var source: UpdateSource?
    /// Source trouvée automatiquement, pas encore acceptée.
    var suggestedSource: UpdateSource?
    /// Version de l'IPA gardée (CFBundleShortVersionString) et son build.
    var version: String?
    var buildVersion: String?
    /// Version telle que la source la nomme (ex. « 7.5.1-9.2.2 »), si installée depuis la source.
    var sourceVersion: String?
    /// Nom complet dans la source, avec le tweak (« Halide (Ombre 1.0.5 b5) »).
    var variant: String?
    /// Fichiers du tweak injecté (empreinte du mod), pour ne pas passer à un autre mod.
    var fingerprint: [String]?
    /// IPA précédente, gardée pour revenir en arrière.
    var previousFileName: String?
    var previousVersion: String?
    /// Version que l'utilisateur a choisi d'ignorer.
    var ignoredVersion: String?
    /// Nouvelle version trouvée dans la source.
    var available: AvailableVersion?
    /// Identifiant Apple qui l'a signée (plusieurs comptes).
    var appleAccount: String?
    /// Changements faits avant la signature (nom, icône, identifiant, iOS minimum, tweaks).
    var custom: AppCustomization?

    var ipaURL: URL { LibraryStore.directory.appendingPathComponent(fileName) }
    /// Icône affichée : celle choisie par l'utilisateur, sinon celle de l'IPA.
    var iconURL: URL? { custom?.iconURL ?? ipaIconURL }
    var ipaIconURL: URL? { iconFile.map { LibraryStore.directory.appendingPathComponent($0) } }
    /// Identifiant voulu (sans l'équipe) : celui choisi, sinon celui de l'IPA.
    var wantedBundleID: String? { custom?.bundleID ?? sourceBundleID }
    /// Vrai si l'IPA est gardée dans l'app (sinon : app trouvée sur l'iPhone, IPA à ajouter).
    var hasIPA: Bool { !fileName.isEmpty && FileManager.default.fileExists(atPath: ipaURL.path) }
    var isInstalled: Bool { installedAt != nil || onDevice == true }
    var previousURL: URL? { previousFileName.map { LibraryStore.directory.appendingPathComponent($0) } }
    var hasPrevious: Bool { previousURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    /// Version affichée : celle de la source si connue, sinon celle de l'IPA.
    var displayVersion: String? { sourceVersion ?? version }
    /// « Ombre 1.0.5 b5 », si le nom de la source le dit.
    var tweakLabel: String? {
        guard let variant else { return nil }
        let name = VariantName.parse(variant, title: name)
        return name.tweak.isEmpty ? nil : [name.tweak, name.build].filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// Expiration du profil ; un compte Apple gratuit donne 7 jours.
    var expiresAt: Date? { profileExpiresAt ?? installedAt.map { $0.addingTimeInterval(7 * 24 * 3600) } }
}

/// Date ISO 8601 renvoyée par le cœur (« 2027-01-31T12:00:00Z »).
func parseISODate(_ text: String) -> Date? {
    guard !text.isEmpty else { return nil }
    return ISO8601DateFormatter().date(from: text)
}

// MARK: - Certificats importés

/// Certificat importé (.p12 + .mobileprovision) pour signer sans identifiant Apple.
struct ImportedCertificate: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var teamID: String
    var teamName: String
    var profileName: String
    /// Identifiant d'app du profil sans l'équipe : « * », « com.x.* » ou « com.x.app ».
    var appID: String
    var expires: Date?
    var allDevices: Bool
    var importedAt = Date()

    var p12URL: URL { CertificateStore.directory.appendingPathComponent("\(id.uuidString).p12") }
    var profileURL: URL { CertificateStore.directory.appendingPathComponent("\(id.uuidString).mobileprovision") }
    var isWildcard: Bool { appID.hasSuffix("*") }
    var isExpired: Bool { expires.map { $0 < Date() } ?? false }
    /// Vrai si une app d'identifiant `bundleID` peut le garder avec ce profil.
    func accepts(_ bundleID: String) -> Bool {
        isWildcard ? bundleID.hasPrefix(String(appID.dropLast())) : bundleID == appID
    }
    var title: String { teamName.isEmpty ? name : "\(teamName) (\(teamID))" }
}

enum CertificateStore {
    static var directory: URL {
        let url = appSupport.appendingPathComponent("Certificats", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var indexURL: URL { appSupport.appendingPathComponent("certificats.json") }
    private static let service = "local.sideloadlocal.p12"

    static func load() -> [ImportedCertificate] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([ImportedCertificate].self, from: data)) ?? []
    }

    static func save(_ certs: [ImportedCertificate]) {
        if let data = try? JSONEncoder().encode(certs) { try? data.write(to: indexURL, options: [.atomic, .completeFileProtection]) }
    }

    private static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    /// Vérifie le .p12, son mot de passe et le profil, puis les garde dans l'app
    /// (le mot de passe va dans le trousseau).
    static func importCertificate(p12 p12URL: URL, profile profileURL: URL, password: String, pairing: Data?) throws -> (ImportedCertificate, warning: String?) {
        let p12 = try read(p12URL)
        let profile = try read(profileURL)
        let line = try inspectCertificate(CustomIdentity(p12: p12, password: password, profile: profile), pairing: pairing)
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 8 else { throw EngineError(message: "Réponse inattendue du cœur.") }
        let cert = ImportedCertificate(name: f[0], teamID: f[1], teamName: f[2], profileName: f[3], appID: f[4],
                                       expires: parseISODate(f[5]), allDevices: f[6] == "1")
        var warning: String?
        if cert.isExpired { warning = "Ce profil a expiré : les apps signées avec ne s'ouvriront pas." }
        else if f[7] == "0" { warning = "Cet iPhone n'est pas dans le profil : ajoute son UDID sur le compte développeur, télécharge à nouveau le profil et réimporte-le." }
        try p12.write(to: cert.p12URL, options: [.atomic, .completeFileProtection])
        try profile.write(to: cert.profileURL, options: [.atomic, .completeFileProtection])
        savePassword(password, for: cert)
        return (cert, warning)
    }

    static func identity(_ cert: ImportedCertificate) -> CustomIdentity? {
        guard let p12 = try? Data(contentsOf: cert.p12URL), let profile = try? Data(contentsOf: cert.profileURL) else { return nil }
        return CustomIdentity(p12: p12, password: password(for: cert) ?? "", profile: profile)
    }

    static func remove(_ cert: ImportedCertificate) {
        try? FileManager.default.removeItem(at: cert.p12URL)
        try? FileManager.default.removeItem(at: cert.profileURL)
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: cert.id.uuidString] as CFDictionary)
    }

    private static func savePassword(_ password: String, for cert: ImportedCertificate) {
        let account = cert.id.uuidString
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
        SecItemAdd([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                    kSecAttrAccount as String: account, kSecValueData as String: Data(password.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary, nil)
    }

    private static func password(for cert: ImportedCertificate) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: cert.id.uuidString, kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Révocation d'un certificat importé

enum CertificateStatus: Equatable {
    case valid, revoked, expired, unknown
}

extension CertificateStore {
    /// Demande à Apple (OCSP, à travers iOS) si le certificat est encore valable.
    static func status(of cert: ImportedCertificate) async -> CertificateStatus {
        if cert.isExpired { return .expired }
        guard let identity = identity(cert) else { return .unknown }
        return await Task.detached(priority: .utility) { () -> CertificateStatus in
            var items: CFArray?
            let options = [kSecImportExportPassphrase as String: identity.password] as CFDictionary
            guard SecPKCS12Import(identity.p12 as CFData, options, &items) == errSecSuccess,
                  let first = (items as? [[String: Any]])?.first,
                  let identityRef = first[kSecImportItemIdentity as String] else { return .unknown }
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(identityRef as! SecIdentity, &certificate)
            guard let certificate else { return .unknown }
            let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? [certificate]
            let policies = [SecPolicyCreateBasicX509(),
                            SecPolicyCreateRevocation(kSecRevocationOCSPMethod | kSecRevocationRequirePositiveResponse)!]
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(chain as CFArray, policies as CFArray, &trust) == errSecSuccess, let trust else { return .unknown }
            SecTrustSetNetworkFetchAllowed(trust, true)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) { return .valid }
            switch (error as Error?).map({ ($0 as NSError).code }) {
            case Int(errSecCertificateRevoked): return .revoked
            case Int(errSecCertificateExpired): return .expired
            default: return .unknown
            }
        }.value
    }
}

// MARK: - IPA présentes sur l'iPhone

/// Fichier .ipa trouvé dans Fichiers (dossier de Solo ou dossier ajouté).
struct FoundIPA: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let bundleID: String
    let size: Int64
    let modified: Date?
    let iconURL: URL?
    /// Dossier où elle est rangée (pour l'affichage).
    let folder: String
}

enum FoundIPAStore {
    /// Dossier de Solo visible dans Fichiers › Sur mon iPhone › Solo.
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    /// IPA signées par « Signer » (non listées dans la recherche).
    static var signedDirectory: URL {
        let url = documents.appendingPathComponent("Signées", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var iconsDirectory: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ipa-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Dossiers ajoutés par l'utilisateur (Téléchargements…), gardés en signets.
    static var folderBookmarks: [Data] {
        get { UserDefaults.standard.array(forKey: "ipaFolders") as? [Data] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "ipaFolders") }
    }

    static func addFolder(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        if !folders().contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            folderBookmarks.append(bookmark)
        }
    }

    static func removeFolder(at index: Int) {
        var list = folderBookmarks
        guard list.indices.contains(index) else { return }
        list.remove(at: index)
        folderBookmarks = list
    }

    /// Dossiers ajoutés, dans l'ordre (nil si le signet n'est plus valable).
    static func folders() -> [URL] {
        folderBookmarks.compactMap { data in
            var stale = false
            return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
    }

    /// Ouvre l'accès au dossier ajouté qui contient `url` le temps de `body`.
    static func withAccess<T>(to url: URL, _ body: () throws -> T) rethrows -> T {
        let path = url.standardizedFileURL.path
        let folder = folders().first { path.hasPrefix($0.standardizedFileURL.path + "/") }
        let scoped = folder?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { folder?.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    /// Empreinte stable d'un chemin (nom du fichier d'icône en cache).
    private static func stableHash(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// Cherche les .ipa (3 niveaux de sous-dossiers au plus). Appelé hors du fil principal.
    static func scan() -> [FoundIPA] {
        var found: [FoundIPA] = []
        var seen = Set<String>()
        let skip = signedDirectory.standardizedFileURL.path
        func walk(_ dir: URL, depth: Int, label: String) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
            for item in items {
                let values = try? item.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if depth < 3, item.standardizedFileURL.path != skip { walk(item, depth: depth + 1, label: label) }
                    continue
                }
                guard item.pathExtension.lowercased() == "ipa", seen.insert(item.standardizedFileURL.path).inserted else { continue }
                let icon = iconsDirectory.appendingPathComponent("\(stableHash(item.path)).png")
                try? FileManager.default.removeItem(at: icon)
                let info = readIPAInfo(item, iconURL: icon)
                found.append(FoundIPA(url: item,
                                      name: info.flatMap { $0.name.isEmpty ? nil : $0.name } ?? item.deletingPathExtension().lastPathComponent,
                                      bundleID: info?.bundleID ?? "",
                                      size: Int64(values?.fileSize ?? 0),
                                      modified: values?.contentModificationDate,
                                      iconURL: FileManager.default.fileExists(atPath: icon.path) ? icon : nil,
                                      folder: label))
            }
        }
        walk(documents, depth: 0, label: "Solo")
        for folder in folders() {
            let scoped = folder.startAccessingSecurityScopedResource()
            walk(folder, depth: 0, label: folder.lastPathComponent)
            if scoped { folder.stopAccessingSecurityScopedResource() }
        }
        return found.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }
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

    /// Remplit le nom (si l'IPA en déclare un), l'icône, la version et l'empreinte. Faux si l'IPA est illisible.
    @discardableResult
    static func readInfo(_ app: inout SideloadedApp) -> Bool {
        let icon = app.fileName.replacingOccurrences(of: ".ipa", with: ".png")
        let iconURL = directory.appendingPathComponent(icon)
        guard let info = readIPADetails(app.ipaURL, iconURL: iconURL) else { return false }
        if !info.name.isEmpty, app.installedAt == nil, app.onDevice != true { app.name = info.name }
        if !info.bundleID.isEmpty { app.sourceBundleID = info.bundleID }
        app.version = info.version.isEmpty ? nil : info.version
        app.buildVersion = info.build.isEmpty ? nil : info.build
        app.fingerprint = info.fingerprint
        if FileManager.default.fileExists(atPath: iconURL.path) { app.iconFile = icon }
        return true
    }

    /// Copie un fichier IPA déjà dans l'app (téléchargé) sans passer par la sécurité de Fichiers.
    static func adopt(_ file: URL, name: String) throws -> SideloadedApp {
        var app = SideloadedApp(fileName: UUID().uuidString + ".ipa", name: name)
        try FileManager.default.moveItem(at: file, to: app.ipaURL)
        readInfo(&app)
        return app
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

    /// Tous les identifiants Apple enregistrés (le premier ajouté en premier).
    static var accounts: [String] {
        get {
            var list = UserDefaults.standard.stringArray(forKey: "appleIDs") ?? []
            if let email, !list.contains(email) { list.insert(email, at: 0) }
            return list
        }
        set { UserDefaults.standard.set(newValue, forKey: "appleIDs") }
    }

    /// Rend `email` actif (il doit avoir un mot de passe enregistré).
    static func activate(_ email: String) {
        self.email = email
    }

    /// Oublie un seul identifiant.
    static func remove(_ email: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: email] as CFDictionary)
        accounts = accounts.filter { $0 != email }
        if self.email == email { self.email = accounts.first }
    }

    static func save(email: String, password: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: email] as CFDictionary)
        if !accounts.contains(email) { accounts = accounts + [email] }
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

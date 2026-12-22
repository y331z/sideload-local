import Foundation

/// Erreur renvoyée par le cœur Rust.
struct EngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Ce que le cœur Rust demande à l'interface pendant une opération.
/// Les fonctions sont appelées sur un fil d'arrière-plan et peuvent bloquer.
final class EnginePrompts: @unchecked Sendable {
    var progress: (String, Double) -> Void = { _, _ in }
    /// Infos du code de validation -> réponse (code, « d », « r », « p<id> ») ou nil pour annuler.
    var twoFactor: (String) -> String? = { _ in nil }
    /// Liste « série\tnom\tmachine » -> séries à révoquer (séparées par des virgules) ou nil.
    var certificates: (String) -> String? = { _ in nil }
    /// Liste « identifiant\tnom\tdate » -> identifiant d'app à réutiliser ou nil.
    var appIDs: (String) -> String? = { _ in nil }
}

private func fill(_ answer: String?, _ out: UnsafeMutablePointer<CChar>?, _ length: Int) -> Int32 {
    guard let answer, let out, length > 0 else { return -1 }
    let bytes = Array(answer.utf8.prefix(length - 1))
    for (i, b) in bytes.enumerated() { out[i] = CChar(bitPattern: b) }
    out[bytes.count] = 0
    return 0
}

private let twoFactorThunk: SlTwoFactorFn = { ctx, info, out, length in
    let prompts = Unmanaged<EnginePrompts>.fromOpaque(ctx!).takeUnretainedValue()
    return fill(prompts.twoFactor(info.map { String(cString: $0) } ?? ""), out, length)
}

private let progressThunk: SlProgressFn = { ctx, step, fraction in
    let prompts = Unmanaged<EnginePrompts>.fromOpaque(ctx!).takeUnretainedValue()
    prompts.progress(step.map { String(cString: $0) } ?? "", fraction)
}

private let certsThunk: SlCertsFn = { ctx, list, out, length in
    let prompts = Unmanaged<EnginePrompts>.fromOpaque(ctx!).takeUnretainedValue()
    return fill(prompts.certificates(list.map { String(cString: $0) } ?? ""), out, length)
}

private let appIDsThunk: SlCertsFn = { ctx, list, out, length in
    let prompts = Unmanaged<EnginePrompts>.fromOpaque(ctx!).takeUnretainedValue()
    return fill(prompts.appIDs(list.map { String(cString: $0) } ?? ""), out, length)
}

private func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
    guard let pointer else { return nil }
    defer { sl_string_free(pointer) }
    return String(cString: pointer)
}

/// Nom, identifiant et icône d'une IPA (l'icône est écrite dans `iconURL` si elle existe).
func readIPAInfo(_ ipa: URL, iconURL: URL) -> (name: String, bundleID: String)? {
    var name: UnsafeMutablePointer<CChar>?
    var bundleID: UnsafeMutablePointer<CChar>?
    guard sl_ipa_info(ipa.path, iconURL.path, &name, &bundleID) else { return nil }
    return (take(name) ?? "", take(bundleID) ?? "")
}

/// Certificat importé (.p12 + mot de passe + .mobileprovision), passé tel quel au cœur.
struct CustomIdentity {
    let p12: Data
    let password: String
    let profile: Data
}

/// Donne au cœur l'adresse des octets (NULL si vide), le temps de l'appel.
private func withBytes<T>(_ data: Data?, _ body: (UnsafePointer<UInt8>?, Int) throws -> T) rethrows -> T {
    guard let data, !data.isEmpty else { return try body(nil, 0) }
    return try data.withUnsafeBytes { raw in try body(raw.bindMemory(to: UInt8.self).baseAddress, raw.count) }
}

/// Vérifie un certificat importé. Une ligne « nom\téquipe\tnom_équipe\tprofil\tidentifiant\texpiration\ttous\tiPhone ».
func inspectCertificate(_ identity: CustomIdentity, pairing: Data?) throws -> String {
    var out: UnsafeMutablePointer<CChar>?
    let error = withBytes(identity.p12) { p12, p12Len in
        withBytes(identity.profile) { profile, profileLen in
            withBytes(pairing) { pair, pairLen in
                sl_custom_info(p12, p12Len, identity.password, profile, profileLen, pair, pairLen, &out)
            }
        }
    }
    if let error = take(error) { throw EngineError(message: error) }
    return take(out) ?? ""
}

/// Détails d'une IPA : nom, identifiant, version, build, empreinte du mod.
struct IPADetails {
    let name: String
    let bundleID: String
    let version: String
    let build: String
    let fingerprint: [String]
}

/// Lit les détails d'une IPA (l'icône est écrite dans `iconURL` si elle existe).
func readIPADetails(_ ipa: URL, iconURL: URL?) -> IPADetails? {
    var out: UnsafeMutablePointer<CChar>?
    guard take(sl_ipa_details(ipa.path, iconURL?.path, &out)) == nil, let line = take(out) else { return nil }
    let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
    guard f.count >= 5 else { return nil }
    return IPADetails(name: f[0], bundleID: f[1], version: f[2], build: f[3],
                      fingerprint: f[4].split(separator: ",").map(String.init))
}

/// Archive `directory` dans `archive`, ou l'extrait (`extract`). À appeler hors du fil principal.
func archive(_ directory: URL, _ archive: URL, extract: Bool) throws {
    if let error = take(sl_archive(directory.path, archive.path, extract)) { throw EngineError(message: error) }
}

/// Enveloppe du cœur Rust (libsideload_core) : une file série, un moteur.
final class Engine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.sideloadlocal.engine")
    private let handle: OpaquePointer?

    init(dataDirectory: URL, anisetteURL: String?) {
        handle = sl_engine_new(dataDirectory.path, anisetteURL)
    }

    deinit { sl_engine_free(handle) }

    var isLoggedIn: Bool { queue.sync { sl_is_logged_in(handle) } }

    func login(email: String, password: String, prompts: EnginePrompts) async throws {
        try await run {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            if let error = take(sl_login(self.handle, email, password, twoFactorThunk, ctx)) {
                throw EngineError(message: error)
            }
            _ = prompts // garde l'objet vivant pendant l'appel
        }
    }

    /// Signe avec l'identifiant Apple et installe l'IPA (ou le dossier .app). Avec
    /// `exportTo`, l'IPA signée est enregistrée là au lieu d'être installée.
    /// Retourne (bundle id, nom).
    func install(ipa: URL, pairing: Data, ip: String, port: UInt16, prompts: EnginePrompts, exportTo: URL? = nil) async throws -> (String, String) {
        try await run {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            var bundleID: UnsafeMutablePointer<CChar>?
            var name: UnsafeMutablePointer<CChar>?
            let error = withBytes(pairing) { pair, pairLen in
                sl_install(self.handle, pair, pairLen, ip, port, ipa.path, exportTo?.path,
                           progressThunk, certsThunk, appIDsThunk, ctx, &bundleID, &name)
            }
            if let error = take(error) { throw EngineError(message: error) }
            _ = prompts
            return (take(bundleID) ?? "", take(name) ?? "")
        }
    }

    /// Signe avec un certificat importé (sans identifiant Apple) puis installe, ou
    /// enregistre l'IPA signée dans `exportTo`. `bundleID` : identifiant à garder si le
    /// profil le permet. Retourne (bundle id, nom, expiration du profil).
    func installCustom(ipa: URL, identity: CustomIdentity, bundleID wanted: String?, pairing: Data, ip: String, port: UInt16,
                       prompts: EnginePrompts, exportTo: URL? = nil) async throws -> (String, String, String) {
        try await run {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            var bundleID: UnsafeMutablePointer<CChar>?
            var name: UnsafeMutablePointer<CChar>?
            var expires: UnsafeMutablePointer<CChar>?
            let error = withBytes(pairing) { pair, pairLen in
                withBytes(identity.p12) { p12, p12Len in
                    withBytes(identity.profile) { profile, profileLen in
                        sl_install_custom(self.handle, pair, pairLen, ip, port, ipa.path, p12, p12Len, identity.password,
                                          profile, profileLen, wanted, exportTo?.path, progressThunk, ctx, &bundleID, &name, &expires)
                    }
                }
            }
            if let error = take(error) { throw EngineError(message: error) }
            _ = prompts
            return (take(bundleID) ?? "", take(name) ?? "", take(expires) ?? "")
        }
    }

    /// Apps déjà signées sur l'iPhone : une ligne « identifiant\tnom\tversion\tsignataire\texpiration\téquipe ».
    func deviceApps(pairing: Data, ip: String, port: UInt16, iconsDirectory: URL) async throws -> String {
        try await text { out in
            withBytes(pairing) { pair, pairLen in
                sl_device_apps(self.handle, pair, pairLen, ip, port, iconsDirectory.path, out)
            }
        }
    }

    /// Texte tabulé renvoyé par le cœur (voir src/ffi.rs).
    private func text(_ call: @escaping (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> UnsafeMutablePointer<CChar>?) async throws -> String {
        try await run {
            var out: UnsafeMutablePointer<CChar>?
            if let error = take(call(&out)) { throw EngineError(message: error) }
            return take(out) ?? ""
        }
    }

    private func simple(_ call: @escaping () -> UnsafeMutablePointer<CChar>?) async throws {
        try await run { if let error = take(call()) { throw EngineError(message: error) } }
    }

    /// Copie de l'IPA sous l'identifiant `bundleID` (dossier .app à installer).
    func prepareApp(_ ipa: URL, bundleID: String) async throws -> URL {
        let path = try await text { sl_prepare_app(self.handle, ipa.path, bundleID, $0) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Copie de l'IPA avec les changements demandés (lignes « clé\tvaleur »), à installer.
    func customizeApp(_ ipa: URL, options: String) async throws -> URL {
        let path = try await text { sl_customize_app(self.handle, ipa.path, options, $0) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Sauvegarde (ou restaure) les données d'une app dans l'archive `file`.
    func appData(bundleID: String, file: URL, restore: Bool, pairing: Data, ip: String, port: UInt16, prompts: EnginePrompts) async throws {
        try await simple {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            defer { withExtendedLifetime(prompts) {} }
            return withBytes(pairing) { pair, pairLen in
                sl_app_data(self.handle, pair, pairLen, ip, port, bundleID, file.path, restore, progressThunk, ctx)
            }
        }
    }

    /// Ouvre une app avec JIT activé.
    func enableJIT(bundleID: String, imageDirectory: URL, pairing: Data, ip: String, port: UInt16, prompts: EnginePrompts) async throws {
        try await simple {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            defer { withExtendedLifetime(prompts) {} }
            return withBytes(pairing) { pair, pairLen in
                sl_enable_jit(self.handle, pair, pairLen, ip, port, bundleID, imageDirectory.path, progressThunk, ctx)
            }
        }
    }

    /// Désinstalle une app de l'iPhone.
    func uninstall(bundleID: String, pairing: Data, ip: String, port: UInt16) async throws {
        try await simple {
            withBytes(pairing) { pair, pairLen in sl_uninstall(self.handle, pair, pairLen, ip, port, bundleID) }
        }
    }

    func listAppIDs() async throws -> String { try await text { sl_list_app_ids(self.handle, $0) } }
    func deleteAppID(_ id: String) async throws { try await simple { sl_delete_app_id(self.handle, id) } }
    func listCertificates() async throws -> String { try await text { sl_list_certificates(self.handle, $0) } }
    func revokeCertificate(_ serial: String) async throws { try await simple { sl_revoke_certificate(self.handle, serial) } }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

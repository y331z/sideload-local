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

    /// Signe et installe l'IPA (ou le dossier .app). Retourne (bundle id, nom).
    func install(ipa: URL, pairing: Data, ip: String, port: UInt16, prompts: EnginePrompts) async throws -> (String, String) {
        try await run {
            let ctx = Unmanaged.passUnretained(prompts).toOpaque()
            var bundleID: UnsafeMutablePointer<CChar>?
            var name: UnsafeMutablePointer<CChar>?
            let error = pairing.withUnsafeBytes { raw in
                sl_install(self.handle, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, ip, port,
                           ipa.path, progressThunk, certsThunk, appIDsThunk, ctx, &bundleID, &name)
            }
            if let error = take(error) { throw EngineError(message: error) }
            _ = prompts
            return (take(bundleID) ?? "", take(name) ?? "")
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

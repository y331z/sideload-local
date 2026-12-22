import Foundation

/// Position simulée par le cœur Rust (voir core/src/location.rs) : Remote Pairing, puis les
/// services développeur de l'iPhone. La position tient tant que la connexion est ouverte.
///
/// Les fonctions C sont bloquantes : elles tournent sur une file série, à part du moteur de
/// signature. Une installation en cours ne retarde donc pas la simulation.
final class LocationSimulator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.solo.location")
    private let handle: OpaquePointer?

    init() { handle = sl_location_new() }
    deinit { sl_location_free(handle) }

    /// Ouvre la connexion et fixe la position. Erreur « IMAGE » : l'image développeur manque.
    func start(pairing: Data, ip: String, port: UInt16, imageDirectory: URL, latitude: Double, longitude: Double) async throws {
        try await run {
            withBytes(pairing) { sl_location_start(self.handle, $0, $1, ip, port, imageDirectory.path, latitude, longitude) }
        }
    }

    /// Change la position sans rouvrir la connexion.
    func update(latitude: Double, longitude: Double) async throws {
        try await run { sl_location_set(self.handle, latitude, longitude) }
    }

    /// Rend la vraie position à l'iPhone et ferme la connexion.
    func stop() async { await close(clear: true) }

    /// Ferme la connexion sans rien envoyer (elle est déjà perdue).
    func disconnect() async { await close(clear: false) }

    private func close(clear: Bool) async {
        try? await run { sl_location_stop(self.handle, clear); return nil }
    }

    private func run(_ call: @escaping () -> UnsafeMutablePointer<CChar>?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if let error = take(call()) { continuation.resume(throwing: EngineError(message: error)) } else { continuation.resume() }
            }
        }
    }
}

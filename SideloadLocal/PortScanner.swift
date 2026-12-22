import Foundation
import Network
/// État du Wi‑Fi : la mise à jour de Sideload Local lui-même en a besoin.
enum WiFi {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func once(_ body: () -> Void) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            body()
        }
    }

    /// Vrai si l'iPhone est connecté à un réseau Wi‑Fi (vrai aussi si iOS ne répond pas vite).
    static func isConnected() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            let queue = DispatchQueue(label: "wifi-check")
            let box = Box()
            let finish: @Sendable (Bool) -> Void = { connected in
                box.once {
                    monitor.cancel()
                    continuation.resume(returning: connected)
                }
            }
            monitor.pathUpdateHandler = { path in finish(path.status == .satisfied) }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) { finish(true) }
        }
    }

    /// La mise à jour (et la re-signature) de Sideload Local lui-même ne passe qu'en Wi‑Fi.
    static let selfMessage = "Pas de Wi‑Fi : la mise à jour de Sideload Local lui-même ne marche qu'en Wi‑Fi (les autres apps s'installent aussi en données mobiles). Connecte l'iPhone à un Wi‑Fi, puis réessaie."
}

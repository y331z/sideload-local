import Foundation
import Network

/// Retrouve le port Remote Pairing de l'iPhone sans Bonjour (données mobiles, pas de
/// Wi‑Fi) : essaie les ports dynamiques à travers le tunnel LocalDevVPN. Un port fermé
/// répond tout de suite ; on garde ceux qui acceptent la connexion.
enum PortScanner {
    /// Ports ouverts sur `host` entre 49152 et 65535 (sauf `skip`), du plus bas au plus haut.
    static func openPorts(host: String, skip: Set<UInt16>, timeout: Double = 0.4, parallel: Int = 256) async -> [UInt16] {
        let ports = (UInt16(49152)...UInt16(65535)).filter { !skip.contains($0) && $0 != 62078 }
        var open: [UInt16] = []
        await withTaskGroup(of: (UInt16, Bool).self) { group in
            var next = 0
            while next < min(parallel, ports.count) {
                let port = ports[next]
                next += 1
                group.addTask { (port, await probe(host: host, port: port, timeout: timeout)) }
            }
            while let (port, ok) = await group.next() {
                if ok { open.append(port) }
                if next < ports.count {
                    let nextPort = ports[next]
                    next += 1
                    group.addTask { (nextPort, await probe(host: host, port: nextPort, timeout: timeout)) }
                }
            }
        }
        return open.sorted()
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return }
            done = true
            body()
        }
    }

    /// Vrai si une connexion TCP s'ouvre sur ce port avant `timeout` secondes.
    static func probe(host: String, port: UInt16, timeout: Double) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "port-\(port)")
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let once = Once()
            let finish: @Sendable (Bool) -> Void = { ok in
                once.run {
                    connection.cancel()
                    continuation.resume(returning: ok)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}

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

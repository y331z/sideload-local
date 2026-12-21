import Foundation

/// Cherche par Bonjour les ports du service Remote Pairing (`_remotepairing._tcp`)
/// annoncés sur le réseau local. Sert si le port enregistré a changé
/// (après un redémarrage de l'iPhone par exemple).
@MainActor
final class RemotePairingDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var ports: Set<UInt16> = []

    static func ports(timeout: Duration = .seconds(3)) async -> [UInt16] {
        let discovery = RemotePairingDiscovery()
        discovery.browser.delegate = discovery
        discovery.browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        try? await Task.sleep(for: timeout)
        discovery.browser.stop()
        discovery.services.forEach { $0.stop() }
        return discovery.ports.sorted()
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            services.append(service)
            service.delegate = self
            service.resolve(withTimeout: 2)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            if sender.port > 0 { ports.insert(UInt16(sender.port)) }
        }
    }
}

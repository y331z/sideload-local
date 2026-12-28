import Foundation
@preconcurrency import NetworkExtension

/// Pilote le VPN loopback intégré (l'extension `PacketTunnelProvider`), pour parler à
/// l'iPhone sans Clash Mi. S'il n'est pas disponible (droit réseau non accordé par la
/// signature), tout retombe en silence sur le VPN externe habituel.
@MainActor
final class LoopbackVPN: ObservableObject {
    static let shared = LoopbackVPN()

    enum State: Equatable { case off, connecting, on, unavailable(String) }
    @Published private(set) var state = State.off

    /// L'utilisateur veut-il le VPN intégré (défaut : oui). Éteint : Solo n'utilise que le VPN externe.
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "builtInVPN") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "builtInVPN") }
    }

    private var manager: NETunnelProviderManager?

    var isOn: Bool { if case .on = state { return true } else { return false } }

    /// Charge la configuration existante, ou en crée une.
    private func loadManager() async -> NETunnelProviderManager? {
        if let manager { return manager }
        let existing = try? await NETunnelProviderManager.loadAllFromPreferences()
        let manager = existing?.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == LoopbackTunnel.providerBundleID }
            ?? NETunnelProviderManager()
        self.manager = manager
        return manager
    }

    /// Démarre le tunnel loopback. Rend `true` s'il est connecté. Jamais d'erreur bloquante :
    /// si le droit réseau manque, met l'état `unavailable` et rend `false`.
    @discardableResult
    func connect() async -> Bool {
        guard enabled else { return false }
        if isOn { return true }
        state = .connecting
        guard let manager = await loadManager() else { state = .unavailable(""); return false }

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = LoopbackTunnel.providerBundleID
        proto.serverAddress = LoopbackTunnel.peerIP
        proto.providerConfiguration = [LoopbackTunnel.ifaceKey: LoopbackTunnel.ifaceIP, LoopbackTunnel.peerKey: LoopbackTunnel.peerIP]
        manager.protocolConfiguration = proto
        manager.localizedDescription = LoopbackTunnel.description
        manager.isEnabled = true

        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            try manager.connection.startVPNTunnel(options: [
                LoopbackTunnel.ifaceKey: LoopbackTunnel.ifaceIP as NSString,
                LoopbackTunnel.peerKey: LoopbackTunnel.peerIP as NSString,
            ])
        } catch {
            // Droit réseau absent, ou iOS refuse l'extension : on reste sur le VPN externe.
            state = .unavailable(error.localizedDescription)
            AppModel.shared.append("VPN intégré indisponible (\(error.localizedDescription)) : utilise ton VPN externe (Clash Mi).")
            return false
        }
        // Laisse l'extension démarrer (jusqu'à ~3 s).
        for _ in 0..<20 {
            if manager.connection.status == .connected { state = .on; return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        state = .unavailable(String(localized: "le tunnel n'a pas démarré"))
        return false
    }

    func disconnect() async {
        manager?.connection.stopVPNTunnel()
        if isOn || state == .connecting { state = .off }
    }

    /// Vrai si le VPN intégré est utilisable (déjà connecté, ou configuration chargeable).
    var looksAvailable: Bool {
        if case .unavailable = state { return false }
        return enabled
    }
}

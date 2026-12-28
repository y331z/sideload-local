import Foundation
@preconcurrency import NetworkExtension

/// Pilote le VPN loopback intégré (l'extension `PacketTunnelProvider`), pour parler à
/// l'iPhone sans Clash Mi. Un compte Apple gratuit n'a pas le droit réseau : Apple répond
/// 403 à la signature et iOS refuse l'extension. Dans ce cas on le retient une fois pour
/// toutes et on n'essaie plus — tout retombe en silence sur le VPN externe (Clash Mi).
@MainActor
final class LoopbackVPN: ObservableObject {
    static let shared = LoopbackVPN()

    enum State: Equatable { case off, connecting, on, unavailable }
    @Published private(set) var state = State.off

    /// L'utilisateur veut-il le VPN intégré (défaut : oui). Éteint : Solo n'utilise que le VPN externe.
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "builtInVPN") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "builtInVPN")
            // Le rallumer efface le souvenir d'un refus : on retente (utile si le certificat change).
            if newValue { markUnavailable(false); state = .off }
        }
    }

    /// Mémorisé entre deux lancements : le droit réseau a été refusé, inutile de réessayer.
    private var knownUnavailable: Bool {
        get { UserDefaults.standard.bool(forKey: "builtInVPNUnavailable") }
    }
    private func markUnavailable(_ value: Bool) { UserDefaults.standard.set(value, forKey: "builtInVPNUnavailable") }

    private var manager: NETunnelProviderManager?
    private var warned = false

    var isOn: Bool { state == .on }
    /// Vaut-il la peine de tenter le VPN intégré ? (Non si l'utilisateur l'a éteint ou si Apple l'a refusé.)
    var canTry: Bool { enabled && !knownUnavailable }
    var looksAvailable: Bool { canTry && state != .unavailable }

    private func loadManager() async -> NETunnelProviderManager? {
        if let manager { return manager }
        let existing = try? await NETunnelProviderManager.loadAllFromPreferences()
        let manager = existing?.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == LoopbackTunnel.providerBundleID }
            ?? NETunnelProviderManager()
        self.manager = manager
        return manager
    }

    /// Démarre le tunnel loopback. Rend `true` s'il est connecté. Jamais bloquant : au moindre
    /// refus, retient que c'est indisponible et ne réessaie plus.
    @discardableResult
    func connect() async -> Bool {
        guard canTry else { return false }
        if isOn { return true }
        state = .connecting
        guard let manager = await loadManager() else { fail(); return false }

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
            // Droit réseau absent (compte gratuit) : on arrête définitivement d'essayer.
            fail(permanent: true)
            return false
        }
        for _ in 0..<20 {
            if manager.connection.status == .connected { state = .on; return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        // Chargé mais pas démarré : peut être passager (on ne bannit pas pour toujours).
        fail()
        return false
    }

    private func fail(permanent: Bool = false) {
        state = .unavailable
        if permanent { markUnavailable(true) }
        if !warned {
            warned = true
            AppModel.shared.append("VPN intégré indisponible : Solo utilise ton VPN externe (Clash Mi). Ton compte Apple gratuit n'autorise pas d'extension VPN.")
        }
    }

    func disconnect() async {
        manager?.connection.stopVPNTunnel()
        if isOn || state == .connecting { state = .off }
    }
}

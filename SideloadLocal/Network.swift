import Foundation
import Network
import UIKit

/// État du réseau, suivi en continu. Ce qui passe par le tunnel (installer, re-signer, mettre à
/// jour Solo, détecter les apps, GPS) demande le Wi‑Fi, sauf avec l'essai en données mobiles
/// (`WiFi.cellularTrial`) ; le reste (signer en IPA, sources, comptes) marche toujours en 4G.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    /// Connecté à un réseau Wi‑Fi (vrai au démarrage, le temps qu'iOS réponde).
    @Published private(set) var wifi = true
    /// Accès à Internet (Wi‑Fi ou données mobiles).
    @Published private(set) var online = true
    /// Données mobiles disponibles.
    @Published private(set) var cellular = false
    /// Un VPN est allumé (Clash Mi, LocalDevVPN…).
    @Published private(set) var vpn = NetworkMonitor.hasVPN()

    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let anyMonitor = NWPathMonitor()
    private let cellMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let queue = DispatchQueue(label: "network-monitor")

    private init() {
        wifiMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in NetworkMonitor.shared.set(wifi: ok) }
        }
        anyMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            // iOS prévient aussi quand un VPN s'allume ou s'éteint.
            let vpn = Self.hasVPN()
            Task { @MainActor in
                let monitor = NetworkMonitor.shared
                if monitor.online != ok { monitor.online = ok }
                if monitor.vpn != vpn { monitor.vpn = vpn }
            }
        }
        cellMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in if NetworkMonitor.shared.cellular != ok { NetworkMonitor.shared.cellular = ok } }
        }
        wifiMonitor.start(queue: queue)
        anyMonitor.start(queue: queue)
        cellMonitor.start(queue: queue)
    }

    private func set(wifi value: Bool) {
        guard value != wifi else { return }
        wifi = value
        if value { NotificationCenter.default.post(name: .wifiCameBack, object: nil) }
    }

    /// Les interfaces « utun » avec une adresse IPv4 sont celles des VPN (celles d'iOS n'ont que de l'IPv6).
    nonisolated static func hasVPN() -> Bool {
        NetworkAddress.all().contains { $0.interface.hasPrefix("utun") }
    }

    /// Pour le journal : dit dans quelles conditions un essai a échoué.
    var diagnostic: String { "Réseau : \(wifi ? "Wi‑Fi" : cellular ? "données mobiles" : "aucun"), VPN \(Self.hasVPN() ? "détecté" : "non détecté")." }

    /// Texte court de l'état (écran Connexion, bannière).
    var summary: String {
        if wifi { return String(localized: "Wi‑Fi") }
        if cellular { return String(localized: "Données mobiles") }
        return online ? String(localized: "Connecté") : String(localized: "Hors ligne")
    }

    /// Ouvre les réglages Wi‑Fi d'iOS (ou ceux de l'app si iOS refuse le lien direct).
    static func openWiFiSettings() {
        let fallback = URL(string: UIApplication.openSettingsURLString)!
        if let url = URL(string: "App-Prefs:WIFI") {
            UIApplication.shared.open(url) { ok in if !ok { UIApplication.shared.open(fallback) } }
        } else {
            UIApplication.shared.open(fallback)
        }
    }

    static func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}

extension Notification.Name {
    /// L'iPhone vient de se connecter à un Wi‑Fi.
    static let wifiCameBack = Notification.Name("SLWiFiCameBack")
}

/// Messages liés au Wi‑Fi.
enum WiFi {
    /// Marque reconnue dans les erreurs (affiche la fenêtre « Wi‑Fi requis »).
    static let marker = "Wi‑Fi requis"
    static let required = "Wi‑Fi requis pour parler à l'iPhone. Connecte-toi à un réseau Wi‑Fi, puis réessaie."

    /// Essai en données mobiles avec un autre VPN (Clash Mi). Allumé par défaut ; éteint, Solo
    /// demande le Wi‑Fi comme avant.
    static let trialKey = "cellularTrial"
    static var cellularTrial: Bool { UserDefaults.standard.object(forKey: trialKey) as? Bool ?? true }

    /// Une action demandée par l'utilisateur peut passer par le tunnel.
    @MainActor static var canUseTunnel: Bool { NetworkMonitor.shared.wifi || cellularTrial || LoopbackVPN.shared.isOn }
    /// Pour ce qui part tout seul : sans Wi‑Fi, seulement si un VPN est allumé.
    @MainActor static var tunnelIsLikely: Bool { NetworkMonitor.shared.wifi || LoopbackVPN.shared.isOn || (cellularTrial && NetworkMonitor.hasVPN()) }

    /// Avant d'ouvrir le tunnel : allume le VPN loopback intégré s'il n'y a ni Wi‑Fi ni VPN externe.
    /// Sans effet si le droit réseau manque (repli silencieux sur le VPN externe).
    @MainActor static func prepareTunnel() async {
        guard LoopbackVPN.shared.canTry, !NetworkMonitor.shared.wifi, !NetworkMonitor.hasVPN() else { return }
        await LoopbackVPN.shared.connect()
    }
}

/// Fenêtre « Connexion impossible : Wi‑Fi requis ».
struct WiFiPrompt: Identifiable {
    let id = UUID()
    /// Ce qui attend le Wi‑Fi (ex. « GPS Local s'installera… »), ou nil.
    let queued: String?
}

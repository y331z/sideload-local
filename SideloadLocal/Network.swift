import Foundation
import Network
import UIKit

/// État du réseau, suivi en continu. LocalDevVPN ne marche qu'en Wi‑Fi : sans Wi‑Fi,
/// tout ce qui passe par le tunnel (installer, re-signer, mettre à jour Sideload Local,
/// détecter les apps) attend ; le reste (signer en IPA, sources, comptes) marche en 4G.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    /// Connecté à un réseau Wi‑Fi (vrai au démarrage, le temps qu'iOS réponde).
    @Published private(set) var wifi = true
    /// Accès à Internet (Wi‑Fi ou données mobiles).
    @Published private(set) var online = true
    /// Données mobiles disponibles.
    @Published private(set) var cellular = false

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
            Task { @MainActor in NetworkMonitor.shared.online = ok }
        }
        cellMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in NetworkMonitor.shared.cellular = ok }
        }
        wifiMonitor.start(queue: queue)
        anyMonitor.start(queue: queue)
        cellMonitor.start(queue: queue)
    }

    private func set(wifi value: Bool) {
        let came = value && !wifi
        wifi = value
        if came { NotificationCenter.default.post(name: .wifiCameBack, object: nil) }
    }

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
    static let required = "Wi‑Fi requis : LocalDevVPN ne marche qu'en Wi‑Fi. Connecte l'iPhone à un réseau Wi‑Fi, puis réessaie."

    /// Vrai si l'iPhone est en Wi‑Fi (état suivi en continu).
    @MainActor static var isConnected: Bool { NetworkMonitor.shared.wifi }
}

/// Fenêtre « Connexion impossible : Wi‑Fi requis ».
struct WiFiPrompt: Identifiable {
    let id = UUID()
    /// Ce qui attend le Wi‑Fi (ex. « GPS Local s'installera… »), ou nil.
    let queued: String?
}

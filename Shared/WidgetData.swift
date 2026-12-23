import Foundation
import ActivityKit

/// Ce que l'app écrit pour le widget : l'expiration de chaque app.
struct WidgetSnapshot: Codable {
    struct Item: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var expires: Date
    }
    var items: [Item]
    var updated: Date

    /// Groupe d'apps partagé entre l'app et son widget. Son nom dépend du compte qui a
    /// signé l'app : on le lit dans le profil embarqué au lieu de l'écrire en dur.
    static let group: String? = {
        var bundle = Bundle.main.bundleURL
        // Dans le widget : …/SideloadLocal.app/PlugIns/SideloadLocalWidget.appex
        if bundle.pathExtension == "appex" { bundle = bundle.deletingLastPathComponent().deletingLastPathComponent() }
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("embedded.mobileprovision")),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let rights = plist["Entitlements"] as? [String: Any],
              let groups = rights["com.apple.security.application-groups"] as? [String]
        else { return nil }
        return groups.first { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
    }()

    private static var url: URL? {
        guard let group else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("widget.json")
    }

    static func load() -> WidgetSnapshot? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// Vrai si le fichier a pu être écrit.
    func save() -> Bool {
        guard let url = Self.url, let data = try? JSONEncoder().encode(self) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// Jours pleins restants avant `date` (0 si c'est passé ou aujourd'hui).
    static func days(until date: Date, from now: Date) -> Int { max(0, Int(date.timeIntervalSince(now) / 86_400)) }
}

/// Avancée affichée sur l'écran verrouillé et dans la Dynamic Island.
struct SigningActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var appName: String
        var step: String
        var progress: Double
        /// « 2 sur 5 » pendant « Tout mettre à jour », sinon vide.
        var count: String
        /// Jumelage : code à taper dans Réglages (vide : où aller). nil : pas un jumelage.
        var code: String? = nil
    }
}

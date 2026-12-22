import Foundation

/// Reprise des lieux de l'ancienne app GPS Local, tant qu'elle est encore sur l'iPhone.
extension AppModel {
    /// GPS Local installée, si elle est dans « Mes apps ».
    var oldGPSLocal: SideloadedApp? {
        apps.first { $0.isInstalled && $0.bundleID.map(Self.baseBundleID) == "local.gpslocal.app" }
    }

    /// Lit les réglages de GPS Local dans une copie temporaire de ses données. Retourne le bilan à afficher.
    func importGPSLocalPlaces(from app: SideloadedApp) async -> String {
        guard let bundleID = app.bundleID else { return String(localized: "GPS Local est introuvable sur l'iPhone.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gps-local-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("donnees.zip"), content = folder.appendingPathComponent("contenu", isDirectory: true)
        let ok = await run(app.id, needsAccount: false) {
            try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
            self.append("Lecture des lieux de GPS Local…")
            try await self.withTunnel { pairing, port in
                try await self.engine.appData(bundleID: bundleID, file: copy, restore: false, pairing: pairing, ip: self.deviceIP, port: port, prompts: self.makePrompts())
            }
            try archive(content, copy, extract: true)
        }
        guard ok else { return String(localized: "Lecture impossible : \(lastError)") }
        let preferences = content.appendingPathComponent("Library/Preferences", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: preferences, includingPropertiesForKeys: nil)) ?? []
        var favorites: [Place] = [], history: [Place] = []
        for file in files where file.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: file),
                  let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { continue }
            let read = { (key: String) -> [Place] in (values[key] as? Data).flatMap { try? JSONDecoder().decode([Place].self, from: $0) } ?? [] }
            favorites += read("favorites")
            history += read("history")
        }
        guard !favorites.isEmpty || !history.isEmpty else { return String(localized: "Aucun lieu trouvé dans GPS Local.") }
        let added = GPSModel.shared.merge(favorites: favorites, history: history)
        append("Lieux repris de GPS Local : \(added) favori(s).")
        return String(localized: "\(added) favori(s) ajouté(s). Tes positions récentes sont là aussi.")
    }
}

import Foundation

/// Journal du module GPS, gardé dans un fichier (Application Support/gps-journal.log) : il survit à la
/// fermeture de l'app et peut être partagé, ou lu depuis un Mac.
/// Il ne contient ni l'appairage ni l'ECID, mais il contient les positions simulées.
struct GPSJournal {
    let url: URL
    /// Au-delà, seule la moitié la plus récente est gardée.
    var maxBytes: UInt64 = 512 * 1024

    static let shared: GPSJournal = {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return GPSJournal(url: folder.appendingPathComponent("gps-journal.log"))
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func stamp(_ text: String, at date: Date = Date()) -> String {
        "\(formatter.string(from: date))  \(text.replacingOccurrences(of: "\n", with: " "))"
    }

    /// Ajoute une ligne. Un échec d'écriture ne doit jamais gêner la simulation.
    func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            // Lisible aussi iPhone verrouillé : c'est là que la connexion saute le plus souvent.
            try? data.write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            return
        }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        try? handle.write(contentsOf: data)
        if size + UInt64(data.count) > maxBytes { trim() }
    }

    /// Les dernières lignes, de la plus ancienne à la plus récente.
    func tail(_ count: Int) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(count).map(String.init)
    }

    func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    private func trim() {
        guard let data = try? Data(contentsOf: url) else { return }
        var kept = data.suffix(Int(maxBytes / 2))
        if let newline = kept.firstIndex(of: 0x0A) { kept = kept[kept.index(after: newline)...] } // pas de ligne coupée
        try? Data(kept).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

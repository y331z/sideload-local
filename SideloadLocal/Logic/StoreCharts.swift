import Foundation

/// Catégories de l'App Store, avec les numéros d'Apple. Les plus consultées d'abord.
enum StoreGenre: Int, CaseIterable, Identifiable {
    case all = 0
    case social = 6005, entertainment = 6016, games = 6014, photo = 6008, music = 6011, shopping = 6024, travel = 6003, food = 6023
    case sports = 6004, health = 6013, productivity = 6007, utilities = 6002, finance = 6015, education = 6017, news = 6009
    case lifestyle = 6012, navigation = 6010, weather = 6001, books = 6018, magazines = 6021, business = 6000, design = 6027
    case reference = 6006, medical = 6020, developer = 6026

    var id: Int { rawValue }

    var symbol: String {
        switch self {
        case .all: return "star.fill"
        case .social: return "person.2.fill"
        case .entertainment: return "play.tv.fill"
        case .games: return "gamecontroller.fill"
        case .photo: return "camera.fill"
        case .music: return "music.note"
        case .shopping: return "cart.fill"
        case .travel: return "airplane"
        case .food: return "fork.knife"
        case .sports: return "sportscourt.fill"
        case .health: return "heart.fill"
        case .productivity: return "checklist"
        case .utilities: return "wrench.and.screwdriver.fill"
        case .finance: return "creditcard.fill"
        case .education: return "graduationcap.fill"
        case .news: return "newspaper.fill"
        case .lifestyle: return "leaf.fill"
        case .navigation: return "map.fill"
        case .weather: return "cloud.sun.fill"
        case .books: return "book.fill"
        case .magazines: return "magazine.fill"
        case .business: return "briefcase.fill"
        case .design: return "paintbrush.fill"
        case .reference: return "text.book.closed.fill"
        case .medical: return "cross.case.fill"
        case .developer: return "hammer.fill"
        }
    }

    /// Classement public d'Apple : les apps gratuites les plus téléchargées du pays.
    func chart(country: String, limit: Int = 100) -> URL? {
        let genre = self == .all ? "" : "genre=\(rawValue)/"
        return URL(string: "https://itunes.apple.com/\(country.lowercased())/rss/topfreeapplications/limit=\(limit)/\(genre)json")
    }
}

/// Une ligne du classement.
struct ChartApp: Equatable {
    let id: Int64
    let bundleID: String
    let name: String
    let developer: String
    let icon: URL?
    let isFree: Bool

    static func parse(_ root: Any) -> [ChartApp] {
        guard let feed = (root as? [String: Any])?["feed"] as? [String: Any] else { return [] }
        // Une seule app : Apple donne l'objet lui-même au lieu d'une liste.
        let entries = feed["entry"] as? [[String: Any]] ?? (feed["entry"] as? [String: Any]).map { [$0] } ?? []
        func label(_ value: Any?) -> String { (value as? [String: Any])?["label"] as? String ?? "" }
        var seen = Set<Int64>()
        return entries.compactMap { entry in
            guard let attributes = (entry["id"] as? [String: Any])?["attributes"] as? [String: Any],
                  let id = (attributes["im:id"] as? String).flatMap(Int64.init), let bundleID = attributes["im:bundleId"] as? String, seen.insert(id).inserted else { return nil }
            let price = ((entry["im:price"] as? [String: Any])?["attributes"] as? [String: Any])?["amount"] as? String ?? ""
            // 100 pixels d'origine : trop flou sur un iPhone.
            let icon = label((entry["im:image"] as? [[String: Any]])?.last).replacingOccurrences(of: "/100x100bb", with: "/200x200bb")
            return ChartApp(id: id, bundleID: bundleID, name: label(entry["im:name"]), developer: label(entry["im:artist"]),
                            icon: URL(string: icon), isFree: Double(price) == 0)
        }
    }
}

import SwiftUI
import AppIntents

/// Les modules de Solo, dans l'ordre de l'accueil.
enum SoloTool: String, CaseIterable, Identifiable, Hashable {
    case sideload, gps, codes, authenticator, photos, network, device, text

    var id: String { rawValue }
    /// Réglage « Ouvrir au lancement ».
    static let startKey = "startTool"
    /// Les deux grandes apps, présentées en premier.
    static let main: [SoloTool] = [.sideload, .gps]
    static let tools: [SoloTool] = allCases.filter { !main.contains($0) }

    var title: String {
        switch self {
        case .sideload: return "Sideload"
        case .gps: return "GPS"
        case .codes: return String(localized: "Codes QR")
        case .authenticator: return String(localized: "Codes 2FA")
        case .photos: return String(localized: "Photos")
        case .network: return String(localized: "Réseau")
        case .device: return String(localized: "iPhone")
        case .text: return String(localized: "Texte")
        }
    }

    var symbol: String {
        switch self {
        case .sideload: return "arrow.down.app.fill"
        case .gps: return "location.fill"
        case .codes: return "qrcode"
        case .authenticator: return "key.fill"
        case .photos: return "photo.fill"
        case .network: return "network"
        case .device: return "iphone"
        case .text: return "textformat"
        }
    }

    var color: Color {
        switch self {
        case .sideload: return Color(red: 0.38, green: 0.14, blue: 0.96)
        case .gps: return Color(red: 0.13, green: 0.65, blue: 0.33)
        case .codes: return Color(red: 0.20, green: 0.20, blue: 0.24)
        case .authenticator: return Color(red: 0.05, green: 0.42, blue: 0.95)
        case .photos: return Color(red: 0.91, green: 0.42, blue: 0.05)
        case .network: return Color(red: 0.02, green: 0.52, blue: 0.60)
        case .device: return Color(red: 0.40, green: 0.43, blue: 0.49)
        case .text: return Color(red: 0.85, green: 0.18, blue: 0.42)
        }
    }
}

/// Outils mis en haut de l'accueil, dans l'ordre choisi (« photos,codes »).
enum FavoriteTools {
    static let key = "favoriteTools"

    static func read(_ text: String) -> [SoloTool] {
        var list: [SoloTool] = []
        for name in text.split(separator: ",") {
            if let tool = SoloTool(rawValue: String(name)), SoloTool.tools.contains(tool), !list.contains(tool) { list.append(tool) }
        }
        return list
    }

    static func write(_ tools: [SoloTool]) -> String { tools.map(\.rawValue).joined(separator: ",") }

    static func toggling(_ tool: SoloTool, in text: String) -> String {
        let list = read(text)
        return write(list.contains(tool) ? list.filter { $0 != tool } : list + [tool])
    }
}

enum SoloScreen: Hashable {
    case home, settings, tool(SoloTool)
}

/// Quel écran est affiché. Changer de module n'arrête rien : une position simulée ou une
/// installation continue derrière.
@MainActor
final class SoloModel: ObservableObject {
    static let shared = SoloModel()

    @Published private(set) var screen: SoloScreen
    /// Module d'où l'on a ouvert les réglages, pour y revenir.
    private var origin: SoloScreen = .home

    private init() {
        let start = UserDefaults.standard.string(forKey: SoloTool.startKey).flatMap(SoloTool.init(rawValue:))
        screen = start.map(SoloScreen.tool) ?? .home
    }

    func open(_ next: SoloScreen) {
        guard next != screen else { return }
        origin = next == .settings ? screen : .home
        screen = next
    }

    /// Bouton en haut à gauche de chaque module.
    func close() {
        screen = screen == .settings ? origin : .home
        origin = .home
    }
}

// MARK: - Raccourcis

extension SoloTool: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Outil"
    static var caseDisplayRepresentations: [SoloTool: DisplayRepresentation] = [
        .sideload: "Sideload", .gps: "GPS", .codes: "Codes QR", .authenticator: "Codes 2FA",
        .photos: "Photos", .network: "Réseau", .device: "iPhone", .text: "Texte"
    ]
}

struct OpenToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Ouvrir un outil"
    static var description = IntentDescription("Ouvre Solo directement sur un outil.")
    static var openAppWhenRun = true

    @Parameter(title: "Outil") var tool: SoloTool

    static var parameterSummary: some ParameterSummary { Summary("Ouvrir \(\.$tool)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        SoloModel.shared.open(.tool(tool))
        return .result()
    }
}

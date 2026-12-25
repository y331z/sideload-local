import SwiftUI

/// Racine de l'app : le Store et la bibliothèque, ou l'app de Solo ouverte (GPS, codes…).
struct SoloRoot: View {
    @StateObject private var solo = SoloModel.shared

    /// Changement d'écran immédiat, sans zoom ni fondu : animé, chaque module se remettait en
    /// place (barres, onglets, carte) sous les yeux de l'utilisateur.
    var body: some View {
        screen
            .id(solo.screen)
            .transition(.identity)
            .transaction(value: solo.screen) { $0.animation = nil }
    }

    @ViewBuilder private var screen: some View {
        switch solo.screen {
        case .home, .tool(.sideload): SideloadModule()
        case .tool(.gps): GPSModule()
        case .tool(.codes): CodesView()
        case .tool(.authenticator): AuthenticatorView()
        case .tool(.photos): PhotosToolView()
        case .tool(.network): NetworkToolView()
        case .tool(.device): DeviceView()
        case .tool(.text): TextToolView()
        }
    }
}

/// Écran principal : accueil, bibliothèque, réglages.
struct SideloadModule: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView(selection: $model.tab) {
            HomeView().tabItem { Label("Accueil", systemImage: "house.fill") }.tag(3)
                .badge(model.appsWithUpdates.count)
            AppsView().tabItem { Label("Bibliothèque", systemImage: "square.stack.3d.up.fill") }.tag(0)
            SettingsView().tabItem { Label("Réglages", systemImage: "gearshape.fill") }.tag(5)
        }
    }
}

extension View {
    /// Croix en haut à gauche : ferme l'app de Solo ouverte.
    func homeButton() -> some View {
        toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { SoloModel.shared.close() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Fermer")
            }
        }
    }
}

// MARK: - Apps de Solo

/// Icône d'une app de Solo : une vraie icône d'app (Icons/Tool-….png).
struct ToolIcon: View {
    let tool: SoloTool
    var size = 60.0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Group {
            if let image = UIImage(named: "Tool-\(tool.rawValue)") {
                Image(uiImage: image).resizable()
            } else {
                Image(systemName: tool.symbol).font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: size, height: size).background(tool.color)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        // Reflet sur le bord, comme le verre des icônes d'iOS.
        .overlay {
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.1), .white.opacity(0.1), .white.opacity(0.5)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: size / 64)
        }
        .accessibilityHidden(true)
    }
}

/// « Ouvrir », comme pour une app installée : l'app s'ouvre dans Solo.
struct OpenToolButton: View {
    let tool: SoloTool

    var body: some View {
        Button("Ouvrir") { SoloModel.shared.open(.tool(tool)) }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).fontWeight(.semibold)
    }
}

/// Ligne de la bibliothèque : GPS, codes, photos… rangés avec les apps installées.
struct ToolRow: View {
    let tool: SoloTool

    var body: some View {
        HStack(spacing: 12) {
            ToolIcon(tool: tool, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title).font(.headline).lineLimit(1)
                if tool == .gps { GPSStatusText() } else { Text(tool.about).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 8)
            OpenToolButton(tool: tool)
        }
        .padding(.vertical, 2)
    }
}

/// « Position simulée : Paris », en direct.
struct GPSStatusText: View {
    @ObservedObject private var gps = GPSModel.shared

    var body: some View {
        Text(text).font(.caption).foregroundStyle(gps.isActive ? Color.green : Color.secondary).lineLimit(2)
    }

    private var text: String {
        if gps.isBusy { return String(localized: "Connexion…") }
        guard gps.isActive else { return SoloTool.gps.about }
        if gps.waitingWiFi { return String(localized: "En attente du Wi‑Fi") }
        return String(localized: "Position simulée : \(gps.history.first?.name ?? String(format: "%.4f, %.4f", gps.latitude, gps.longitude))")
    }
}

/// Information qui demande une action (mise à jour, premiers pas).
struct NoticeRow: View {
    let text: LocalizedStringKey
    let symbol: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title3).foregroundStyle(tint)
                Text(text).font(.subheadline.weight(.medium)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - Styles

/// Léger enfoncement au toucher ; simple fondu si les animations sont réduites.
struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// Bouton principal, à la couleur choisie : texte noir sur les couleurs claires, blanc sinon.
struct AccentButtonStyle: PrimitiveButtonStyle {
    @AppStorage("accent") private var accent = AccentChoice.violet.rawValue

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) { configuration.trigger() } label: {
            configuration.label.foregroundStyle((AccentChoice(rawValue: accent) ?? .violet).textColor)
        }
        .buttonStyle(.borderedProminent)
    }
}

extension PrimitiveButtonStyle where Self == AccentButtonStyle {
    static var accent: AccentButtonStyle { AccentButtonStyle() }
}

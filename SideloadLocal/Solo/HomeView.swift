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
        case .settings: SoloSettingsView()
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

/// Écran principal : le Store, la bibliothèque et la recherche.
struct SideloadModule: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if #available(iOS 18.0, *) {
            // Avec iOS 26, la recherche devient un bouton rond à part.
            TabView(selection: $model.tab) {
                Tab("Découvrir", systemImage: "square.grid.2x2.fill", value: 3) { StoreView() }
                    .badge(model.appsWithUpdates.count)
                Tab("Bibliothèque", systemImage: "square.stack.3d.up.fill", value: 0) { AppsView() }
                Tab(value: 4, role: .search) { StoreSearchView() }
            }
        } else {
            TabView(selection: $model.tab) {
                StoreView().tabItem { Label("Découvrir", systemImage: "square.grid.2x2.fill") }.tag(3)
                    .badge(model.appsWithUpdates.count)
                AppsView().tabItem { Label("Bibliothèque", systemImage: "square.stack.3d.up.fill") }.tag(0)
                StoreSearchView().tabItem { Label("Rechercher", systemImage: "magnifyingglass") }.tag(4)
            }
        }
    }
}

extension View {
    /// Croix en haut à gauche : ferme l'app de Solo ouverte (ou les réglages).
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

/// Présentation de l'icône en haut de la page d'une app.
enum AppPageStyle: String, CaseIterable, Identifiable {
    case stack, flat, glow, reflection, compact
    static let key = "appPageStyle"
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .stack: return "Pile 3D"
        case .flat: return "Simple"
        case .glow: return "Halo"
        case .reflection: return "Reflet"
        case .compact: return "Compact"
        }
    }
}

/// L'icône d'une app selon le style choisi. `size` : côté de l'icône.
struct StyledIcon<Icon: View>: View {
    let style: AppPageStyle
    let size: Double
    @ViewBuilder let icon: Icon

    var body: some View {
        switch style {
        case .flat, .compact:
            icon
        case .glow:
            icon.background { icon.scaleEffect(1.15).blur(radius: size * 0.22).opacity(0.75).accessibilityHidden(true) }
                .padding(size * 0.16)
        case .reflection:
            VStack(spacing: size * 0.05) {
                icon
                icon.scaleEffect(y: -1)
                    .frame(height: size * 0.4, alignment: .top)
                    .clipped()
                    .mask { LinearGradient(colors: [.black.opacity(0.4), .clear], startPoint: .top, endPoint: .bottom) }
                    .accessibilityHidden(true)
            }
        case .stack:
            ZStack {
                ForEach([2, 1, 0], id: \.self) { layer in
                    icon.opacity([1, 0.55, 0.3][layer])
                        .rotation3DEffect(.degrees(48), axis: (x: 1, y: 0, z: 0), perspective: 0.3)
                        .rotationEffect(.degrees(-14))
                        .offset(y: Double(layer) * size * 0.15)
                        .accessibilityHidden(layer > 0)
                }
            }
            .padding(.bottom, size * 0.15)
        }
    }
}

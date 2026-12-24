import SwiftUI

/// Racine de l'app : l'accueil, ou le module ouvert.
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
        case .home: HomeView()
        case .settings: SoloSettingsView()
        case .tool(.sideload): SideloadModule()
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

/// Module Sideload : le Store, la bibliothèque et la recherche.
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
    /// Retour à l'accueil, en haut à gauche de l'écran principal d'un module.
    func homeButton() -> some View {
        toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { SoloModel.shared.close() } label: { Image(systemName: "square.grid.2x2.fill") }
                    .accessibilityLabel("Accueil de Solo")
            }
        }
    }
}

// MARK: - Accueil

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var gps = GPSModel.shared
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth = 96.0
    @State private var settingUp = false
    @State private var editing = false
    @AppStorage(FavoriteTools.key) private var favorites = ""

    var body: some View {
        let chosen = FavoriteTools.read(favorites)
        let others = SoloTool.tools.filter { !chosen.contains($0) }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    if !chosen.isEmpty { section("Favoris", chosen, editable: true) }
                    VStack(spacing: 12) {
                        if let update = model.latestKnownUpdate {
                            NoticeRow(text: "Solo \(update.version) est disponible", symbol: "arrow.down.circle.fill", tint: .green) { model.openUpdates() }
                        }
                        if !model.isReady {
                            NoticeRow(text: "Pour commencer : prépare Solo en quelques étapes", symbol: "sparkles", tint: .orange) { settingUp = true }
                        }
                        SideloadCard()
                        GPSCard(gps: gps)
                    }
                    if !others.isEmpty { section("Outils", others, editable: chosen.isEmpty) }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .sheet(isPresented: $editing) { FavoritesView() }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Solo")
            .navigationDestination(isPresented: $settingUp) { SetupView() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { SoloModel.shared.open(.settings) } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Réglages de Solo")
                }
            }
        }
    }

    private func section(_ title: LocalizedStringKey, _ tools: [SoloTool], editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if editable {
                    Button { editing = true } label: { Text(favorites.isEmpty ? "Choisir des favoris" : "Modifier") }
                        .font(.subheadline)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 12, alignment: .top)], spacing: 22) {
                ForEach(tools) { tool in
                    ToolTile(tool: tool)
                        .contextMenu {
                            if FavoriteTools.read(favorites).contains(tool) {
                                Button { toggle(tool) } label: { Label("Retirer des favoris", systemImage: "star.slash") }
                            } else {
                                Button { toggle(tool) } label: { Label("Ajouter aux favoris", systemImage: "star") }
                            }
                        }
                }
            }
        }
    }

    private func toggle(_ tool: SoloTool) {
        withAnimation(.easeOut(duration: 0.25)) { favorites = FavoriteTools.toggling(tool, in: favorites) }
    }
}

/// Choisir et ranger les outils favoris.
private struct FavoritesView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FavoriteTools.key) private var favorites = ""

    var body: some View {
        let chosen = FavoriteTools.read(favorites)
        let others = SoloTool.tools.filter { !chosen.contains($0) }
        NavigationStack {
            List {
                Section {
                    ForEach(chosen) { tool in row(tool) }
                        .onMove { from, to in
                            var list = chosen
                            list.move(fromOffsets: from, toOffset: to)
                            favorites = FavoriteTools.write(list)
                        }
                        .onDelete { indexes in
                            var list = chosen
                            list.remove(atOffsets: indexes)
                            favorites = FavoriteTools.write(list)
                        }
                } header: { Text("Favoris") } footer: {
                    if chosen.isEmpty { Text("Touche un outil ci-dessous pour le mettre tout en haut de l'accueil.") }
                }
                if !others.isEmpty {
                    Section("Autres outils") {
                        ForEach(others) { tool in
                            Button { favorites = FavoriteTools.toggling(tool, in: favorites) } label: {
                                HStack {
                                    row(tool)
                                    Spacer()
                                    Image(systemName: "plus.circle.fill").font(.title3).foregroundStyle(.green)
                                }
                            }
                            .accessibilityHint("Ajouter aux favoris")
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Favoris")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("OK") { dismiss() }.fontWeight(.semibold) }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ tool: SoloTool) -> some View {
        HStack(spacing: 12) {
            ToolIcon(tool: tool, size: 36)
            Text(tool.title).foregroundStyle(Color.primary)
        }
    }
}

/// Icône d'un module : une vraie icône d'app (Icons/Tool-….png).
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

private struct ToolTile: View {
    let tool: SoloTool

    var body: some View {
        Button { SoloModel.shared.open(.tool(tool)) } label: {
            VStack(spacing: 8) {
                ToolIcon(tool: tool, size: 64)
                Text(tool.title).font(.subheadline).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

/// Carte d'une grande app : son icône, son nom et ce qui s'y passe en ce moment.
private struct MainCard<Accessory: View>: View {
    let tool: SoloTool
    let status: String
    var progress: Double?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 14) {
            Button { SoloModel.shared.open(.tool(tool)) } label: {
                HStack(spacing: 14) {
                    ToolIcon(tool: tool)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tool.title).font(.title3.weight(.semibold)).foregroundStyle(.primary)
                        Text(status).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading).lineLimit(3)
                        if let progress { ProgressView(value: min(1, max(0, progress))).padding(.top, 2) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            accessory
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private struct SideloadCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        MainCard(tool: .sideload, status: status, progress: model.isBusy ? model.progress : nil) {
            if !model.isBusy, !model.appsWithUpdates.isEmpty {
                Text("\(model.appsWithUpdates.count)")
                    .font(.footnote.bold().monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(minWidth: 26, minHeight: 26)
                    .background(.red, in: Capsule())
                    .accessibilityLabel("\(model.appsWithUpdates.count) mises à jour")
            }
        }
    }

    private var status: String {
        if model.isBusy { return model.step.isEmpty ? String(localized: "Opération en cours…") : model.step }
        let installed = model.apps.filter(\.isInstalled)
        guard !installed.isEmpty else { return String(localized: "Installe des apps depuis l'iPhone, sans ordinateur") }
        let next = installed.compactMap { app in app.expiresAt.map { (app.name, $0) } }.min { $0.1 < $1.1 }
        guard let next else { return String(localized: "\(installed.count) apps installées") }
        if next.1 <= Date() { return String(localized: "\(next.0) a expiré : à re-signer") }
        return String(localized: "\(next.0) expire \(next.1.formatted(.relative(presentation: .named)))")
    }
}

private struct GPSCard: View {
    @ObservedObject var gps: GPSModel

    var body: some View {
        MainCard(tool: .gps, status: status) {
            if gps.isActive {
                Button("Arrêter", role: .destructive) { Task { await gps.stop() } }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .disabled(gps.isBusy)
            }
        }
    }

    private var status: String {
        if gps.isBusy { return String(localized: "Connexion…") }
        guard gps.isActive else { return String(localized: "Change la position de l'iPhone, suis un trajet") }
        if gps.waitingWiFi { return String(localized: "En attente du Wi‑Fi") }
        return String(localized: "Position simulée : \(gps.history.first?.name ?? String(format: "%.4f, %.4f", gps.latitude, gps.longitude))")
    }
}

/// Information qui demande une action (mise à jour, appairage).
private struct NoticeRow: View {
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
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(PressStyle())
    }
}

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

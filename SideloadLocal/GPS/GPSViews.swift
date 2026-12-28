import SwiftUI
import MapKit
import AppIntents

/// Module GPS : la carte et ses réglages.
struct GPSModule: View {
    @StateObject private var gps = GPSModel.shared
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            GPSMapScreen(movement: gps.movement)
                .modifier(DockBackground())
                .tabItem { Label("Carte", systemImage: "map.fill") }
                .tag(0)
            GPSSettingsView()
                .tabItem { Label("Réglages", systemImage: "gearshape.fill") }
                .tag(1)
        }
        .environmentObject(gps)
    }
}

// MARK: - Carte

struct GPSMapScreen: View {
    @EnvironmentObject private var model: GPSModel
    @ObservedObject var movement: Movement

    @State private var heading = 0.0
    /// Hauteur du panneau et des onglets, pour centrer la carte dans sa partie visible.
    /// Reprend la dernière hauteur connue : sinon la carte se recadre juste après l'ouverture.
    @State private var panelHeight = UserDefaults.standard.object(forKey: "gpsPanelHeight") as? Double ?? 250
    @State private var camera: MapCameraPosition
    @State private var fullScreen = false
    @State private var query = ""
    @State private var touch: CGPoint?
    @State private var results: [MKMapItem] = []
    @State private var showPlaces = false
    @AppStorage("mapStyle") private var mapStyle = 0
    @FocusState private var searching: Bool

    /// La carte s'ouvre déjà au bon endroit et à la bonne échelle.
    init(movement: Movement) {
        self.movement = movement
        _camera = State(initialValue: .region(Self.region(for: GPSModel.shared.coordinate)))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                map
                overlays
            }
            // La carte occupe le haut de l'écran ; en bas, un panneau flouté laisse voir les onglets.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !fullScreen { bottomPanel.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(fullScreen ? .hidden : .visible, for: .tabBar)
            .statusBarHidden(fullScreen)
            .animation(.snappy, value: fullScreen)
            .sheet(isPresented: $showPlaces) {
                PlacesSheet { c in
                    withAnimation { camera = .region(Self.region(for: c)) }
                    choose(c)
                }
                .environmentObject(model)
            }
        }
    }

    private var map: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let path = movement.runner?.path ?? movement.path {
                    MapPolyline(coordinates: path.points.map(\.coordinate))
                        .stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                ForEach(Array(movement.stops.dropFirst().enumerated()), id: \.offset) { index, stop in
                    Annotation("Étape \(index + 1)", coordinate: stop.coordinate) {
                        Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.white)
                            .frame(width: 24, height: 24).background(Color.blue, in: Circle())
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                    }
                    .annotationTitles(.hidden)
                }
                Annotation("Position simulée", coordinate: model.coordinate, anchor: .bottom) {
                    SimulatedPin(active: model.isActive)
                }
                .annotationTitles(.hidden)
            }
            .mapStyle(style)
            .safeAreaPadding(.bottom, fullScreen ? 0 : panelHeight)
            .mapControls { MapCompass(); MapScaleView() }
            .onMapCameraChange(frequency: .continuous) { context in
                if movement.joystick { heading = context.camera.heading }
            }
            .onMapCameraChange(frequency: .onEnd) { heading = $0.camera.heading }
            // Où le doigt s'est posé (connu dès le contact).
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if touch == nil { touch = value.startLocation; Haptics.prepare() }
                    }
                    .onEnded { _ in touch = nil }
            )
            // Appui court (0,25 s) sans bouger : pose le pin tout de suite, doigt encore posé.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.25, maximumDistance: 12)
                    .onEnded { _ in
                        guard let point = touch, let c = proxy.convert(point, from: .local) else { return }
                        choose(c)
                    }
            )
            // En haut, la carte passe sous l'heure ; en bas, elle s'arrête derrière le panneau flouté.
            .ignoresSafeArea()
        }
    }

    private var overlays: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                if !fullScreen {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            RoundButton(systemImage: "xmark", label: "Fermer") {
                                searching = false
                                SoloModel.shared.close()
                            }
                            searchBar
                        }
                        if !results.isEmpty { resultsList }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                VStack(spacing: 10) {
                    RoundButton(systemImage: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                label: fullScreen ? "Quitter le plein écran" : "Plein écran") {
                        searching = false
                        fullScreen.toggle()
                    }
                    RoundButton(systemImage: "location.viewfinder", label: "Recentrer sur le pin") {
                        withAnimation { camera = .region(Self.region(for: model.coordinate)) }
                    }
                    if !fullScreen {
                        RoundButton(systemImage: "star", label: "Favoris et récents") {
                            searching = false
                            showPlaces = true
                        }
                        RoundButton(systemImage: "point.topleft.down.to.point.bottomright.curvepath", label: "Trajet") {
                            searching = false
                            if movement.planning { movement.cancelPlan() } else { movement.plan() }
                        }
                        RoundButton(systemImage: "gamecontroller", label: "Joystick") {
                            searching = false
                            if movement.joystick { movement.stop() } else { Task { await movement.showJoystick() } }
                        }
                        // Place gagnée pour les panneaux plus hauts, sur les petits iPhone.
                        if !movement.planning && !movement.isMoving { RoundButton(systemImage: mapStyle == 0 ? "map" : mapStyle == 1 ? "globe.europe.africa.fill" : "square.2.layers.3d", label: "Style de carte") {
                            mapStyle = (mapStyle + 1) % 3
                        } }
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    /// Panneau du bas, sur un flou qui apparaît en fondu et descend derrière les onglets.
    private var bottomPanel: some View {
        VStack(spacing: 0) {
            if movement.planning {
                PlanPanel(movement: movement)
            } else if let runner = movement.runner {
                TripPanel(movement: movement, runner: runner)
            } else if movement.joystick {
                JoystickPanel(movement: movement, heading: heading)
            } else {
                GPSStatusCard()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 34)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background {
            Rectangle()
                .fill(.regularMaterial)
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 34)
                        Color.black
                    }
                    .ignoresSafeArea()
                }
                .ignoresSafeArea(edges: .bottom)
        }
        .background {
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size.height + geo.safeAreaInsets.bottom, initial: true) { _, height in
                    guard abs(panelHeight - height) > 0.5 else { return }
                    panelHeight = height
                    UserDefaults.standard.set(height, forKey: "gpsPanelHeight")
                }
            }
        }
        .animation(.snappy, value: movement.planning)
        .animation(.snappy, value: movement.joystick)
    }

    /// Lieu choisi sur la carte, par la recherche ou dans les favoris : étape d'un trajet en
    /// préparation, sinon nouvelle position.
    private func choose(_ c: CLLocationCoordinate2D) {
        if movement.planning {
            searching = false
            Haptics.drop()
            movement.addStop(c)
        } else {
            drop(at: c)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Lieu, adresse ou coordonnées", text: $query)
                .focused($searching)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .onSubmit { Task { await search() } }
            if !query.isEmpty {
                Button { query = ""; results = [] } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .accessibilityLabel("Effacer")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .glass(Capsule())
    }

    private func drop(at c: CLLocationCoordinate2D) {
        searching = false
        Haptics.drop()
        Task {
            await model.moveTo(c)
            if model.errorMessage == nil { Haptics.success() } else { Haptics.error() }
        }
    }

    private static func region(for c: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: c, latitudinalMeters: 2000, longitudinalMeters: 2000)
    }

    private var style: MapStyle {
        switch mapStyle {
        case 1: return .imagery(elevation: .realistic)
        case 2: return .hybrid(elevation: .realistic, pointsOfInterest: .excludingAll)
        default: return .standard(elevation: .realistic, pointsOfInterest: .excludingAll)
        }
    }

    /// Résultats de recherche : on choisit le bon lieu.
    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(results.prefix(6).enumerated()), id: \.offset) { index, item in
                Button {
                    go(to: item.placemark.coordinate)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name ?? "Lieu").font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                        if let address = item.placemark.title, address != item.name {
                            Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < min(results.count, 6) - 1 { Divider().padding(.leading, 14) }
            }
        }
        .glass(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func go(to c: CLLocationCoordinate2D) {
        results = []
        withAnimation { camera = .region(Self.region(for: c)) }
        choose(c)
    }

    /// Recherche : coordonnées ou lien collés (direct), sinon une liste de lieux.
    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let c = CoordinateParser.parse(text) {
            model.append(String(format: "Coordonnées reconnues : %.6f, %.6f", c.latitude, c.longitude))
            go(to: c)
            return
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.region = Self.region(for: model.coordinate)
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard !response.mapItems.isEmpty else { results = []; model.append("Aucun résultat pour « \(text) »."); return }
            if response.mapItems.count == 1 { go(to: response.mapItems[0].placemark.coordinate) } else { results = response.mapItems }
        } catch {
            results = []
            model.append("Recherche : \(error.localizedDescription)")
        }
    }
}

/// Le pin : vert quand la position est simulée, rouge sinon.
struct SimulatedPin: View {
    let active: Bool

    var body: some View {
        Image(systemName: "mappin.circle.fill")
            .font(.system(size: 34))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, active ? Color.green : Color.red)
            .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            .padding(.bottom, -4)
    }
}

/// Carte de statut en bas de la carte : état, coordonnées, arrêter.
struct GPSStatusCard: View {
    @EnvironmentObject private var model: GPSModel
    @ObservedObject private var network = NetworkMonitor.shared
    @AppStorage(WiFi.trialKey) private var cellularTrial = true
    @ObservedObject private var cellular = CellularConnect.shared
    @State private var copied = false
    @State private var showCellular = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.hasPairing {
                Button { AppModel.shared.openSettings() } label: {
                    Label("Ajoute le fichier d'appairage pour commencer.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.leading)
                }
            } else {
                HStack(spacing: 10) {
                    if model.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(model.isActive ? Color.green : Color.secondary.opacity(0.5)).frame(width: 10, height: 10)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline)
                        Button {
                            UIPasteboard.general.string = String(format: "%.6f, %.6f", model.latitude, model.longitude)
                            Haptics.success()
                            copied = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(String(format: "%.5f, %.5f", model.latitude, model.longitude))
                                    .font(.caption.monospacedDigit())
                                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption2)
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Copier les coordonnées")
                    }
                    Spacer(minLength: 0)
                    if model.isActive {
                        Button("Arrêter", role: .destructive) { Task { await model.stop() } }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .disabled(model.isBusy)
                    } else if !model.isBusy {
                        Button("Démarrer") { Task { await model.apply() } }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .tint(.green)
                    }
                }
                if model.waitingWiFi {
                    Label("Connexion perdue : en attente du Wi‑Fi, la simulation reprendra toute seule.", systemImage: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if !model.isActive && !model.isBusy && !network.wifi && !cellularTrial {
                    Label("Wi‑Fi requis pour démarrer.", systemImage: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if !model.isActive && !model.isBusy {
                    Text("Garde le doigt un instant sur la carte, cherche un lieu, ou colle des coordonnées.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // Sans Wi‑Fi : la connexion en données mobiles (un raccourci coupe la 4G un instant).
            if !network.wifi, !model.isActive {
                HStack(spacing: 8) {
                    Button { model.applyOnCellular() } label: {
                        Label(cellular.isBusy ? String(localized: "Connexion 4G…") : String(localized: "Connexion 4G"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    .disabled(model.isBusy || cellular.isBusy)
                    Button { showCellular = true } label: { Image(systemName: "questionmark.circle") }
                        .buttonStyle(.borderless).controlSize(.small).accessibilityLabel("Comment ça marche")
                }
                if case .failed(let why) = cellular.phase {
                    Label(why, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
        .sheet(isPresented: $showCellular) { NavigationStack { CellularSetupView() } }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy, value: model.isActive)
        .animation(.snappy, value: model.errorMessage)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private var title: String {
        if model.isBusy { return model.isActive ? String(localized: "Déplacement…") : String(localized: "Connexion…") }
        return model.isActive ? String(localized: "Position simulée") : String(localized: "Vraie position")
    }
}

struct RoundButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(Circle())
        .accessibilityLabel(label)
    }
}

/// Avant iOS 26, la barre d'onglets devient transparente au-dessus d'une carte : on garde son
/// fond flouté. Sur iOS 26 et plus, elle est déjà en verre.
struct DockBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.toolbarBackground(.regularMaterial, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
        }
    }
}

/// Retours haptiques : un « toc » quand le pin se pose, puis réussite ou erreur.
@MainActor
enum Haptics {
    private static let impact = UIImpactFeedbackGenerator(style: .heavy)
    private static let notify = UINotificationFeedbackGenerator()

    static func prepare() { impact.prepare(); notify.prepare() }
    static func drop() { impact.impactOccurred(intensity: 1) }
    static func success() { notify.notificationOccurred(.success) }
    static func error() { notify.notificationOccurred(.error) }
}

extension View {
    /// Liquid Glass sur iOS 26 et plus, verre dépoli avant.
    @ViewBuilder func glass<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        }
    }
}

// MARK: - Réglages

struct GPSSettingsView: View {
    @EnvironmentObject private var model: GPSModel
    @EnvironmentObject private var sideload: AppModel
    @AppStorage("realistic") private var realistic = true
    @State private var importing = false
    @State private var imported: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Latitude") {
                        TextField("Latitude", value: $model.latitude, format: .number.precision(.fractionLength(6)))
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Longitude") {
                        TextField("Longitude", value: $model.longitude, format: .number.precision(.fractionLength(6)))
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    Button(model.isActive ? "Déplacer ici" : "Démarrer ici") { Task { await model.apply() } }
                        .disabled(model.isBusy)
                    if model.isActive {
                        Button("Arrêter (vraie position)", role: .destructive) { Task { await model.stop() } }
                            .disabled(model.isBusy)
                    }
                } header: {
                    Text("Coordonnées précises")
                } footer: {
                    Text("Garde Solo ouvert ou en arrière-plan : si l'app est fermée, iOS rétablit la vraie position.")
                }
                Section {
                    Toggle("VPN intégré (sans Clash Mi)", isOn: Binding(get: { LoopbackVPN.shared.enabled }, set: { LoopbackVPN.shared.enabled = $0 }))
                    NavigationLink { CellularSetupView() } label: { Label("Connexion en 4G (sans Wi‑Fi)", systemImage: "antenna.radiowaves.left.and.right") }
                } header: {
                    Text("Connexion")
                } footer: {
                    Text("Le VPN intégré ouvre le tunnel sans app VPN séparée (il lui faut le droit réseau à la signature, sinon Solo garde Clash Mi). La connexion 4G utilise un raccourci pour couper un instant les données mobiles.")
                }
                Section {
                    Toggle("Mouvement réaliste", isOn: $realistic)
                } header: {
                    Text("Trajets et joystick")
                } footer: {
                    Text("La vitesse varie un peu, ralentit dans les virages et avant l'arrivée, et la position tremble de quelques mètres, comme un vrai GPS.")
                }
                if let old = sideload.oldGPSLocal {
                    Section {
                        Button {
                            Task {
                                importing = true
                                imported = await sideload.importGPSLocalPlaces(from: old)
                                importing = false
                            }
                        } label: {
                            HStack {
                                Label("Reprendre mes lieux de GPS Local", systemImage: "square.and.arrow.down")
                                if importing { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(importing || sideload.isBusy)
                    } footer: {
                        Text("Copie tes favoris et tes positions récentes depuis l'ancienne app GPS Local. Ensuite, tu peux la supprimer : ça libère une place sur les 3 du compte gratuit.")
                    }
                }
                Section {
                    ShortcutsLink()
                } header: {
                    Text("Siri")
                } footer: {
                    Text("« Va à Maison avec Solo » (un de tes favoris) ou « Arrête la simulation avec Solo ».")
                }
                Section {
                    Button { NetworkMonitor.openAppSettings() } label: { Label("Autorisations (réseau local, position)", systemImage: "lock.shield") }
                    NavigationLink { GPSLogView() } label: { Label("Journal du GPS", systemImage: "text.alignleft") }
                    Button { AppModel.shared.openSettings() } label: { Label("Réglages de Solo", systemImage: "gearshape") }
                } header: {
                    Text("Diagnostic")
                }
            }
            .navigationTitle("Réglages")
            .homeButton()
            .onDisappear { model.save() }
            .alert("GPS Local", isPresented: Binding(get: { imported != nil }, set: { if !$0 { imported = nil } })) {
                Button("OK") { imported = nil }
            } message: { Text(imported ?? "") }
        }
    }
}

struct GPSLogView: View {
    @EnvironmentObject private var model: GPSModel
    @State private var confirmClear = false

    var body: some View {
        List {
            if model.log.isEmpty {
                Text("Rien pour l'instant.").foregroundStyle(.secondary)
            }
            ForEach(Array(model.log.enumerated().reversed()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption.monospaced())
                    .foregroundStyle(line.contains("Erreur") || line.hasPrefix("→") || line.contains("  →") ? .red : .primary)
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("Journal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ShareLink(item: GPSJournal.shared.url)
            Button("Effacer", systemImage: "trash", role: .destructive) { confirmClear = true }
        }
        .confirmationDialog("Effacer le journal ?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Effacer", role: .destructive) { model.clearLog() }
        }
    }
}

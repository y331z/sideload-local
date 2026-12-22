import SwiftUI
import MapKit
import UniformTypeIdentifiers

extension GeoPoint {
    init(_ c: CLLocationCoordinate2D) { self.init(latitude: c.latitude, longitude: c.longitude) }
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

extension UTType {
    static let gpx = UTType(importedAs: "com.topografix.gpx", conformingTo: .xml)
}

/// Façon de se déplacer : vitesse habituelle et chemins suivis.
enum TravelMode: String, CaseIterable, Identifiable {
    case walk, bike, car
    var id: String { rawValue }

    var name: String {
        switch self {
        case .walk: return String(localized: "À pied")
        case .bike: return String(localized: "Vélo")
        case .car: return String(localized: "Voiture")
        }
    }
    var symbol: String {
        switch self {
        case .walk: return "figure.walk"
        case .bike: return "bicycle"
        case .car: return "car.fill"
        }
    }
    /// km/h
    var usualSpeed: Double {
        switch self {
        case .walk: return 5
        case .bike: return 18
        case .car: return 50
        }
    }
    var speeds: ClosedRange<Double> {
        switch self {
        case .walk: return 1...15
        case .bike: return 5...45
        case .car: return 10...130
        }
    }
    /// Plans n'a pas de trajet vélo sur toutes les versions d'iOS : le vélo suit les chemins piétons.
    var transport: MKDirectionsTransportType { self == .car ? .automobile : .walking }
}

extension LoopMode {
    var name: String {
        switch self {
        case .once: return String(localized: "Une fois")
        case .loop: return String(localized: "En boucle")
        case .backAndForth: return String(localized: "Aller-retour")
        }
    }
}

/// Fichier GPX à partager.
struct GPXFile: Transferable {
    let name: String
    let points: [GeoPoint]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .gpx) { file in Data(GPX.write(name: file.name, points: file.points).utf8) }
            .suggestedFileName("Trajet Solo.gpx")
    }
}

/// Tout ce qui fait bouger la position : trajets et joystick.
@MainActor
final class Movement: ObservableObject {
    // Préparation du trajet
    @Published private(set) var planning = false
    @Published private(set) var stops: [GeoPoint] = []
    @Published private(set) var track: GPX.Track?
    @Published private(set) var path: RoutePath?
    @Published private(set) var computing = false
    @Published private(set) var notice: String?
    @Published var mode: TravelMode { didSet { guard mode != oldValue else { return }; UserDefaults.standard.set(mode.rawValue, forKey: "travelMode"); speed = mode.usualSpeed; if planning, track == nil { compute() } } }
    @Published var loop: LoopMode = .once { didSet { if loop != oldValue, planning { compute() } } }
    /// km/h
    @Published var speed: Double

    // Déplacement en cours
    @Published private(set) var runner: RouteRunner?
    @Published private(set) var paused = false
    @Published private(set) var joystick = false
    /// Joystick : x vers l'est, y vers le nord, longueur 1 au plus.
    var stick = CGVector.zero

    private weak var model: GPSModel?
    private var task: Task<Void, Never>?
    private var computeTask: Task<Void, Never>?
    private var motion = RealisticMotion()

    init(model: GPSModel) {
        let saved = UserDefaults.standard.string(forKey: "travelMode").flatMap(TravelMode.init(rawValue:)) ?? .walk
        mode = saved
        speed = saved.usualSpeed
        self.model = model
    }

    static var realistic: Bool { UserDefaults.standard.object(forKey: "realistic") as? Bool ?? true }
    var isMoving: Bool { runner != nil || joystick }

    // MARK: Préparer un trajet

    func plan() {
        guard let model else { return }
        stop()
        planning = true
        track = nil
        path = nil
        notice = nil
        stops = [GeoPoint(model.coordinate)]
    }

    func cancelPlan() {
        computeTask?.cancel()
        planning = false
        computing = false
        stops = []
        track = nil
        path = nil
        notice = nil
    }

    func addStop(_ c: CLLocationCoordinate2D) {
        guard planning else { return }
        if track != nil {
            // Un point ajouté à la main remplace le fichier importé.
            track = nil
            stops = model.map { [GeoPoint($0.coordinate)] } ?? []
        }
        stops.append(GeoPoint(c))
        compute()
    }

    func removeLastStop() {
        if track != nil { plan(); return }
        guard stops.count > 1 else { return }
        stops.removeLast()
        compute()
    }

    func importGPX(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let read = GPX.parse(data) else {
            notice = String(localized: "Ce fichier GPX est illisible ou ne contient pas de trajet.")
            return
        }
        if !planning { plan() }
        track = GPX.Track(name: read.name.isEmpty ? url.deletingPathExtension().lastPathComponent : read.name, points: read.points)
        stops = []
        model?.append("GPX importé : \(read.points.count) points.")
        compute()
    }

    /// Calcule le parcours : le fichier GPX tel quel, ou les routes entre les étapes.
    private func compute() {
        computeTask?.cancel()
        notice = nil
        computing = false
        if let track {
            path = RoutePath(track.points, closed: loop == .loop)
            if path == nil { notice = String(localized: "Ce trajet est trop court.") }
            return
        }
        guard stops.count >= 2, let first = stops.first else { path = nil; return }
        let targets = loop == .loop ? stops + [first] : stops
        let transport = mode.transport
        computing = true
        computeTask = Task {
            var points: [GeoPoint] = []
            var straight = 0
            for i in 1..<targets.count {
                let leg = await Self.road(from: targets[i - 1], to: targets[i], transport)
                guard !Task.isCancelled else { return }
                if let leg { points += leg } else { points += [targets[i - 1], targets[i]]; straight += 1 }
            }
            path = RoutePath(points)
            computing = false
            if path == nil {
                notice = String(localized: "Ce trajet est trop court.")
            } else if straight > 0 {
                notice = straight == targets.count - 1
                    ? String(localized: "Aucune route trouvée sur ce trajet : ligne droite à la place.")
                    : String(localized: "Aucune route trouvée sur une partie du trajet : ligne droite à la place.")
            }
        }
    }

    private static func road(from: GeoPoint, to: GeoPoint, _ transport: MKDirectionsTransportType) async -> [GeoPoint]? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.coordinate))
        request.transportType = transport
        guard let line = try? await MKDirections(request: request).calculate().routes.first?.polyline, line.pointCount >= 2 else { return nil }
        var list = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: line.pointCount)
        line.getCoordinates(&list, range: NSRange(location: 0, length: line.pointCount))
        return list.map { GeoPoint($0) }
    }

    // MARK: Démarrer, mettre en pause, arrêter

    func startTrip() async {
        guard let model, let path, !model.isBusy else { return }
        await model.moveTo(path.points[0].coordinate)
        guard model.isActive, model.errorMessage == nil else { return }
        let label = "\(mode.name.lowercased()), \(Int(speed)) km/h, \(Self.length(path.length))"
        cancelPlan()
        runner = RouteRunner(path: path, mode: loop)
        paused = false
        motion = RealisticMotion()
        model.append("Trajet démarré (\(label)).")
        run()
    }

    func togglePause() {
        guard runner != nil else { return }
        paused.toggle()
        motion.halt()
        model?.append(paused ? "Trajet en pause." : "Trajet repris.")
    }

    func showJoystick() async {
        guard let model, !model.isBusy else { return }
        stop()
        cancelPlan()
        if !model.isActive {
            await model.apply()
            guard model.isActive else { return }
        }
        stick = .zero
        motion = RealisticMotion()
        joystick = true
        run()
    }

    /// Arrête le mouvement ; la position reste là où elle est.
    func stop() {
        task?.cancel()
        task = nil
        guard isMoving else { return }
        if runner != nil { model?.append("Trajet arrêté.") }
        runner = nil
        joystick = false
        paused = false
        stick = .zero
        model?.save()
    }

    /// Une position par seconde.
    private func run() {
        task?.cancel()
        let start = model.map { GeoPoint($0.coordinate) } ?? GeoPoint(latitude: 0, longitude: 0)
        task = Task { [weak self] in
            var base = start
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let model = self.model, !Task.isCancelled else { return }
                guard model.isActive else { self.stop(); return }
                // Après une pause imposée par iOS, on ne saute pas des centaines de mètres.
                let dt = min(3, Date().timeIntervalSince(last))
                last = Date()
                // Connexion perdue : le trajet attend, puis reprend où il en était.
                guard !self.paused, !model.waitingWiFi, !model.isBusy else { continue }
                let realistic = Self.realistic
                let target = self.speed / 3.6
                if var runner = self.runner {
                    let meters = realistic
                        ? self.motion.speed(target: target, turn: runner.turn(ahead: max(10, target * 2)), remaining: runner.mode == .once ? runner.remaining : .infinity, dt: dt) * dt
                        : target * dt
                    runner.advance(meters)
                    self.runner = runner
                    base = runner.position
                } else {
                    let size = min(1, hypot(self.stick.dx, self.stick.dy))
                    guard size > 0.08 else { self.motion.halt(); continue }
                    let speed = realistic ? self.motion.speed(target: target * size, turn: 0, remaining: .infinity, dt: dt) : target * size
                    let angle = atan2(self.stick.dx, self.stick.dy) * 180 / .pi
                    base = base.moved(bearing: angle, meters: speed * dt)
                }
                let finished = self.runner?.finished ?? false
                let sent = await model.push((realistic && !finished ? self.motion.jitter(base) : base).coordinate)
                guard !Task.isCancelled else { return }
                if finished, sent {
                    self.runner = nil
                    self.task = nil
                    model.save()
                    model.append("Trajet terminé.")
                    Haptics.success()
                    return
                }
                if !sent {
                    try? await Task.sleep(for: .seconds(5))
                    last = Date()
                }
            }
        }
    }

    // MARK: Textes

    static func length(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }

    /// Durée pour faire `meters` à la vitesse choisie.
    func duration(_ meters: Double) -> String {
        let minutes = Int((meters / max(0.1, speed / 3.6) / 60).rounded(.up))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(String(format: "%02d", minutes % 60))"
    }
}

// MARK: - Panneaux du bas

/// Choix à pied / vélo / voiture et vitesse.
struct SpeedPicker: View {
    @ObservedObject var movement: Movement
    /// Pendant un trajet, changer de mode ne recalcule pas la route : seule la vitesse change.
    var showsMode = true

    var body: some View {
        VStack(spacing: 8) {
            if showsMode {
                Picker("Déplacement", selection: $movement.mode) {
                    ForEach(TravelMode.allCases) { Image(systemName: $0.symbol).accessibilityLabel($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            HStack(spacing: 10) {
                Slider(value: $movement.speed, in: movement.mode.speeds, step: 1).accessibilityLabel("Vitesse")
                Text("\(Int(movement.speed)) km/h").font(.subheadline.monospacedDigit()).frame(width: 74, alignment: .trailing)
            }
        }
    }
}

/// Préparation d'un trajet.
struct PlanPanel: View {
    @EnvironmentObject private var model: GPSModel
    @ObservedObject var movement: Movement
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(movement.track?.name ?? String(localized: "Nouveau trajet")).font(.headline).lineLimit(1)
                Spacer()
                if movement.stops.count > 1 || movement.track != nil {
                    Button { movement.removeLastStop() } label: { Image(systemName: "arrow.uturn.backward") }.accessibilityLabel("Retirer la dernière étape")
                }
                Button { movement.cancelPlan() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Fermer")
            }
            if movement.path == nil && !movement.computing {
                Text("Garde le doigt sur la carte (ou cherche un lieu) pour choisir l'arrivée. Tu peux ajouter plusieurs étapes.")
                    .font(.caption).foregroundStyle(.secondary)
                Button { importing = true } label: { Label("Importer un fichier GPX", systemImage: "square.and.arrow.down") }.font(.subheadline)
            } else {
                SpeedPicker(movement: movement)
                Picker("Répétition", selection: $movement.loop) {
                    ForEach(LoopMode.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    if movement.computing {
                        ProgressView().controlSize(.small)
                        Text("Calcul du trajet…").font(.subheadline).foregroundStyle(.secondary)
                    } else if let path = movement.path {
                        Text("\(Movement.length(path.length)) · \(movement.duration(path.length))").font(.subheadline.monospacedDigit())
                        ShareLink(item: GPXFile(name: movement.track?.name ?? "Trajet Solo", points: path.points),
                                  preview: SharePreview("Trajet Solo.gpx")) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Exporter en GPX")
                    }
                    Spacer()
                    Button("Partir") { Task { await movement.startTrip() } }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.green)
                        .disabled(movement.path == nil || movement.computing || model.isBusy)
                }
            }
            if let notice = movement.notice { Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(.orange) }
            PanelError()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.gpx, .xml]) { result in
            if case let .success(url) = result { movement.importGPX(url) }
        }
    }
}

/// Trajet en cours.
struct TripPanel: View {
    @ObservedObject var movement: Movement
    let runner: RouteRunner

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: movement.mode.symbol).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(movement.paused ? "Trajet en pause" : "Trajet en cours").font(.headline)
                    Text("Reste \(Movement.length(runner.remaining)) · \(movement.duration(runner.remaining))\(runner.mode == .once ? "" : " · \(runner.mode.name.lowercased())")")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { movement.togglePause() } label: { Image(systemName: movement.paused ? "play.fill" : "pause.fill").frame(width: 20, height: 20) }
                    .buttonStyle(.bordered).buttonBorderShape(.circle).accessibilityLabel(movement.paused ? "Reprendre" : "Pause")
                Button(role: .destructive) { movement.stop() } label: { Image(systemName: "stop.fill").frame(width: 20, height: 20) }
                    .buttonStyle(.bordered).buttonBorderShape(.circle).accessibilityLabel("Arrêter le trajet")
            }
            ProgressView(value: min(1, max(0, runner.fraction))).tint(.green)
            SpeedPicker(movement: movement, showsMode: false)
            PanelError()
        }
    }
}

/// Joystick : on pousse dans la direction voulue, la position suit.
struct JoystickPanel: View {
    @ObservedObject var movement: Movement
    /// Rotation de la carte, pour que « haut » reste le haut de l'écran.
    let heading: Double

    var body: some View {
        HStack(spacing: 18) {
            Stick { x, y in
                let t = heading * .pi / 180
                movement.stick = CGVector(dx: x * cos(t) + y * sin(t), dy: y * cos(t) - x * sin(t))
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Joystick").font(.headline)
                    Spacer()
                    Button { movement.stop() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Fermer le joystick")
                }
                SpeedPicker(movement: movement)
                PanelError()
            }
        }
    }
}

private struct Stick: View {
    /// x vers la droite, y vers le haut, entre -1 et 1.
    let moved: (Double, Double) -> Void
    @State private var offset = CGSize.zero
    private let radius = 44.0

    var body: some View {
        ZStack {
            Circle().fill(Color.primary.opacity(0.08))
            Circle().stroke(Color.primary.opacity(0.15))
            Circle().fill(Color.accentColor).frame(width: 46, height: 46).shadow(radius: 3, y: 1).offset(offset)
        }
        .frame(width: 124, height: 124)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let size = max(1, hypot(value.translation.width, value.translation.height) / radius)
                    offset = CGSize(width: value.translation.width / size, height: value.translation.height / size)
                    moved(offset.width / radius, -offset.height / radius)
                }
                .onEnded { _ in
                    withAnimation(.spring(duration: 0.25)) { offset = .zero }
                    moved(0, 0)
                }
        )
        .onDisappear { moved(0, 0) }
        .accessibilityLabel("Joystick")
    }
}

/// Erreur ou attente du Wi‑Fi, dans tous les panneaux.
struct PanelError: View {
    @EnvironmentObject private var model: GPSModel

    var body: some View {
        if model.waitingWiFi {
            Label("Connexion perdue : en attente du Wi‑Fi, la simulation reprendra toute seule.", systemImage: "wifi.exclamationmark")
                .font(.caption).foregroundStyle(.orange)
        } else if let error = model.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
    }
}

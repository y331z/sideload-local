import Foundation
import CoreLocation

/// Module GPS : position simulée de l'iPhone, favoris et récents.
@MainActor
final class GPSModel: ObservableObject {
    /// Partagé avec les raccourcis Siri.
    static let shared = GPSModel()
    private(set) lazy var movement = Movement(model: self)

    @Published var latitude: Double = UserDefaults.standard.object(forKey: "lat") as? Double ?? 48.8584
    @Published var longitude: Double = UserDefaults.standard.object(forKey: "lon") as? Double ?? 2.2945
    @Published private(set) var hasPairing = PairingStore.load() != nil
    @Published private(set) var isActive = false
    @Published private(set) var isBusy = false
    @Published private(set) var log: [String] = GPSJournal.shared.tail(200)
    /// Dernière erreur, avec le conseil qui va avec (carte de statut). Effacée au prochain succès.
    @Published private(set) var errorMessage: String?
    /// Lieux favoris (nommés) et positions récentes.
    @Published private(set) var favorites: [Place] = PlaceStore.load("favorites")
    @Published private(set) var history: [Place] = PlaceStore.load("history")
    /// Simulation en cours mais connexion perdue sans Wi‑Fi : elle reprend au retour du Wi‑Fi.
    @Published private(set) var waitingWiFi = false
    private var wifiObserver: NSObjectProtocol?

    init() {
        // Le Wi‑Fi revient : on relance une simulation coupée.
        _ = NetworkMonitor.shared
        wifiObserver = NotificationCenter.default.addObserver(forName: .wifiCameBack, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive, self.waitingWiFi else { return }
                self.append("Wi‑Fi revenu : reprise de la simulation…")
                await self.refreshNow()
            }
        }
        append("──── démarrage (Solo \(AppModel.currentVersion)) ────")
    }

    // MARK: - Favoris et récents

    func addFavorite(name: String, at c: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = Place(name: trimmed.isEmpty ? String(format: "%.5f, %.5f", c.latitude, c.longitude) : trimmed,
                          latitude: c.latitude, longitude: c.longitude)
        favorites.removeAll { $0.distance(to: c) < 15 }
        favorites.insert(place, at: 0)
        PlaceStore.save(favorites, "favorites")
        append("Favori ajouté : \(place.name)")
        SoloShortcuts.updateAppShortcutParameters()
    }

    func removeFavorites(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        PlaceStore.save(favorites, "favorites")
        SoloShortcuts.updateAppShortcutParameters()
    }

    func moveFavorites(from source: IndexSet, to destination: Int) {
        favorites.move(fromOffsets: source, toOffset: destination)
        PlaceStore.save(favorites, "favorites")
    }

    func clearHistory() {
        history = []
        PlaceStore.save(history, "history")
    }

    /// Garde la position dans les récents (15 au plus, sans doublon à moins de 30 m), avec un nom lisible.
    private func remember(_ c: CLLocationCoordinate2D) {
        history.removeAll { $0.distance(to: c) < 30 }
        let place = Place(name: String(format: "%.5f, %.5f", c.latitude, c.longitude), latitude: c.latitude, longitude: c.longitude)
        history.insert(place, at: 0)
        if history.count > 15 { history.removeLast(history.count - 15) }
        PlaceStore.save(history, "history")
        let id = place.id
        Task {
            let name = await PlaceNamer.name(for: c)
            guard let i = history.firstIndex(where: { $0.id == id }) else { return }
            history[i].name = name
            PlaceStore.save(history, "history")
        }
    }

    private let simulator = LocationSimulator()
    private let keepAlive = KeepAlive()
    private var refreshTask: Task<Void, Never>?
    /// Appairage gardé en mémoire le temps de la simulation : iPhone verrouillé, iOS
    /// interdit de lire le fichier (protection complète) et la reconnexion échouait.
    private var activePairing: Data?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func append(_ line: String) {
        let stamped = GPSJournal.stamp(line)
        log.append(stamped)
        if log.count > 200 { log.removeFirst(log.count - 200) }
        GPSJournal.shared.append(stamped)
    }

    func clearLog() {
        GPSJournal.shared.clear()
        log = []
        append("Journal effacé.")
    }

    /// Passage au premier plan ou en arrière-plan : utile pour comprendre une coupure.
    func appMoved(toForeground: Bool) {
        if isActive { append(toForeground ? "App au premier plan." : "App en arrière-plan, simulation active.") }
    }

    /// Le fichier d'appairage, commun à tous les modules, vient de changer.
    func pairingChanged() {
        let pairing = PairingStore.load()
        hasPairing = pairing != nil
        if isActive, let pairing { activePairing = pairing }
    }

    /// Lieux repris de l'ancienne app GPS Local. Retourne le nombre de favoris ajoutés.
    func merge(favorites old: [Place], history recent: [Place]) -> Int {
        let new = old.filter { place in !favorites.contains { $0.distance(to: place.coordinate) < 15 } }
        favorites += new
        history = Array((history + recent.filter { place in !history.contains { $0.distance(to: place.coordinate) < 30 } }).prefix(15))
        PlaceStore.save(favorites, "favorites")
        PlaceStore.save(history, "history")
        SoloShortcuts.updateAppShortcutParameters()
        return new.count
    }

    /// Pose le pin à cet endroit et y met la position (appui long, recherche).
    func moveTo(_ c: CLLocationCoordinate2D) async {
        guard !isBusy else { return }
        movement.stop()
        latitude = c.latitude
        longitude = c.longitude
        await apply()
    }

    /// Petit déplacement d'un trajet ou du joystick : pas de journal ni d'ajout aux récents.
    func push(_ c: CLLocationCoordinate2D) async -> Bool {
        guard isActive, !isBusy, !waitingWiFi else { return false }
        latitude = c.latitude
        longitude = c.longitude
        do {
            try await simulator.update(latitude: c.latitude, longitude: c.longitude)
            return true
        } catch {
            await refreshNow() // reconnecte et remet cette position
            return errorMessage == nil && !waitingWiFi
        }
    }

    /// Attend la fin d'une connexion en cours (30 s au plus).
    func waitUntilFree() async {
        for _ in 0..<60 where isBusy { try? await Task.sleep(for: .milliseconds(500)) }
    }

    /// Démarre la simulation, ou déplace la position si elle tourne déjà.
    func apply() async {
        guard !isBusy else { return }
        movement.stop()
        guard CLLocationCoordinate2DIsValid(coordinate) else { append("Coordonnées invalides."); return }
        guard let pairing = PairingStore.load() else {
            append("Ajoute d'abord le fichier d'appairage (Réglages).")
            errorMessage = String(localized: "Ajoute le fichier d'appairage pour commencer.")
            return
        }
        isBusy = true
        defer { isBusy = false }
        save()

        do {
            if isActive {
                do {
                    try await simulator.update(latitude: latitude, longitude: longitude)
                    append(String(format: "Position déplacée : %.6f, %.6f", latitude, longitude))
                    errorMessage = nil
                    remember(coordinate)
                    return
                } catch {
                    append("Connexion perdue (\(error.localizedDescription)), reconnexion…") // puis on repart de zéro ci-dessous
                }
            }
            // Sans Wi‑Fi ni VPN externe, on tente le VPN loopback intégré (pas besoin de Clash Mi).
            if !NetworkMonitor.shared.wifi, !NetworkMonitor.hasVPN() { await LoopbackVPN.shared.connect() }
            guard WiFi.canUseTunnel || LoopbackVPN.shared.isOn else {
                append("Erreur : " + WiFi.required)
                errorMessage = String(localized: "Wi‑Fi requis pour parler à l'iPhone. Connecte-toi à un réseau Wi‑Fi, puis réessaie.")
                AppModel.shared.wifiPrompt = WiFiPrompt(queued: nil)
                return
            }
            try await connectAndStart(pairing)
            waitingWiFi = false
            isActive = true
            activePairing = pairing
            keepAlive.start()
            if keepAlive.isDenied {
                append("→ Localisation refusée pour Solo : en arrière-plan, iOS fermera l'app et rétablira la vraie position. Autorise-la dans Réglages › Solo › Position.")
            }
            startRefresh()
            errorMessage = nil
            remember(coordinate)
            append(String(format: "Position simulée : %.6f, %.6f", latitude, longitude))
        } catch {
            await simulator.disconnect()
            report(error)
        }
    }

    /// Connexion en données mobiles (sans Wi‑Fi) : un raccourci coupe la 4G le temps d'ouvrir le tunnel.
    func applyOnCellular() {
        guard !isBusy, !CellularConnect.shared.isBusy else { return }
        guard CLLocationCoordinate2DIsValid(coordinate) else { append("Coordonnées invalides."); return }
        guard let pairing = PairingStore.load() else {
            errorMessage = String(localized: "Ajoute le fichier d'appairage pour commencer."); return
        }
        save()
        append("Connexion 4G : lancement du raccourci…")
        CellularConnect.shared.begin { [weak self] in
            guard let self else { return false }
            self.isBusy = true
            defer { self.isBusy = false }
            // Le VPN loopback doit tenir pendant que la 4G est coupée.
            _ = await LoopbackVPN.shared.connect()
            do {
                try await self.connectAndStart(pairing)
                self.waitingWiFi = false
                self.isActive = true
                self.activePairing = pairing
                self.keepAlive.start()
                self.startRefresh()
                self.errorMessage = nil
                self.remember(self.coordinate)
                self.append(String(format: "Position simulée (4G) : %.6f, %.6f", self.latitude, self.longitude))
                return true
            } catch {
                await self.simulator.disconnect()
                self.report(error)
                return false
            }
        }
    }

    /// Tunnel, image développeur (remontée si l'iPhone a redémarré), puis simulation.
    /// Si le port connu ne répond plus, essaie ceux annoncés par Bonjour et retient le bon.
    private func connectAndStart(_ pairing: Data) async throws {
        append("Connexion à l'iPhone…")
        let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "rpPort")) ?? 0
        let known = saved != 0 ? saved : PairingStore.defaultPort(pairing)
        do {
            try await start(pairing, port: known)
        } catch let first as EngineError where first.message.contains("Tunnel Remote Pairing") {
            for port in await RemotePairingDiscovery.ports() where port != known {
                append("Essai du port \(port)…")
                if (try? await start(pairing, port: port)) != nil {
                    UserDefaults.standard.set(Int(port), forKey: "rpPort")
                    return
                }
            }
            throw first
        }
    }

    private func start(_ pairing: Data, port: UInt16) async throws {
        let ip = AppModel.shared.deviceIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = { try await self.simulator.start(pairing: pairing, ip: ip, port: port, imageDirectory: DeveloperImage.directory,
                                                    latitude: self.latitude, longitude: self.longitude) }
        do {
            try await open()
        } catch let error as EngineError where error.message == "IMAGE" {
            append("Téléchargement de l'image développeur d'Apple…")
            try await DeveloperImage.download()
            try await open()
        }
    }

    private func report(_ error: Error) {
        let text = error.localizedDescription
        append("Erreur : \(text)")
        append(NetworkMonitor.shared.diagnostic)
        let hint: String?
        if text.contains("PermissionDenied") || text.contains("not permitted") {
            hint = String(localized: "Autorise Solo dans Réglages › Confidentialité et sécurité › Réseau local, puis réessaie.")
        } else if text.contains("adresse IP invalide") || text.contains("introuvable") {
            hint = String(localized: "Dans les réglages de Solo, mets l'adresse du tunnel : 10.7.0.1.")
        } else if ["timedout", "timed out", "unreachable", "refused", "reset", "broken pipe", "not connected"].contains(where: { text.lowercased().contains($0) }) {
            hint = String(localized: "Vérifie que ton VPN (Clash Mi ou LocalDevVPN) est allumé, avec l'adresse 10.7.0.1. S'il l'est, coupe-le et rallume-le, puis réessaie.")
        } else if text.contains("Tunnel Remote Pairing") || text.contains("Vérification de l'appairage") {
            hint = String(localized: "Connexion à l'iPhone impossible. Coupe et rallume ton VPN, puis réessaie. Seulement si ça continue (après une réinitialisation de l'iPhone par exemple) : recrée le fichier d'appairage dans les réglages de Solo (iOS 27 ou plus), ou avec gpslocal-pair sur un ordinateur.")
        } else if text.contains("image développeur") || text.contains("Montage") || text.contains("badServerResponse") || text.contains("NSURLErrorDomain") {
            hint = String(localized: "L'image développeur n'a pas pu être téléchargée ou montée : vérifie la connexion Internet et que le Mode développeur est activé.")
        } else {
            hint = nil
        }
        if let hint { append("→ " + hint) }
        errorMessage = hint ?? text
    }

    func stop() async {
        guard !isBusy else { return }
        movement.stop()
        refreshTask?.cancel()
        refreshTask = nil
        isBusy = true
        await simulator.stop()
        keepAlive.stop()
        isActive = false
        waitingWiFi = false
        activePairing = nil
        isBusy = false
        errorMessage = nil
        append("Simulation arrêtée, vraie position rétablie.")
    }

    /// Renvoie la position toutes les 30 s : garde la connexion active et
    /// la rouvre si le tunnel a sauté (VPN coupé, verrouillage…).
    private func startRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let before = Date()
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                let elapsed = Int(Date().timeIntervalSince(before))
                if elapsed > 45 { self.append("App mise en pause par iOS : \(elapsed) s depuis le dernier envoi au lieu de 30.") }
                await self.refreshNow()
            }
        }
    }

    /// Renvoie la position tout de suite et reconnecte si besoin (retour au premier plan, minuterie).
    func refreshNow() async {
        guard isActive, !isBusy else { return }
        do {
            try await simulator.update(latitude: latitude, longitude: longitude)
        } catch {
            // Sans Wi‑Fi ni VPN utilisable, on attend le Wi‑Fi au lieu d'essayer toutes les 30 s.
            guard WiFi.tunnelIsLikely || LoopbackVPN.shared.isOn else {
                if !waitingWiFi { append("Connexion perdue (\(error.localizedDescription)) : en attente du Wi‑Fi.") }
                waitingWiFi = true
                errorMessage = String(localized: "Connexion perdue : en attente du Wi‑Fi, la simulation reprendra toute seule.")
                return
            }
            append("Connexion perdue (\(error.localizedDescription)), reconnexion…")
            guard let pairing = activePairing ?? PairingStore.load() else {
                append("Erreur : fichier d'appairage illisible, pas de reconnexion possible. Nouvel essai dans 30 s.")
                return
            }
            isBusy = true
            defer { isBusy = false }
            do {
                try await connectAndStart(pairing)
                errorMessage = nil
                waitingWiFi = false
                append("Reconnecté.")
            } catch {
                await simulator.disconnect()
                report(error)
                append("Nouvel essai dans 30 s.")
            }
        }
    }

    func save() {
        UserDefaults.standard.set(latitude, forKey: "lat")
        UserDefaults.standard.set(longitude, forKey: "lon")
    }
}

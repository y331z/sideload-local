import AVFoundation
import Network
import SwiftUI
import UIKit

// Création du fichier d'appairage sur l'iPhone lui-même (iOS 27 et plus), sans ordinateur.
// Partie Rust : local_pairing.rs.
//
// L'app s'annonce sur le réseau local comme un ordinateur ; l'utilisateur la choisit dans
// Réglages › Confidentialité et sécurité › Mode développeur, et iOS fait l'échange de clés.

@MainActor
final class OnDevicePairing: ObservableObject {
    enum Phase: Equatable {
        case idle, permission, waiting, done
        case failed(String)
    }

    /// iOS ne sait démarrer un jumelage lui-même qu'à partir de la version 27.
    static var isSupported: Bool {
        if #available(iOS 27.0, *) { return true }
        return false
    }

    /// Temps laissé pour aller dans Réglages et accepter.
    private static let timeout: UInt32 = 300

    @Published private(set) var phase: Phase = .idle

    /// Code à taper dans Réglages, quand iOS le demande.
    @Published private(set) var code: String?

    private var host: OpaquePointer?
    private var codeWatch: Task<Void, Never>?
    private var attempt = UUID()
    private var advertiser: BonjourAdvertiser?
    private var probe: LocalNetworkProbe?
    private let silence = SilentAudio()

    var isRunning: Bool { phase == .permission || phase == .waiting }

    /// `name` est affiché par iOS (« Jumeler avec … ») ; `save` enregistre le plist obtenu.
    func start(name: String, save: @escaping (Data) throws -> Void) {
        guard !isRunning, host == nil else { return }
        let id = UUID()
        attempt = id
        phase = .permission
        let probe = LocalNetworkProbe()
        self.probe = probe
        probe.start { [weak self] allowed in
            guard let self, self.attempt == id, self.phase == .permission else { return }
            self.probe = nil
            if allowed {
                self.listen(name: name, id: id, save: save)
            } else {
                self.phase = .failed("Autorise l'accès au réseau local pour cette app dans Réglages, puis réessaie.")
            }
        }
    }

    func cancel() {
        attempt = UUID()
        probe?.cancel()
        probe = nil
        if let host { lp_host_cancel(host) } // libéré à la fin de lp_host_accept
        stopServices()
        phase = .idle
    }

    private func listen(name: String, id: UUID, save: @escaping (Data) throws -> Void) {
        var out: UnsafeMutablePointer<CChar>?
        let created = lp_host_new(name, &out)
        let text = Self.take(out) ?? ""
        guard let created else {
            phase = .failed(text)
            return
        }
        // « port », « identifiant », puis « clé\tvaleur ».
        let lines = text.components(separatedBy: "\n")
        guard lines.count > 2, let port = Int32(lines[0]) else {
            lp_host_free(created)
            phase = .failed("Annonce réseau illisible.")
            return
        }
        var txt: [String: Data] = [:]
        for line in lines.dropFirst(2) {
            let pair = line.split(separator: "\t", maxSplits: 1)
            if pair.count == 2 { txt[String(pair[0])] = Data(pair[1].utf8) }
        }
        host = created
        phase = .waiting
        silence.start() // sans ça, iOS suspend l'app dès qu'on passe dans Réglages
        let advertiser = BonjourAdvertiser(name: lines[1], port: port, txt: txt)
        advertiser.onFailure = { [weak self] code in
            guard let self, self.attempt == id else { return }
            self.cancel()
            self.phase = .failed("iOS a refusé l'annonce sur le réseau local. Vérifie l'autorisation « Réseau local » de l'app. (\(code))")
        }
        self.advertiser = advertiser
        advertiser.start()

        showActivity(name)
        watchCode(created, name: name)
        let timeout = Self.timeout
        DispatchQueue.global(qos: .userInitiated).async {
            var plist: UnsafeMutablePointer<CChar>?
            let error = Self.take(lp_host_accept(created, timeout, &plist))
            let data = Self.take(plist).map { Data($0.utf8) }
            DispatchQueue.main.async {
                self.finish(created, id: id, error: error, data: data, save: save)
            }
        }
    }

    private func finish(_ finished: OpaquePointer, id: UUID, error: String?, data: Data?, save: (Data) throws -> Void) {
        if host == finished { host = nil; codeWatch?.cancel() }
        lp_host_free(finished)
        guard attempt == id else { return } // annulé entre-temps
        stopServices()
        if let data {
            do {
                try save(data)
                phase = .done
            } catch {
                phase = .failed(error.localizedDescription)
            }
        } else {
            phase = .failed(error ?? "Jumelage interrompu.")
        }
    }

    /// Affiche le code dès qu'iOS le demande : l'utilisateur est alors dans Réglages.
    private func watchCode(_ watched: OpaquePointer, name: String) {
        codeWatch?.cancel()
        codeWatch = Task { [weak self] in
            while !Task.isCancelled {
                // `host` est remis à nil avant d'être libéré, sur ce même fil.
                guard let self, self.host == watched else { return }
                let now = Self.take(lp_host_code(watched))
                if now != self.code {
                    self.code = now
                    self.showActivity(name)
                    if let now, !LiveProgress.isAvailable {
                        AppModel.notify(String(localized: "Code : \(now)"), String(localized: "Tape ce code dans Réglages."))
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func showActivity(_ name: String) {
        let step = code == nil ? String(localized: "Réglages › Confidentialité et sécurité › Mode développeur › « \(name) »")
                               : String(localized: "Tape ce code dans Réglages.")
        LiveProgress.show(.init(appName: String(localized: "Relier \(name)"), step: step, progress: 0, count: "", code: code ?? ""))
    }

    private func stopServices() {
        codeWatch?.cancel()
        codeWatch = nil
        code = nil
        LiveProgress.end()
        advertiser?.stop()
        advertiser = nil
        silence.stop()
    }

    nonisolated private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { lp_string_free(pointer) }
        return String(cString: pointer)
    }
}

/// Annonce Bonjour faite par iOS (l'app n'a pas le droit d'envoyer du multicast elle-même).
private final class BonjourAdvertiser: NSObject, NetServiceDelegate {
    private let service: NetService
    var onFailure: ((Int) -> Void)?

    init(name: String, port: Int32, txt: [String: Data]) {
        service = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.", name: name, port: port)
        super.init()
        service.delegate = self
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
    }

    func start() { service.publish() }

    func stop() {
        service.delegate = nil
        service.stop()
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        DispatchQueue.main.async { self.onFailure?(code) }
    }
}

/// Fait apparaître la demande « réseau local » d'iOS et attend la réponse : l'app s'annonce
/// puis se cherche elle-même ; elle ne se trouve que si l'accès est autorisé.
private final class LocalNetworkProbe {
    private static let type = "_pairing-probe._tcp"
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var completion: ((Bool) -> Void)?

    /// À appeler sur le fil principal, où `completion` est aussi appelée (une seule fois).
    func start(completion: @escaping (Bool) -> Void) {
        self.completion = completion
        let name = UUID().uuidString
        guard let listener = try? NWListener(using: .tcp) else { return finish(false) }
        listener.service = NWListener.Service(name: name, type: Self.type)
        listener.newConnectionHandler = { $0.cancel() }
        let browser = NWBrowser(for: .bonjour(type: Self.type, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.contains {
                if case let .service(service, _, _, _) = $0.endpoint { return service == name }
                return false
            }
            if found { self?.finish(true) }
        }
        self.listener = listener
        self.browser = browser
        listener.start(queue: .main)
        browser.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in self?.finish(false) }
    }

    func cancel() {
        completion = nil
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil
    }

    private func finish(_ allowed: Bool) {
        guard let completion else { return }
        cancel()
        completion(allowed)
    }
}

/// Son muet joué pendant le jumelage, pour rester actif pendant qu'on est dans Réglages.
/// Se mélange à la musique en cours, sans la couper.
final class SilentAudio {
    private var player: AVAudioPlayer?

    func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        player = try? AVAudioPlayer(data: Self.wav)
        player?.numberOfLoops = -1
        player?.play()
    }

    func stop() {
        guard player != nil else { return }
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    /// Une seconde de silence (WAV mono, 16 bits, 8 kHz).
    private static let wav: Data = {
        let samples = 16_000
        func le32(_ n: Int) -> [UInt8] { (0..<4).map { UInt8((n >> ($0 * 8)) & 0xFF) } }
        func le16(_ n: Int) -> [UInt8] { (0..<2).map { UInt8((n >> ($0 * 8)) & 0xFF) } }
        var data = Data("RIFF".utf8)
        data.append(contentsOf: le32(36 + samples))
        data.append(Data("WAVEfmt ".utf8))
        data.append(contentsOf: le32(16) + le16(1) + le16(1) + le32(8_000) + le32(16_000) + le16(2) + le16(16))
        data.append(Data("data".utf8))
        data.append(contentsOf: le32(samples))
        data.append(Data(count: samples))
        return data
    }()
}

// MARK: - Écran

struct OnDevicePairingView: View {
    /// Nom de l'app, tel qu'iOS l'affichera.
    let name: String
    /// Un fichier existe déjà : il sera remplacé.
    let replacing: Bool
    let save: (Data) throws -> Void

    @StateObject private var pairing = OnDevicePairing()
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var shared: URL?

    var body: some View {
        Form {
            Section {
                step(1, "Touche « Commencer » et accepte l'accès au réseau local si iOS le demande.")
                step(2, "Ouvre Réglages › Confidentialité et sécurité › Mode développeur.")
                step(3, "Touche « \(name) » dans la liste des ordinateurs à jumeler et tape le code affiché en haut de l'écran.")
                step(4, "Reviens ici : le fichier est enregistré tout seul.")
            } footer: {
                Text("Le Mode développeur doit être activé. Laisse l'app ouverte en arrière-plan pendant l'opération.")
            }
            if !network.wifi {
                Section {
                    Label("Connecte-toi à un réseau Wi‑Fi : sans lui, l'iPhone peut ne pas trouver l'app.", systemImage: "wifi.slash")
                        .foregroundStyle(.orange)
                }
            }
            Section { status }
            if pairing.phase == .done, let shared {
                Section {
                    ShareLink(item: shared) {
                        Label("Partager le fichier", systemImage: "square.and.arrow.up")
                    }
                } footer: {
                    Text("Le même fichier sert au Sideload et au GPS. Il contient une clé privée : garde-le pour toi.")
                }
            }
        }
        .navigationTitle("Relier cet iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: pairing.phase) { _, phase in
            if phase == .done { shared = PairingStore.copyToShare() }
        }
        .onDisappear { if pairing.isRunning { pairing.cancel() } }
    }

    @ViewBuilder private var status: some View {
        switch pairing.phase {
        case .idle:
            Button("Commencer", action: start)
            if replacing {
                Text("Le fichier actuel n'est remplacé que si le jumelage réussit.").font(.caption).foregroundStyle(.secondary)
            }
        case .permission:
            progress("Autorisation du réseau local…")
        case .waiting:
            if let code = pairing.code {
                VStack(spacing: 6) {
                    Text(code).font(.system(size: 44, weight: .bold, design: .rounded)).monospacedDigit().tracking(8)
                        .accessibilityLabel(code.map { String($0) }.joined(separator: " "))
                    Text("Tape ce code dans Réglages.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            } else {
                progress("En attente de l'iPhone…")
            }
            Button("Ouvrir Réglages", action: Self.openSettings)
            Button("Annuler", role: .cancel) { pairing.cancel() }
        case .done:
            Label("Fichier créé et enregistré", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case let .failed(message):
            Label(LocalizedStringKey(message), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Button("Réessayer", action: start)
        }
    }

    private func start() { pairing.start(name: name, save: save) }

    private func progress(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text)
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(number).").bold().foregroundStyle(.tint)
            Text(text)
        }
    }

    /// Ouvre l'app Réglages (ou la page de l'app si iOS refuse le lien direct).
    static func openSettings() {
        let fallback = URL(string: UIApplication.openSettingsURLString)!
        guard let url = URL(string: "App-Prefs:") else {
            UIApplication.shared.open(fallback)
            return
        }
        UIApplication.shared.open(url) { ok in if !ok { UIApplication.shared.open(fallback) } }
    }
}

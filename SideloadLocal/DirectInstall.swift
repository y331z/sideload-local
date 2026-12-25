import SwiftUI
import UIKit
import Security

/// Comment installer : par le VPN, ou par un lien qu'iOS ouvre lui-même (sans VPN, marche en 4G).
enum InstallMethod: String, CaseIterable, Identifiable {
    /// Certificat importé : sans VPN. Compte Apple gratuit : LocalDevVPN.
    case automatic, direct, vpn

    static let key = "installMethod"
    static var current: InstallMethod { InstallMethod(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .automatic }

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .automatic: return "Automatique (conseillé)"
        case .direct: return "Toujours sans VPN"
        case .vpn: return "Toujours avec le VPN"
        }
    }
}

/// D'où vient la fiche de l'app, qu'iOS exige en https.
enum DirectServer: String, CaseIterable, Identifiable {
    /// De l'iPhone, avec le certificat créé par Solo (à installer une fois).
    case local
    /// D'un site externe. L'IPA, elle, reste dans l'iPhone.
    case web

    static let key = "directServer", urlKey = "directServerURL"
    /// nil : pas encore choisi, Solo pose la question à la première installation.
    static var current: DirectServer? { DirectServer(rawValue: UserDefaults.standard.string(forKey: key) ?? "") }
    static var template: String {
        let text = UserDefaults.standard.string(forKey: urlKey) ?? ""
        return text.isEmpty ? DirectLinks.defaultServer : text
    }

    var id: String { rawValue }
}

/// Certificat https de cet iPhone, gardé dans le trousseau.
enum LocalAuthority {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "local.solo.authority", kSecAttrAccount as String: "localhost"]

    static func load() throws -> String {
        var result: CFTypeRef?
        if SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data, let pem = String(data: data, encoding: .utf8) { return pem }
        var out: UnsafeMutablePointer<CChar>?
        if let error = take(sl_web_authority(&out)) { throw EngineError(message: error) }
        guard let pem = take(out) else { throw EngineError(message: "Certificat vide.") }
        SecItemDelete(query as CFDictionary)
        let status = SecItemAdd(query.merging([kSecValueData as String: Data(pem.utf8),
                                               kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw EngineError(message: String(localized: "Le trousseau de l'iPhone a refusé l'enregistrement.")) }
        return pem
    }
}

/// Serveur du cœur Rust, sur 127.0.0.1. S'arrête avec l'objet.
final class LocalServer: @unchecked Sendable {
    private let handle: OpaquePointer?
    /// Début des adresses, au hasard : une autre app ne peut pas les deviner.
    private let base: String
    private let folder = "/" + UUID().uuidString.lowercased() + "/"

    init(authority: String?) throws {
        var web: OpaquePointer?
        var port: UInt16 = 0
        if let error = take(sl_web_start(authority, &web, &port)) { throw EngineError(message: error) }
        handle = web
        base = authority == nil ? "http://127.0.0.1:\(port)" : "https://localhost:\(port)"
    }

    deinit { sl_web_free(handle) }

    @discardableResult
    func serve(_ name: String, type: String, data: Data) -> URL {
        withBytes(data) { sl_web_serve(handle, folder + name, type, $0, $1, nil) }
        return url(name)
    }

    @discardableResult
    func serve(_ name: String, type: String, file: URL) -> URL {
        sl_web_serve(handle, folder + name, type, nil, 0, file.path)
        return url(name)
    }

    func url(_ name: String) -> URL { URL(string: base + folder + name)! }
    /// -1 : jamais demandé ; 0…1 : en cours ; 2 : envoyé jusqu'au bout.
    func progress(_ name: String) -> Double { sl_web_progress(handle, folder + name) }
}

/// Une installation sans VPN : l'IPA est déjà signée, iOS vient la chercher.
@MainActor
final class DirectInstall: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case choose, preparing, trust, waiting, sending(Double), sent, refused, failed(String)
    }
    enum Outcome { case installed, cancelled, useVPN }

    let id = UUID()
    let name: String
    let iconURL: URL?
    /// Signée avec un compte Apple gratuit : iOS refusera sans doute, c'est un essai.
    let isTrial: Bool
    /// App de l'App Store, signée par Apple : le VPN et les certificats de Solo n'y changent rien.
    let fromAppStore: Bool
    private let bundleID: String
    private let version: String
    private let ipa: URL

    @Published private(set) var phase = Phase.preparing
    private var server: LocalServer?
    private var profileServer: LocalServer?
    private var link: URL?
    private var watch: Task<Void, Never>?
    private var answer: CheckedContinuation<Outcome, Never>?
    private let audio = SilentAudio()

    init(name: String, bundleID: String, version: String, ipa: URL, iconURL: URL?, isTrial: Bool, fromAppStore: Bool = false) {
        self.name = name
        self.bundleID = bundleID
        self.version = version.isEmpty ? "1.0" : version
        self.ipa = ipa
        self.iconURL = iconURL
        self.isTrial = isTrial
        self.fromAppStore = fromAppStore
    }

    /// Affiche la fenêtre et attend la réponse : iOS ne dit pas lui-même si l'app est installée.
    func run() async throws -> Outcome {
        // Par-dessus tout ce qui est déjà ouvert (fiche du Store, lien…).
        guard UIApplication.shared.applicationState == .active, let top = Self.topController else {
            throw EngineError(message: String(localized: "Sans VPN, iOS demande une confirmation : ouvre Solo pour installer l'app."))
        }
        let accent = AccentChoice(rawValue: UserDefaults.standard.string(forKey: "accent") ?? "") ?? .violet
        let window = UIHostingController(rootView: DirectInstallView(install: self).tint(accent.color))
        window.isModalInPresentation = true
        top.present(window, animated: true, completion: nil)
        // Solo doit rester actif pendant qu'iOS télécharge, même si on passe à l'écran d'accueil.
        audio.start()
        defer {
            watch?.cancel()
            server = nil
            profileServer = nil
            audio.stop()
            window.dismiss(animated: true, completion: nil)
        }
        return await withCheckedContinuation { continuation in
            answer = continuation
            Task { await prepare() }
        }
    }

    private static var topController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    func finish(_ outcome: Outcome) {
        answer?.resume(returning: outcome)
        answer = nil
    }

    func choose(_ server: DirectServer) {
        UserDefaults.standard.set(server.rawValue, forKey: DirectServer.key)
        Task { await prepare() }
    }

    func refused() {
        watch?.cancel()
        phase = .refused
    }

    func changeServer() {
        watch?.cancel()
        phase = .choose
    }

    func prepare() async {
        watch?.cancel()
        guard let mode = DirectServer.current else { phase = .choose; return }
        phase = .preparing
        do {
            switch mode {
            case .local:
                let authority = try LocalAuthority.load()
                let server = try LocalServer(authority: authority)
                self.server = server
                guard await Self.isTrusted(server) else {
                    phase = .trust
                    return
                }
                launch(server, manifest: localManifest(server))
            case .web:
                let server = try LocalServer(authority: nil)
                self.server = server
                launch(server, manifest: try await externalManifest(server))
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Revient de Réglages : le certificat est-il approuvé maintenant ?
    func checkTrust() async {
        // Serveur neuf : iOS a pu couper l'ancien pendant l'absence.
        guard phase == .trust, let server = try? LocalServer(authority: LocalAuthority.load()),
              await Self.isTrusted(server), phase == .trust else { return }
        self.server = server
        profileServer = nil
        launch(server, manifest: localManifest(server))
    }

    /// Ouvre le profil dans Safari, le seul qui peut le télécharger.
    func openProfile() {
        do {
            guard let certificate = DirectLinks.certificate(pem: try LocalAuthority.load()) else { throw EngineError(message: "Certificat illisible.") }
            let server = try LocalServer(authority: nil)
            profileServer = server
            UIApplication.shared.open(server.serve("Solo.mobileconfig", type: "application/x-apple-aspen-config", data: DirectLinks.profile(certificate: certificate)))
        } catch { fail(error.localizedDescription) }
    }

    /// Affiche (ou réaffiche) la demande d'iOS.
    func ask() {
        guard let link else { return }
        UIApplication.shared.open(link) { [weak self] ok in
            Task { @MainActor in if !ok { self?.fail(String(localized: "iOS a refusé d'ouvrir le lien d'installation.")) } }
        }
    }

    /// Même demande, en passant par Safari : utile si rien ne s'affiche.
    func askInSafari() {
        guard let link else { return }
        do {
            let server = try LocalServer(authority: nil)
            profileServer = server
            let target = link.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
            let title = String(localized: "Installer l'app")
            let page = "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><meta http-equiv=refresh content=\"0;url=\(target)\">"
                + "<body style='font:20px -apple-system;text-align:center;padding:4em 1em'><a href=\"\(target)\">\(title)</a>"
            UIApplication.shared.open(server.serve("installer.html", type: "text/html; charset=utf-8", data: Data(page.utf8)))
        } catch { fail(error.localizedDescription) }
    }

    // MARK: -

    private func localManifest(_ server: LocalServer) -> URL {
        let package = server.serve("app.ipa", type: "application/octet-stream", file: ipa)
        let icon = iconURL.flatMap { try? Data(contentsOf: $0) }.map { server.serve("icone.png", type: "image/png", data: $0) }
        return server.serve("app.plist", type: "application/xml",
                            data: DirectLinks.manifest(bundleID: bundleID, name: name, version: version, ipa: package, icon: icon))
    }

    /// Demande la fiche au site choisi et la vérifie avant de la donner à iOS.
    private func externalManifest(_ server: LocalServer) async throws -> URL {
        let package = server.serve("app.ipa", type: "application/octet-stream", file: ipa)
        guard let url = DirectLinks.external(DirectServer.template, bundleID: bundleID, name: name, version: version, ipa: package) else {
            throw EngineError(message: String(localized: "L'adresse du serveur est incorrecte : elle doit commencer par https:// et contenir {bundleid} et {url}."))
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw EngineError(message: String(localized: "Le site \(url.host ?? "") ne répond pas. Réessaie, ou passe en « Tout local »."))
        }
        guard DirectLinks.matches(data, bundleID: bundleID, ipa: package) else {
            throw EngineError(message: String(localized: "Le site \(url.host ?? "") a renvoyé une fiche incorrecte. Rien n'a été installé."))
        }
        return url
    }

    private func launch(_ server: LocalServer, manifest: URL) {
        link = DirectLinks.install(manifest: manifest)
        phase = .waiting
        AppModel.shared.append("Installation sans VPN de « \(name) » : demande envoyée à iOS.")
        ask()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled else { return }
                let done = server.progress("app.ipa")
                if done >= 2 {
                    self.phase = .sent
                    AppModel.shared.append("iOS a reçu « \(self.name) ».")
                    return
                }
                if done >= 0 { self.phase = .sending(done) }
            }
        }
    }

    private func fail(_ message: String) {
        watch?.cancel()
        AppModel.shared.append("Installation sans VPN, erreur : \(message)")
        phase = .failed(message)
    }

    /// iOS accepte-t-il le certificat du serveur ? On le lui demande pour de vrai.
    private static func isTrusted(_ server: LocalServer) async -> Bool {
        let url = server.serve("ok", type: "text/plain", data: Data("ok".utf8))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return (try? await session.data(from: url))?.0 == Data("ok".utf8)
    }
}

// MARK: - Fenêtre

struct DirectInstallView: View {
    @ObservedObject var install: DirectInstall
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 10) {
                        AppIconView(url: install.iconURL, size: 76)
                        Text(install.name).font(.title2.bold()).multilineTextAlignment(.center)
                    }
                    content
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Installer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if install.phase != .sent, install.phase != .refused {
                    ToolbarItem(placement: .cancellationAction) { Button("Annuler") { install.finish(.cancelled) } }
                }
            }
        }
        .interactiveDismissDisabled()
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await install.checkTrust() } } }
    }

    @ViewBuilder private var content: some View {
        switch install.phase {
        case .choose: ServerChoice(install: install)
        case .preparing: ProgressView("Préparation…")
        case .trust: TrustSteps(install: install)
        case .waiting: waiting
        case .sending(let fraction):
            ProgressView(value: fraction) { Text("iOS télécharge l'app…") }
            note("Reste dans Solo jusqu'à la fin.")
        case .sent: sent
        case .refused: refused
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            wide("Réessayer") { Task { await install.prepare() } }
            Button("Changer de méthode") { install.changeServer() }
        }
    }

    @ViewBuilder private var waiting: some View {
        Text("Touche « Installer » dans la fenêtre d'iOS.").font(.headline).multilineTextAlignment(.center)
        if install.isTrial {
            note("C'est un essai : avec un compte Apple gratuit, iOS refuse sans doute cette méthode. S'il affiche une erreur, installe avec le VPN.")
        }
        wide("Redemander à iOS") { install.ask() }
        Button("Rien ne s'affiche ? Passer par Safari") { install.askInSafari() }
        Button("iOS a affiché une erreur") { install.refused() }
        Button("Changer de méthode") { install.changeServer() }
    }

    @ViewBuilder private var sent: some View {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green).accessibilityHidden(true)
        Text("iOS a reçu l'app et l'installe.").font(.headline)
        note("Regarde l'écran d'accueil, puis dis-le à Solo : iOS ne le prévient pas.")
        wide("Elle est installée") { install.finish(.installed) }
        Button("iOS a affiché une erreur") { install.refused() }
    }

    @ViewBuilder private var refused: some View {
        Text("iOS a refusé l'app.").font(.headline)
        if install.fromAppStore {
            note("Le plus souvent : l'app est encore installée, ou l'iPhone n'est pas connecté à ce compte Apple dans Réglages. Retire l'app, puis réessaie.")
        } else if install.isTrial {
            note("C'est probablement à cause du compte Apple gratuit. Avec le VPN, la même app s'installe.")
        } else {
            note("Le plus souvent : certificat révoqué, iPhone absent du profil, ou identifiant d'app non couvert par le profil. Vérifie le certificat dans Compte.")
        }
        if AppModel.shared.hasPairing, !install.fromAppStore {
            wide("Installer avec le VPN") { install.finish(.useVPN) }
        }
        Button("Réessayer") { Task { await install.prepare() } }
        Button("Fermer") { install.finish(.cancelled) }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }

    private func wide(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.accent).controlSize(.large)
    }
}

/// Première installation : tout local, ou plus rapide avec un site externe.
private struct ServerChoice: View {
    let install: DirectInstall

    var body: some View {
        VStack(spacing: 14) {
            Text("Comment donner l'app à iOS ?").font(.headline)
            choice("Rapide", symbol: "bolt.fill",
                   text: "Rien à préparer. Le site \(host) voit le nom, l'identifiant et la version de l'app. L'app elle-même reste sur l'iPhone.") { install.choose(.web) }
            choice("Tout local", symbol: "iphone",
                   text: "Rien ne sort de l'iPhone. Tu installes un certificat une seule fois (environ 1 minute).") { install.choose(.local) }
            Text("Tu pourras changer dans Réglages › Avancé.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var host: String { URL(string: DirectServer.template.components(separatedBy: "?")[0])?.host ?? "externe" }

    private func choice(_ title: LocalizedStringKey, symbol: String, text: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol).font(.title2).frame(width: 32).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(PressStyle())
    }
}

/// Installer et approuver le certificat de Solo : une seule fois.
private struct TrustSteps: View {
    @ObservedObject var install: DirectInstall

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("À faire une seule fois").font(.headline)
            step(1, "Télécharge le certificat de Solo et touche « Autoriser ».")
            Button { install.openProfile() } label: { Text("Télécharger le certificat").frame(maxWidth: .infinity) }
                .buttonStyle(.accent).controlSize(.large)
            step(2, "Ouvre Réglages, touche « Profil téléchargé » en haut, puis « Installer ».")
            step(3, "Toujours dans Réglages : Général › Informations › Réglages des certificats (tout en bas). Active « Solo (cet iPhone) ».")
            Button { OnDevicePairingView.openSettings() } label: { Text("Ouvrir Réglages").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered).controlSize(.large)
            step(4, "Reviens ici : l'installation continue toute seule.")
            Text("Ce certificat est créé sur ton iPhone et ne vaut que pour l'iPhone lui-même (localhost). Pour le retirer : Réglages › Général › VPN et gestion de l'appareil.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Changer de méthode") { install.changeServer() }.frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(number)").font(.subheadline.bold()).foregroundStyle(.white)
                .frame(width: 26, height: 26).background(Color.accentColor, in: Circle())
            Text(text)
        }
    }
}

// MARK: - Réglages

/// Sideload › Réglages › Installation.
struct InstallMethodSection: View {
    @AppStorage(InstallMethod.key) private var method = InstallMethod.automatic

    var body: some View {
        Section {
            Picker("Méthode", selection: $method) { ForEach(InstallMethod.allCases) { Text($0.title).tag($0) } }
            NavigationLink { DirectServerView() } label: { Label("Serveur d'installation", systemImage: "network") }
        } header: {
            Text("Installation")
        } footer: { InfoNote {
            Text("Automatique : sans VPN pour les apps signées avec un certificat importé, avec le VPN pour un compte Apple gratuit. Sans VPN, ça marche aussi en données mobiles, mais iOS demande une confirmation à chaque fois.")
        } }
    }
}

struct DirectServerView: View {
    @AppStorage(DirectServer.key) private var server = ""
    @AppStorage(DirectServer.urlKey) private var address = ""

    var body: some View {
        Form {
            Section {
                Picker("Serveur", selection: $server) {
                    Text("Demander").tag("")
                    Text("Tout local").tag(DirectServer.local.rawValue)
                    Text("Rapide (site externe)").tag(DirectServer.web.rawValue)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text("Tout local : rien ne sort de l'iPhone, avec un certificat à installer une fois. Rapide : un site externe voit le nom, l'identifiant et la version de l'app, jamais l'app elle-même.")
            }
            if server == DirectServer.web.rawValue {
                Section {
                    TextField(DirectLinks.defaultServer, text: $address, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.footnote.monospaced())
                    if !address.isEmpty { Button("Remettre le serveur d'origine") { address = "" } }
                } header: { Text("Adresse du site") } footer: {
                    Text("Laisse vide pour utiliser api.palera.in, un service gratuit tenu par une autre équipe. Dans une adresse à toi, {bundleid}, {name}, {version} et {url} sont remplacés.")
                }
            }
        }
        .navigationTitle("Serveur d'installation")
        .navigationBarTitleDisplayMode(.inline)
    }
}

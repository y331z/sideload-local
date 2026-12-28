import Foundation
import UIKit
import BackgroundTasks
import UserNotifications

/// Question posée à l'utilisateur pendant une opération (code 2FA, certificats).
struct Prompt: Identifiable {
    enum Kind { case twoFactor, certificates, appIDs }
    let id = UUID()
    let kind: Kind
    let text: String
    let answer: (String?) -> Void
}

/// Nouvelle version de Solo publiée sur GitHub.
struct AppUpdate: Identifiable, Equatable {
    var id: String { version }
    let version: String
    let notes: String
    let ipaURL: URL
    let pageURL: URL?
    var size: Int64 = 0
}

struct DuplicateImport: Identifiable {
    let id = UUID()
    let new: SideloadedApp
    let existing: SideloadedApp
    /// Ajoutée avec « Installer » depuis les IPA de l'iPhone : on installe après le choix.
    var installAfter = false
}

/// IPA signée par « Signer », à partager ou à retrouver dans Fichiers.
/// App téléchargée depuis un lien, montrée avant de l'ajouter.
struct LinkPreview {
    let file: URL
    let icon: URL?
    let remoteIcon: URL?
    let name: String
    let version: String
    let developer: String
    let bundleID: String
    let source: UpdateSource?
    let sourceVersion: String?
    let injected: InjectedTweaks
}

/// Étapes de « Ajouter depuis un lien » : chargement, puis aperçu à confirmer.
enum LinkFlow: Identifiable {
    case loading(String)
    case app(LinkPreview)
    /// Toujours le même : la fenêtre reste ouverte et passe du chargement à l'aperçu.
    var id: String { "lien" }
}

/// Limite de 3 apps d'un compte gratuit atteinte : apps qu'on peut retirer de l'iPhone.
struct LimitPrompt: Identifiable {
    let id = UUID()
    let app: SideloadedApp
    let candidates: [SideloadedApp]
}

struct SignedExport: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
}

/// App signée trouvée sur l'iPhone.
struct DeviceAppItem: Identifiable, Hashable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let version: String
    let signer: String
    let expires: Date?
}

enum DuplicateChoice { case replace, keepBoth, cancel }

enum UpdatePhase: Equatable {
    case idle, checking, upToDate
    case available(AppUpdate)
    case downloading(Double)
    case ready(AppUpdate)
    case installing(AppUpdate)
    case failed(String)
}

struct UpdateLogLine: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let isError: Bool
}

/// Suit l'avancement d'un téléchargement (fraction 0…1).
final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in onProgress(progress.fractionCompleted) }
    }
}

struct AppIDItem: Identifiable, Hashable {
    let id: String
    let bundleID: String
    let name: String
    let expires: String
}

struct CertificateItem: Identifiable, Hashable {
    var id: String { serial }
    let serial: String
    let name: String
    let machine: String
    let expires: String
    let ours: Bool
}

@MainActor
final class AppModel: ObservableObject {
    /// Instance unique : partagée par l'interface, l'action Raccourcis et la tâche d'arrière-plan.
    static let shared = AppModel()

    /// Re-signature automatique (à l'ouverture et en arrière-plan).
    @Published var autoRefresh: Bool = UserDefaults.standard.object(forKey: "autoRefresh") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoRefresh, forKey: "autoRefresh"); scheduleBackgroundRefresh() }
    }
    /// Combien de jours avant l'expiration re-signer (1 = la veille).
    @Published var refreshDaysBefore: Int = UserDefaults.standard.object(forKey: "refreshDaysBefore") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(refreshDaysBefore, forKey: "refreshDaysBefore"); scheduleBackgroundRefresh() }
    }
    /// Résumé de la dernière re-signature automatique.
    @Published var lastAutoSummary = ""
    /// État de la mise à jour de Solo (écran Mises à jour).
    @Published private(set) var updatePhase: UpdatePhase = .idle
    /// Dernière version trouvée sur GitHub, plus récente que celle installée (bannière verte).
    @Published private(set) var latestKnownUpdate: AppUpdate?
    /// Journal de la mise à jour, affiché dans l'écran Mises à jour.
    @Published private(set) var updateLog: [UpdateLogLine] = []
    @Published var showUpdates = false
    /// IPA importée alors que la même app est déjà dans la liste.
    @Published var duplicate: DuplicateImport?
    /// Fenêtre « Mise à jour disponible » (une fois par version).
    @Published var updateAlert: AppUpdate?
    private var lastUpdateCheck: Date?
    /// IPA téléchargée et vérifiée, prête à être appliquée.
    private var downloadedUpdate: SideloadedApp?
    private var autoRunning = false
    private var lastAutoAttempt: Date?
    @Published var appIDs: [AppIDItem] = []
    @Published var appIDsLeft: String?
    @Published var certificates: [CertificateItem] = []
    @Published private(set) var accountError: String?
    @Published private(set) var accountLoading = false
    @Published var apps: [SideloadedApp] = LibraryStore.load() { didSet { publishWidget() } }
    @Published var deviceIP: String = UserDefaults.standard.string(forKey: "ip") ?? "10.7.0.1"
    @Published var anisetteURL: String = UserDefaults.standard.string(forKey: "anisette") ?? "https://ani.iloader.app"
    @Published private(set) var hasPairing = PairingStore.load() != nil
    @Published var appleID: String? = Credentials.email
    @Published var loggedIn = false
    @Published var busyApp: UUID? { didSet { if busyApp != oldValue { activityChanged() } } }
    @Published var step = "" { didSet { if step != oldValue { activityChanged() } } }
    @Published var progress = 0.0 { didSet { if abs(progress - reportedProgress) >= 0.05 { activityChanged() } } }
    var reportedProgress = 0.0
    var lastWidgetItems: [WidgetSnapshot.Item] = []
    /// Opération sur plusieurs apps (« Tout mettre à jour », « Tout re-signer »).
    @Published var batch: BatchProgress?
    /// Sauvegardes des données d'apps (par identifiant installé).
    @Published var dataBackups: [DataBackup] = DataBackupStore.load()
    /// Message après une action de l'écran d'une app (JIT, données…).
    @Published var toolMessage: String?
    @Published var prompt: Prompt?
    /// Onglet : 3 accueil, 0 bibliothèque, 5 réglages.
    @Published var tab = 3
    /// App dont la fiche est ouverte dans la bibliothèque.
    @Published var openedApp: UUID?
    /// Compte, ouvert depuis la bibliothèque.
    @Published var sidePanel: SidePanel?
    @Published private(set) var loginError: String?
    /// Certificats importés (.p12 + .mobileprovision).
    @Published private(set) var importedCertificates: [ImportedCertificate] = CertificateStore.load()
    /// Signature par défaut des nouvelles apps : « apple » ou l'identifiant d'un certificat importé.
    @Published var defaultSigner: String = UserDefaults.standard.string(forKey: "signer") ?? "apple" {
        didSet { UserDefaults.standard.set(defaultSigner, forKey: "signer") }
    }
    /// IPA trouvées dans Fichiers (dossier de Solo et dossiers ajoutés).
    @Published private(set) var foundIPAs: [FoundIPA] = []
    @Published private(set) var scanningIPAs = false
    @Published private(set) var ipaFolders: [URL] = FoundIPAStore.folders()
    /// Apps signées trouvées sur l'iPhone à la dernière détection.
    @Published private(set) var deviceApps: [DeviceAppItem] = []
    @Published private(set) var detectingApps = false
    @Published private(set) var deviceSummary = ""
    @Published var signedExport: SignedExport?
    /// Identifiants Apple enregistrés.
    @Published var accounts: [String] = Credentials.accounts
    /// Bascule automatique sur un autre compte quand il ne reste plus d'identifiant d'app.
    @Published var autoSwitchAccount: Bool = UserDefaults.standard.bool(forKey: "autoSwitchAccount") {
        didSet { UserDefaults.standard.set(autoSwitchAccount, forKey: "autoSwitchAccount") }
    }
    /// Compte à utiliser au prochain essai (choisi quand il n'y a plus d'identifiant d'app).
    var pendingAccountSwitch: String?
    /// Limite de 3 apps atteinte : laquelle retirer de l'iPhone ?
    @Published var limitPrompt: LimitPrompt?
    /// Mises à jour des apps (sources GitHub / AltStore).
    @Published var checkingAppUpdates = false
    @Published var appUpdatesSummary = ""
    var lastAppUpdateCheck: Date?
    /// Message à afficher après « Ajouter depuis un lien » ou une source.
    @Published var linkMessage: String?
    /// Ajout depuis un lien : chargement (barre), puis aperçu à confirmer.
    @Published var linkFlow: LinkFlow?
    /// Notes de la mise à jour qui vient d'être installée.
    @Published var whatsNew: WhatsNew?
    /// Fenêtre « Connexion impossible : Wi‑Fi requis ».
    @Published var wifiPrompt: WiFiPrompt?
    /// Apps à installer dès que le Wi‑Fi revient.
    @Published var waitingForWiFi: [UUID] = (UserDefaults.standard.stringArray(forKey: "waitingWiFi") ?? []).compactMap(UUID.init) {
        didSet { UserDefaults.standard.set(waitingForWiFi.map(\.uuidString), forKey: "waitingWiFi") }
    }
    private var wifiObserver: NSObjectProtocol?
    @Published var linkProgress: Double = 0
    /// Avancée du téléchargement en cours pour l'aperçu (nil : pas de téléchargement).
    var downloadFraction: Double?
    var linkTask: Task<Void, Never>?
    private var detectedThisLaunch = false

    /// Journal détaillé (cœur Rust + interface), affiché dans Réglages › Journal.
    static var journalURL: URL { appSupport.appendingPathComponent("journal.log") }

    init() {
        sl_log_init(Self.journalURL.path)
        let info = Bundle.main.infoDictionary
        append("Solo \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleIdentifier"] ?? "?")), iOS \(UIDevice.current.systemVersion)")
        SourceStore.installBuiltin()
        loadMissingIcons()
        publishWidget()
        LiveProgress.endOrphans()
        let now = info?["CFBundleShortVersionString"] as? String ?? "?"
        let pending = UserDefaults.standard.string(forKey: "pendingSelfUpdate")
        if let pending {
            UserDefaults.standard.removeObject(forKey: "pendingSelfUpdate")
            append(now != pending ? "Solo mis à jour : \(pending) → \(now)." : "Solo réinstallé (\(now)).")
        }
        // Notes de version : au premier lancement d'une version plus récente que la précédente.
        if let previous = UserDefaults.standard.string(forKey: "lastSeenVersion") ?? pending,
           Self.isNewer(now, than: previous) {
            let notes = ReleaseNotes.between(previous, and: now)
            if !notes.isEmpty { whatsNew = WhatsNew(from: previous, to: now, notes: notes) }
        }
        if UserDefaults.standard.string(forKey: "lastSeenVersion") != now {
            // La recherche de ports des versions 1.9.3 à 1.9.6 a pu retenir un mauvais port.
            UserDefaults.standard.removeObject(forKey: "rpPort")
        }
        UserDefaults.standard.set(now, forKey: "lastSeenVersion")
        // Le Wi‑Fi revient : on installe ce qui attendait.
        _ = NetworkMonitor.shared
        wifiObserver = NotificationCenter.default.addObserver(forName: .wifiCameBack, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppModel.shared.processWiFiQueue() }
        }
        append("Appairage : \(hasPairing ? "présent" : "absent"), IP \(deviceIP), anisette \(anisetteURL), identifiant Apple : \(Credentials.email.map(Self.censor) ?? "aucun")")
    }

    /// « ya***@icloud.com » : le journal peut être partagé.
    static func censor(_ email: String) -> String {
        let parts = email.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return "***" }
        return "\(parts[0].prefix(2))***@\(parts[1])"
    }

    lazy var engine = makeEngine()
    var engineAnisetteURL = ""

    func makeEngine() -> Engine {
        engineAnisetteURL = anisetteURL
        return Engine(dataDirectory: appSupport.appendingPathComponent("isideload", isDirectory: true), anisetteURL: anisetteURL)
    }

    /// Identifiant Apple tel qu'Apple l'attend : sans espaces, en minuscules.
    static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Retire le suffixe d'équipe (10 caractères A-Z/0-9) ajouté à la signature.
    static func baseBundleID(_ id: String) -> String {
        guard let dot = id.lastIndex(of: ".") else { return id }
        let suffix = id[id.index(after: dot)...]
        let isTeam = suffix.count == 10 && suffix.allSatisfy { ($0.isUppercase || $0.isNumber) && $0.isASCII }
        return isTeam ? String(id[..<dot]) : id
    }

    var isBusy: Bool { busyApp != nil }

    // MARK: - Certificats importés

    var defaultCertificate: ImportedCertificate? { certificate(key: defaultSigner) }

    func certificate(key: String?) -> ImportedCertificate? {
        guard let key, key != "apple" else { return nil }
        return importedCertificates.first { $0.id.uuidString == key }
    }

    /// Certificat qui signera cette app (nil = identifiant Apple).
    func certificate(for app: SideloadedApp) -> ImportedCertificate? {
        if let key = app.signer { return certificate(key: key) }
        return defaultCertificate
    }

    func signerName(for app: SideloadedApp) -> String {
        certificate(for: app).map(\.title) ?? "Identifiant Apple"
    }

    func setSigner(_ key: String, for app: SideloadedApp) {
        guard let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[i].signer = key
        LibraryStore.save(apps)
        append("« \(app.name) » sera signée avec : \(certificate(key: key)?.title ?? "Identifiant Apple").")
    }

    /// Signe cette app avec le compte Apple `email`.
    func setAppleAccount(_ email: String, for app: SideloadedApp) {
        guard let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[i].signer = "apple"
        apps[i].appleAccount = email
        LibraryStore.save(apps)
        append("« \(app.name) » sera signée avec le compte \(Self.censor(email)).")
    }

    /// Importe un .p12 (avec son mot de passe) et son profil. Retourne un avertissement éventuel.
    func importCertificate(p12: URL, profile: URL, password: String) throws -> String? {
        let (cert, warning) = try CertificateStore.importCertificate(p12: p12, profile: profile, password: password, pairing: PairingStore.load())
        importedCertificates.append(cert)
        CertificateStore.save(importedCertificates)
        append("Certificat importé : \(cert.name) — profil « \(cert.profileName) » (\(cert.appID))")
        if let warning { append("Attention : \(warning)") }
        return warning
    }

    func removeCertificate(_ cert: ImportedCertificate) {
        CertificateStore.remove(cert)
        importedCertificates.removeAll { $0.id == cert.id }
        CertificateStore.save(importedCertificates)
        if defaultSigner == cert.id.uuidString { defaultSigner = "apple" }
        for i in apps.indices where apps[i].signer == cert.id.uuidString { apps[i].signer = nil }
        LibraryStore.save(apps)
        append("Certificat supprimé : \(cert.name)")
    }

    func append(_ line: String) {
        sl_log(line)
    }

    // MARK: - Fichiers

    /// Icônes des apps ajoutées avant la version 1.3 : lues une fois dans leur IPA.
    private func loadMissingIcons() {
        let missing = apps.filter { $0.iconFile == nil }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) {
            var updated: [SideloadedApp] = []
            for var app in missing where LibraryStore.readInfo(&app) && app.iconFile != nil {
                updated.append(app)
            }
            guard !updated.isEmpty else { return }
            await MainActor.run {
                for app in updated {
                    if let i = self.apps.firstIndex(where: { $0.id == app.id }) { self.apps[i].iconFile = app.iconFile }
                }
                LibraryStore.save(self.apps)
            }
        }
    }

    func importPairing(_ url: URL) {
        do {
            try PairingStore.save(from: url)
            pairingChanged("Fichier d'appairage importé.")
        } catch { append("Erreur : \(error.localizedDescription)") }
    }

    /// Fichier créé sur l'iPhone (écran « Relier cet iPhone »).
    func savePairing(_ data: Data) throws {
        try PairingStore.save(data)
        pairingChanged("Fichier d'appairage créé sur l'iPhone.")
    }

    private func pairingChanged(_ message: String) {
        UserDefaults.standard.removeObject(forKey: "rpPort")
        hasPairing = true
        GPSModel.shared.pairingChanged()
        append(message)
    }

    func importIPA(_ url: URL, install: Bool = false) {
        do {
            var app = try FoundIPAStore.withAccess(to: url) { try LibraryStore.importIPA(url) }
            // Une nouvelle version de Solo : mise à jour sur place, pas une app de plus.
            if isSelf(app) {
                append("IPA de Solo : mise à jour sous l'identifiant actuel (\(selfBaseID)).")
                Task { await updateSelf(from: app) }
                return
            }
            // App trouvée sur l'iPhone sans son IPA : on lui rattache celle-ci.
            if let i = apps.firstIndex(where: { !$0.hasIPA && isSameApp($0, app) }) {
                attach(app, to: i)
                if install { Task { await self.install(self.apps[i]) } }
                return
            }
            // Déjà dans la liste : on demande s'il faut remplacer l'ancienne version.
            if let existing = apps.first(where: { isSameApp($0, app) }) {
                append("« \(app.name) » est déjà dans tes apps : remplacer ou garder les deux ?")
                duplicate = DuplicateImport(new: app, existing: existing, installAfter: install)
                return
            }
            app.signer = nil
            apps.insert(app, at: 0)
            LibraryStore.save(apps)
            append("IPA ajoutée : \(app.name)")
            if install { Task { await self.install(app) } }
        } catch { append("Erreur : \(error.localizedDescription)") }
    }

    /// Ajoute (ou remplace) l'IPA d'une app de la liste, par exemple une app trouvée sur l'iPhone.
    func attachIPA(_ url: URL, to target: SideloadedApp) {
        guard busyApp != target.id, let index = apps.firstIndex(where: { $0.id == target.id }) else { return }
        do {
            let app = try FoundIPAStore.withAccess(to: url) { try LibraryStore.importIPA(url) }
            if let wanted = target.sourceBundleID ?? target.bundleID.map(Self.baseBundleID), let got = app.sourceBundleID, got != wanted {
                append("Attention : cette IPA (\(got)) n'a pas le même identifiant que « \(target.name) » (\(wanted)).")
            }
            attach(app, to: index)
        } catch { append("Erreur : \(error.localizedDescription)") }
    }

    func attach(_ app: SideloadedApp, to index: Int) {
        var entry = apps[index]
        if entry.hasIPA { try? FileManager.default.removeItem(at: entry.ipaURL) }
        if let icon = app.iconFile {
            if let old = entry.ipaIconURL { try? FileManager.default.removeItem(at: old) }
            entry.iconFile = icon
        }
        entry.fileName = app.fileName
        entry.sourceBundleID = app.sourceBundleID ?? entry.sourceBundleID
        apps[index] = entry
        LibraryStore.save(apps)
        append("IPA ajoutée à « \(entry.name) » : elle pourra être re-signée.")
    }

    /// Même app : même identifiant d'origine, ou même identifiant installé (sans le suffixe d'équipe).
    func isSameApp(_ a: SideloadedApp, _ b: SideloadedApp) -> Bool {
        if a.custom?.isCopy == true || b.custom?.isCopy == true { return false }
        if let x = a.sourceBundleID, let y = b.sourceBundleID, !x.isEmpty { return x == y }
        if let x = a.bundleID.map(Self.baseBundleID), let y = b.sourceBundleID { return x == y }
        return false
    }

    /// Réponse à la fenêtre « déjà dans tes apps ».
    func resolveDuplicate(_ choice: DuplicateChoice) {
        guard let dup = duplicate else { return }
        duplicate = nil
        switch choice {
        case .replace:
            guard busyApp != dup.existing.id, let index = apps.firstIndex(where: { $0.id == dup.existing.id }) else {
                append("Remplacement impossible pendant l'installation de cette app.")
                discard(dup.new)
                return
            }
            // On garde l'entrée (identifiant, date d'installation) et on change l'IPA.
            var updated = apps[index]
            try? FileManager.default.removeItem(at: updated.ipaURL)
            if let icon = updated.ipaIconURL { try? FileManager.default.removeItem(at: icon) }
            updated.fileName = dup.new.fileName
            updated.iconFile = dup.new.iconFile
            updated.sourceBundleID = dup.new.sourceBundleID
            updated.name = dup.new.name
            apps[index] = updated
            LibraryStore.save(apps)
            append("« \(updated.name) » remplacée par la nouvelle version.")
            // Déjà sur l'iPhone : on installe tout de suite la nouvelle version par-dessus.
            if updated.isInstalled || dup.installAfter {
                Task { await install(updated) }
            }
        case .keepBoth:
            apps.insert(dup.new, at: 0)
            LibraryStore.save(apps)
            append("IPA ajoutée : \(dup.new.name)")
            if dup.installAfter { Task { await install(dup.new) } }
        case .cancel:
            discard(dup.new)
            append("Import annulé.")
        }
    }

    func discard(_ app: SideloadedApp) {
        try? FileManager.default.removeItem(at: app.ipaURL)
        if let icon = app.ipaIconURL { try? FileManager.default.removeItem(at: icon) }
    }

    func remove(_ app: SideloadedApp) {
        guard busyApp != app.id else { return }
        if app.hasIPA { try? FileManager.default.removeItem(at: app.ipaURL) }
        if let icon = app.ipaIconURL { try? FileManager.default.removeItem(at: icon) }
        if let previous = app.previousURL { try? FileManager.default.removeItem(at: previous) }
        app.custom?.removeFiles()
        apps.removeAll { $0.id == app.id }
        LibraryStore.save(apps)
    }

    func saveSettings() {
        deviceIP = deviceIP.trimmingCharacters(in: .whitespacesAndNewlines)
        anisetteURL = anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if anisetteURL.isEmpty { anisetteURL = "https://ani.iloader.app" }
        UserDefaults.standard.set(deviceIP, forKey: "ip")
        UserDefaults.standard.set(anisetteURL, forKey: "anisette")
        // Nouveau serveur anisette : nouveau moteur (et nouvelle connexion) tout de suite.
        if anisetteURL != engineAnisetteURL, !isBusy {
            engine = makeEngine()
            loggedIn = false
            append("Serveur anisette : \(anisetteURL)")
        }
    }

    // MARK: - Compte Apple

    func login(email: String, password: String) async {
        guard !isBusy else { return }
        let email = Self.normalize(email)
        busyApp = UUID()
        defer { busyApp = nil; step = "" }
        do {
            try await signIn(email: email, password: password)
            Credentials.save(email: email, password: password)
            appleID = email
            accounts = Credentials.accounts
            clearAccountData()
            loginError = nil
        } catch {
            loginError = Self.loginProblem(error)
            report(error)
        }
    }

    /// Oublie l'identifiant actif (les autres comptes restent).
    func logout() {
        if let email = Credentials.email { Credentials.remove(email) }
        accounts = Credentials.accounts
        appleID = Credentials.email
        loggedIn = false
        clearAccountData()
        append("Identifiant Apple oublié.\(appleID.map { " Compte actif : \(Self.censor($0))." } ?? "")")
    }

    func removeAccount(_ email: String) {
        Credentials.remove(email)
        accounts = Credentials.accounts
        if appleID == email { appleID = Credentials.email; loggedIn = false; clearAccountData() }
        append("Identifiant \(Self.censor(email)) oublié.")
    }

    /// Change de compte Apple : la connexion se fait au prochain envoi.
    func switchAccount(_ email: String) {
        guard email != Credentials.email, Credentials.password(for: email) != nil else { return }
        Credentials.activate(email)
        appleID = email
        loggedIn = false
        clearAccountData()
        append("Compte Apple actif : \(Self.censor(email))")
    }

    private func clearAccountData() {
        appIDs = []
        appIDsLeft = nil
        certificates = []
    }

    /// Prochain compte enregistré après le compte actif (pour la bascule automatique).
    nonisolated static func nextAccount(after current: String?) -> String? {
        let list = Credentials.accounts.filter { Credentials.password(for: $0) != nil }
        guard list.count > 1 else { return nil }
        let i = current.flatMap { list.firstIndex(of: $0) } ?? -1
        return list[(i + 1) % list.count]
    }

    /// La liaison avec Apple s'est coupée en route (réseau faible, VPN) : rien à voir avec le compte.
    static func isNetworkCut(_ text: String) -> Bool {
        text.contains("hyper_util") && text.contains("Connect") && !text.contains("anisette")
    }
    static var networkCut: String {
        String(localized: "La connexion à Apple s'est coupée. Passe en Wi‑Fi si tu peux, coupe et rallume le VPN, puis réessaie.")
    }

    /// Erreur de connexion en clair ; le détail technique reste dans le journal.
    static func loginProblem(_ error: Error) -> String {
        let text = error.localizedDescription
        if isNetworkCut(text) { return networkCut }
        if text.contains("-29004") {
            return String(localized: "Apple refuse pour l'instant l'appareil présenté par Solo (erreur -29004). Ton compte, ton mot de passe et le VPN ne sont pas en cause. Réessaie dans une heure ou deux.")
        }
        if text.contains("-20970") {
            return String(localized: "Apple refuse cette connexion (erreur -20970). Vérifie l'adresse e-mail, puis cherche une mise à jour de Solo.")
        }
        if text.contains("-22406") { return String(localized: "Apple refuse cet identifiant ou ce mot de passe.") }
        return text
    }

    func signIn(email: String, password: String) async throws {
        step = "Connexion à l'identifiant Apple…"
        append("Connexion de \(Self.censor(email))…")
        // Apple refuse beaucoup de nouveaux appareils depuis décembre 2026 : le cœur en essaie plusieurs.
        let patience = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { step = String(localized: "Apple vérifie l'appareil : jusqu'à 2 minutes, garde Solo ouverte…") }
        }
        defer { patience.cancel() }
        do {
            try await engine.login(email: email, password: password, prompts: makePrompts())
        } catch let refusal where refusal.localizedDescription.contains("-29004") {
            // Tous refusés sur ce serveur : un deuxième, puis on garde celui qui a marché.
            let first = anisetteURL
            anisetteURL = AnisetteServersView.known.first { $0 != first } ?? first
            append("Apple refuse les appareils proposés : nouvel essai avec \(anisetteURL)…")
            engine = makeEngine()
            do {
                try await engine.login(email: email, password: password, prompts: makePrompts())
                UserDefaults.standard.set(anisetteURL, forKey: "anisette")
            } catch {
                anisetteURL = first
                engine = makeEngine()
                throw error
            }
        }
        loggedIn = true
        append("Connecté.")
    }

    // MARK: - Compte développeur (identifiants d'app, certificats)

    private func account(_ what: String, _ work: () async throws -> Void) async {
        guard !isBusy else { return }
        busyApp = UUID()
        accountLoading = true
        accountError = nil
        defer { busyApp = nil; accountLoading = false; step = "" }
        do {
            try await ensureLoggedIn()
            try await work()
        } catch {
            accountError = error.localizedDescription
            append("Erreur (\(what)) : \(error.localizedDescription)")
        }
    }

    func rows(_ text: String) -> [[String]] {
        text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    }

    func loadAppIDs() async {
        await account("identifiants d'app") {
            var items: [AppIDItem] = []
            for r in rows(try await engine.listAppIDs()) {
                if r.first == "restants", r.count >= 2 { appIDsLeft = r[1] }
                else if r.count >= 4 { items.append(AppIDItem(id: r[0], bundleID: r[1], name: r[2], expires: r[3])) }
            }
            appIDs = items
        }
    }

    func deleteAppID(_ item: AppIDItem) async {
        await account("suppression d'identifiant") {
            append("Suppression de l'identifiant \(item.bundleID)…")
            try await engine.deleteAppID(item.id)
            appIDs.removeAll { $0.id == item.id }
            append("Identifiant \(item.bundleID) supprimé.")
        }
    }

    func loadCertificates() async {
        await account("certificats") {
            certificates = rows(try await engine.listCertificates()).compactMap { r in
                r.count >= 5 ? CertificateItem(serial: r[0], name: r[1], machine: r[2], expires: r[3], ours: r[4] == "1") : nil
            }
        }
    }

    func revoke(_ cert: CertificateItem) async {
        await account("révocation") {
            append("Révocation du certificat de « \(cert.machine) »…")
            try await engine.revokeCertificate(cert.serial)
            certificates.removeAll { $0.serial == cert.serial }
            append("Certificat de « \(cert.machine) » révoqué.")
        }
    }

    // MARK: - Installation

    /// Signe et installe (ou re-signe) une app de la bibliothèque.
    /// Identifiant (sans le suffixe d'équipe) sous lequel Solo est installé.
    var selfBaseID: String { Self.baseBundleID(Bundle.main.bundleIdentifier ?? "") }

    /// Vrai si cette IPA est Solo lui-même (version d'origine ou déjà installée).
    func isSelf(_ app: SideloadedApp) -> Bool {
        let original = Bundle.main.object(forInfoDictionaryKey: "SLBaseBundleIdentifier") as? String
        let ids = [app.sourceBundleID, app.bundleID.map(Self.baseBundleID)].compactMap { $0 }
        return ids.contains { $0 == selfBaseID || $0 == original }
    }

    /// Installe une nouvelle IPA de Solo par-dessus l'app actuelle, sous le
    /// même identifiant : pas de deuxième copie, pas de nouvel identifiant consommé.
    /// iOS ferme l'app à la fin de l'installation : c'est normal.
    @discardableResult
    func updateSelf(from app: SideloadedApp) async -> Bool {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        if isBusy { append("Une installation est en cours : rajoute l'IPA de Solo quand elle est finie.") }
        let cert = selfCertificate
        let ok = await run(UUID(), needsAccount: cert == nil) {
            await WiFi.prepareTunnel()
            guard await WiFi.canUseTunnel else { throw EngineError(message: WiFi.required) }
            let dir = try await self.engine.prepareApp(app.ipaURL, bundleID: self.selfBaseID)
            UserDefaults.standard.set(current, forKey: "pendingSelfUpdate")
            self.append("Mise à jour de Solo… (l'app va se fermer)")
            if let cert {
                _ = try await self.signCustom(dir, cert: cert, keep: Bundle.main.bundleIdentifier)
            } else {
                _ = try await self.signAndInstall(dir, reuse: self.selfBaseID)
            }
        }
        // On n'arrive ici que si iOS n'a pas fermé l'app (échec ou installation différée).
        if !ok { UserDefaults.standard.removeObject(forKey: "pendingSelfUpdate") }
        try? FileManager.default.removeItem(at: app.ipaURL)
        if let icon = app.ipaIconURL { try? FileManager.default.removeItem(at: icon) }
        apps.removeAll { $0.id == app.id }
        LibraryStore.save(apps)
        return ok
    }

    /// Certificat importé utilisable pour Solo lui-même : celui par défaut,
    /// s'il permet de garder l'identifiant actuel (sinon l'identifiant Apple).
    private var selfCertificate: ImportedCertificate? {
        guard let cert = defaultCertificate, !cert.isExpired, cert.accepts(Bundle.main.bundleIdentifier ?? "") else { return nil }
        return cert
    }

    /// Signe et installe (ou re-signe) une app. `account` : compte Apple à utiliser.
    @discardableResult
    /// `direct` : sans VPN ou non ; nil : selon le réglage.
    func install(_ app: SideloadedApp, account forced: String? = nil, direct: Bool? = nil) async -> Bool {
        if isSelf(app) { return await updateSelf(from: app) }
        // Avec l'identifiant Apple : on re-signe avec le compte qui l'a installée
        // (avec un autre compte, iOS y verrait une deuxième app).
        if certificate(for: app) == nil, !isBusy, let wanted = forced ?? app.appleAccount,
           wanted != Credentials.email, Credentials.password(for: wanted) != nil {
            switchAccount(wanted)
        }
        pendingAccountSwitch = nil
        let direct = direct ?? usesDirect(certificate(for: app))
        wantsVPN = false
        if await installOnce(app, direct: direct) {
            waitingForWiFi.removeAll { $0 == app.id }
            return true
        }
        // Refusée par iOS sans VPN : l'utilisateur a choisi de recommencer avec le VPN.
        if wantsVPN {
            wantsVPN = false
            return await install(app, account: forced, direct: false)
        }
        // Pas de Wi‑Fi : l'app s'installera toute seule dès que le Wi‑Fi revient.
        if lastError.contains(WiFi.marker) {
            if !waitingForWiFi.contains(app.id) { waitingForWiFi.append(app.id) }
            let text = String(localized: "« \(app.name) » s'installera toute seule dès que l'iPhone sera en Wi‑Fi.")
            append(text)
            if UIApplication.shared.applicationState == .active { wifiPrompt = WiFiPrompt(queued: text) }
            return false
        }
        // Plus d'identifiant d'app sur ce compte : on réessaie avec le compte choisi.
        if let next = pendingAccountSwitch, next != Credentials.email {
            pendingAccountSwitch = nil
            append("Nouvel essai de « \(app.name) » avec le compte \(Self.censor(next)).")
            return await install(app, account: next, direct: direct)
        }
        // Limite de 3 apps : on propose d'en retirer une de l'iPhone.
        if lastError.contains("maximum number of installed apps") || lastError.contains("MaximumApps"),
           UIApplication.shared.applicationState == .active {
            let candidates = apps.filter { $0.id != app.id && $0.isInstalled && $0.bundleID != nil && certificate(for: $0) == nil && !isSelf($0) }
            if !candidates.isEmpty { limitPrompt = LimitPrompt(app: app, candidates: candidates) }
        }
        return false
    }

    /// Le Wi‑Fi est revenu (ou l'app s'ouvre en Wi‑Fi) : installe ce qui attendait, puis
    /// fait la re-signature automatique qui attendait aussi.
    func processWiFiQueue(refresh: Bool = true) async {
        guard WiFi.tunnelIsLikely, UIApplication.shared.applicationState == .active, !isBusy else { return }
        wifiPrompt = nil
        let queued = waitingForWiFi
        if !queued.isEmpty { append("Wi‑Fi revenu : \(queued.count) installation(s) en attente.") }
        for id in queued {
            waitingForWiFi.removeAll { $0 == id }
            guard let app = apps.first(where: { $0.id == id }) else { continue }
            await install(app)
        }
        if refresh { await autoRefreshNow(.open) }
    }

    func cancelWaiting(_ app: SideloadedApp) {
        waitingForWiFi.removeAll { $0 == app.id }
        append("« \(app.name) » n'attend plus le Wi‑Fi.")
    }

    /// Apps installées avec un identifiant Apple gratuit (Solo compris) : 3 au maximum.
    var freeAppsInstalled: Int {
        apps.filter { $0.isInstalled && certificate(for: $0) == nil && !isSelf($0) }.count + (selfCertificate == nil ? 1 : 0)
    }

    /// Retire une app de l'iPhone (son IPA reste dans Solo pour la réinstaller).
    @discardableResult
    func removeFromDevice(_ app: SideloadedApp) async -> Bool {
        guard let bundleID = app.bundleID else { return false }
        let ok = await run(app.id, needsAccount: false) {
            self.step = "Désinstallation…"
            try await self.withTunnel { pairing, port in
                try await self.engine.uninstall(bundleID: bundleID, pairing: pairing, ip: self.deviceIP, port: port)
            }
        }
        guard ok, let i = apps.firstIndex(where: { $0.id == app.id }) else { return false }
        apps[i].installedAt = nil
        apps[i].onDevice = false
        apps[i].profileExpiresAt = nil
        if !apps[i].hasIPA { apps.remove(at: i) }
        LibraryStore.save(apps)
        append("« \(app.name) » retirée de l'iPhone\(app.hasIPA ? " (IPA gardée : réinstalle-la quand tu veux)" : "").")
        return true
    }

    /// Réponse à la fenêtre « limite de 3 apps » : retire `remove` puis installe l'app voulue.
    func freeSlot(removing remove: SideloadedApp, for prompt: LimitPrompt) async {
        limitPrompt = nil
        if await removeFromDevice(remove) { await install(prompt.app) }
    }

    /// Vrai si une app signée ainsi s'installe sans VPN, d'après le réglage.
    func usesDirect(_ cert: ImportedCertificate?) -> Bool {
        switch InstallMethod.current {
        case .automatic: return cert != nil
        case .direct: return true
        case .vpn: return false
        }
    }

    /// Prêt à installer : un certificat importé suffit sans VPN ; sinon il faut le compte et l'appairage.
    var isReady: Bool {
        if defaultCertificate != nil { return hasPairing || usesDirect(defaultCertificate) }
        return hasPairing && appleID != nil
    }

    /// iOS demande une confirmation, télécharge l'IPA signée dans l'iPhone et l'installe.
    private func deliverDirect(_ ipa: URL, app: SideloadedApp, name: String, bundleID: String, isTrial: Bool) async throws {
        step = String(localized: "En attente de ta confirmation…")
        progress = 0.9
        let install = DirectInstall(name: name.isEmpty ? app.name : name, bundleID: bundleID, version: app.version ?? "",
                                    ipa: ipa, iconURL: app.iconURL, isTrial: isTrial)
        switch try await install.run() {
        case .installed: return
        case .useVPN: wantsVPN = true
        case .cancelled: break
        }
        throw EngineError(message: String(localized: "Installation sans VPN non terminée."))
    }

    private func installOnce(_ app: SideloadedApp, direct: Bool) async -> Bool {
        guard app.hasIPA else {
            append("« \(app.name) » : ajoute d'abord son IPA (menu de l'app › Ajouter l'IPA) pour pouvoir la re-signer.")
            return false
        }
        let cert = certificate(for: app)
        if app.signer != nil, cert == nil, app.signer != "apple" {
            append("Le certificat choisi pour « \(app.name) » n'existe plus : signature avec l'identifiant Apple.")
        }
        // Sans VPN : signée dans un fichier, qu'iOS vient chercher.
        let export = direct ? FileManager.default.temporaryDirectory.appendingPathComponent("directe-\(UUID().uuidString).ipa") : nil
        defer { if let export { try? FileManager.default.removeItem(at: export) } }
        return await run(app.id, needsAccount: cert == nil, needsPairing: cert == nil || !direct) {
            var bundleID = "", name = ""
            var expires: Date?
            if let cert {
                // Certificat importé : on garde l'identifiant de l'app déjà installée si le profil le permet.
                let source = app.custom?.isEmpty == false ? try await self.customized(app) : app.ipaURL
                let result = try await self.signCustom(source, cert: cert, keep: app.bundleID, export: export)
                bundleID = result.0
                name = result.1
                expires = parseISODate(result.2) ?? cert.expires
            } else {
                let reuse = app.bundleID.map(Self.baseBundleID)
                var source = app.ipaURL
                if app.custom?.isEmpty == false {
                    source = try await self.customized(app)
                } else
                // Installée sous un identifiant emprunté à une autre app : on le garde, pour
                // remplacer la même app (données gardées) sans consommer de nouvel identifiant.
                if let reuse, let original = app.sourceBundleID, !original.isEmpty, reuse != original {
                    self.append("Identifiant gardé : \(reuse) (au lieu de \(original))")
                    source = try await self.engine.prepareApp(app.ipaURL, bundleID: reuse)
                }
                let result = try await self.signAndInstall(source, reuse: reuse, export: export)
                bundleID = result.0
                name = result.1
            }
            if let export { try await self.deliverDirect(export, app: app, name: name, bundleID: bundleID, isTrial: cert == nil) }
            if let index = self.apps.firstIndex(where: { $0.id == app.id }) {
                self.apps[index].bundleID = bundleID
                if !name.isEmpty { self.apps[index].name = name }
                self.apps[index].installedAt = Date()
                self.apps[index].profileExpiresAt = expires
                self.apps[index].signer = cert?.id.uuidString ?? "apple"
                self.apps[index].appleAccount = cert == nil ? Credentials.email : nil
                self.apps[index].onDevice = true
                LibraryStore.save(self.apps)
            }
            self.append("Installée : \(name.isEmpty ? app.name : name) (\(bundleID)) — \(cert.map { "certificat \($0.title)" } ?? "identifiant Apple")")
        }
    }

    /// « Signer » : crée une IPA signée dans Fichiers › Sur mon iPhone › Solo › Signées,
    /// sans l'installer.
    func exportSigned(_ app: SideloadedApp) async {
        guard app.hasIPA else { append("« \(app.name) » n'a pas d'IPA à signer."); return }
        await exportSigned(source: app.ipaURL, name: app.name, cert: certificate(for: app), keep: app.bundleID, id: app.id, custom: app)
    }

    /// IPA trouvée en cours de signature (« Signer »).
    @Published private(set) var signingFound: String?

    /// « Signer » une IPA trouvée sur l'iPhone, avec la signature par défaut.
    func signFound(_ ipa: FoundIPA) async {
        guard !isBusy else { append("Une autre opération est en cours : réessaie quand elle est finie."); return }
        // Copie de travail : le dossier d'origine n'est accessible que le temps de la copie.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("a-signer-\(UUID().uuidString).ipa")
        do {
            try FoundIPAStore.withAccess(to: ipa.url) { try FileManager.default.copyItem(at: ipa.url, to: copy) }
        } catch { append("Erreur : \(error.localizedDescription)"); return }
        signingFound = ipa.id
        defer { signingFound = nil; try? FileManager.default.removeItem(at: copy) }
        await exportSigned(source: copy, name: ipa.name, cert: defaultCertificate, keep: nil, id: UUID())
    }

    /// « Installer » une IPA trouvée sur l'iPhone : ajoutée à « Mes apps » puis installée.
    func installFound(_ ipa: FoundIPA) {
        guard !isBusy else { append("Une autre opération est en cours : réessaie quand elle est finie."); return }
        importIPA(ipa.url, install: true)
    }

    // MARK: - IPA présentes sur l'iPhone

    /// Cherche les .ipa dans Fichiers › Sur mon iPhone › Solo et les dossiers ajoutés.
    func scanIPAs() async {
        guard !scanningIPAs else { return }
        scanningIPAs = true
        defer { scanningIPAs = false }
        let found = await Task.detached(priority: .utility) { FoundIPAStore.scan() }.value
        if found.map(\.id) != foundIPAs.map(\.id) { append("\(found.count) IPA trouvée(s) sur l'iPhone.") }
        foundIPAs = found
        ipaFolders = FoundIPAStore.folders()
    }

    func addIPAFolder(_ url: URL) {
        do {
            try FoundIPAStore.addFolder(url)
            append("Dossier ajouté à la recherche d'IPA : \(url.lastPathComponent)")
        } catch { append("Erreur : \(error.localizedDescription)") }
        ipaFolders = FoundIPAStore.folders()
        Task { await scanIPAs() }
    }

    func removeIPAFolder(at index: Int) {
        FoundIPAStore.removeFolder(at: index)
        ipaFolders = FoundIPAStore.folders()
        Task { await scanIPAs() }
    }

    /// Vrai si cette IPA trouvée est déjà dans « Mes apps » (même identifiant).
    func isInLibrary(_ ipa: FoundIPA) -> Bool {
        !ipa.bundleID.isEmpty && apps.contains { $0.hasIPA && ($0.sourceBundleID == ipa.bundleID) }
    }

    // MARK: - Apps déjà signées sur l'iPhone

    /// Lit les apps signées déjà installées (Sideloadly, AltStore, certificat…) et les
    /// ajoute à « Mes apps », avec l'expiration de leur profil. `manual` : bouton.
    func detectInstalledApps(manual: Bool) async {
        if !manual {
            guard !detectedThisLaunch, hasPairing, !isBusy else { return }
        }
        guard hasPairing else { deviceSummary = "Importe d'abord GPSLocal-iPhone.plist (Réglages)."; return }
        guard !isBusy else { deviceSummary = "Une autre opération est en cours."; return }
        detectedThisLaunch = true
        busyApp = UUID()
        detectingApps = true
        defer { busyApp = nil; detectingApps = false }
        append("Recherche des apps signées sur l'iPhone…")
        let iconsDir = FileManager.default.temporaryDirectory.appendingPathComponent("device-icons", isDirectory: true)
        try? FileManager.default.removeItem(at: iconsDir)
        do {
            let text = try await withTunnel { pairing, port in
                try await self.engine.deviceApps(pairing: pairing, ip: self.deviceIP, port: port, iconsDirectory: iconsDir)
            }
            let found = rows(text).compactMap { r -> DeviceAppItem? in
                r.count >= 5 ? DeviceAppItem(bundleID: r[0], name: r[1], version: r[2], signer: r[3], expires: parseISODate(r[4])) : nil
            }
            deviceApps = found
            let added = merge(found, iconsDir: iconsDir)
            deviceSummary = "\(found.count) app(s) signée(s) sur l'iPhone" + (added > 0 ? ", \(added) ajoutée(s) à Mes apps." : ".")
            append(deviceSummary)
        } catch {
            deviceSummary = "Détection impossible : \(error.localizedDescription)"
            if manual { report(error) } else { append("Détection des apps : \(error.localizedDescription)") }
        }
    }

    /// Ajoute les apps trouvées à « Mes apps » et met à jour celles qui y sont déjà.
    /// Retourne le nombre d'apps ajoutées.
    private func merge(_ found: [DeviceAppItem], iconsDir: URL) -> Int {
        var added = 0
        let onPhone = Set(found.map(\.bundleID))
        for item in found where Self.baseBundleID(item.bundleID) != selfBaseID && item.bundleID != Bundle.main.bundleIdentifier {
            let base = Self.baseBundleID(item.bundleID)
            if let i = apps.firstIndex(where: { $0.bundleID == item.bundleID })
                ?? apps.firstIndex(where: { $0.bundleID == nil && $0.wantedBundleID == base }) {
                // Déjà dans la liste : date d'expiration réelle, lue dans son profil.
                apps[i].bundleID = item.bundleID
                apps[i].onDevice = true
                apps[i].deviceSigner = item.signer
                if let date = item.expires { apps[i].profileExpiresAt = date }
                if apps[i].iconFile == nil { apps[i].iconFile = copyIcon(item, from: iconsDir) }
                continue
            }
            var app = SideloadedApp(fileName: "", name: item.name, bundleID: item.bundleID)
            app.sourceBundleID = base
            app.onDevice = true
            app.deviceSigner = item.signer
            app.profileExpiresAt = item.expires
            app.iconFile = copyIcon(item, from: iconsDir)
            apps.append(app)
            added += 1
            append("Trouvée sur l'iPhone : \(item.name) (\(item.bundleID)), signée par « \(item.signer) »\(item.expires.map { ", expire le \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")")
            // Son IPA est peut-être déjà dans Fichiers : on la rattache pour pouvoir re-signer.
            if let ipa = foundIPAs.first(where: { $0.bundleID == base || $0.bundleID == item.bundleID }) {
                attachIPA(ipa.url, to: app)
            }
        }
        // Désinstallées depuis : plus « sur l'iPhone ». Sans IPA, elles n'ont plus rien à faire ici.
        for i in apps.indices.reversed() where apps[i].onDevice == true && !(apps[i].bundleID.map(onPhone.contains) ?? false) {
            if !apps[i].hasIPA {
                if let icon = apps[i].ipaIconURL { try? FileManager.default.removeItem(at: icon) }
                append("« \(apps[i].name) » n'est plus sur l'iPhone : retirée de la liste.")
                apps.remove(at: i)
            } else {
                apps[i].onDevice = false
                apps[i].installedAt = nil
                apps[i].profileExpiresAt = nil
            }
        }
        LibraryStore.save(apps)
        return added
    }

    private func copyIcon(_ item: DeviceAppItem, from dir: URL) -> String? {
        let source = dir.appendingPathComponent("\(item.bundleID).png")
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        let name = "device-\(UUID().uuidString).png"
        return (try? FileManager.default.copyItem(at: source, to: LibraryStore.directory.appendingPathComponent(name))) != nil ? name : nil
    }

    private func exportSigned(source: URL, name: String, cert: ImportedCertificate?, keep: String?, id: UUID, custom: SideloadedApp? = nil) async {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let dest = FoundIPAStore.signedDirectory.appendingPathComponent("\(safe.isEmpty ? "App" : safe) (signée).ipa")
        try? FileManager.default.removeItem(at: dest)
        let ok = await run(id, needsAccount: cert == nil, needsPairing: cert == nil) {
            self.append("Signature de « \(name) » avec \(cert.map { "le certificat \($0.title)" } ?? "l'identifiant Apple") (sans installer)…")
            var source = source
            if let custom, custom.custom?.isEmpty == false { source = try await self.customized(custom) }
            if let cert {
                _ = try await self.signCustom(source, cert: cert, keep: keep, export: dest)
            } else {
                _ = try await self.signAndInstall(source, reuse: keep.map(Self.baseBundleID), export: dest)
            }
        }
        if ok {
            append("IPA signée : Fichiers › Sur mon iPhone › Solo › Signées › \(dest.lastPathComponent)")
            signedExport = SignedExport(url: dest, name: name)
        }
    }

    /// Re-signe Solo lui-même pour 7 jours de plus. iOS ferme l'app à la fin.
    @discardableResult
    func refreshSelf() async -> Bool {
        let cert = selfCertificate
        return await run(UUID(), needsAccount: cert == nil) {
            await WiFi.prepareTunnel()
            guard await WiFi.canUseTunnel else { throw EngineError(message: WiFi.required) }
            // Remet l'identifiant d'origine : la signature y rajoute l'équipe, comme la première fois.
            // On garde l'identifiant actuel sans le suffixe d'équipe : c'est celui déjà
            // créé sur le compte (même s'il a été emprunté à une autre app), donc pas
            // de nouvel identifiant d'app consommé. Le widget suit (même préfixe).
            let current = Bundle.main.bundleIdentifier ?? ""
            let base = Self.baseBundleID(current)
            let original = Bundle.main.object(forInfoDictionaryKey: "SLBaseBundleIdentifier") as? String
            let wanted = base != current ? base : (original ?? current)
            let copy = try await self.engine.prepareApp(Bundle.main.bundleURL, bundleID: wanted)
            self.append("Re-signature de Solo (\(wanted))… (l'app va se fermer)")
            if let cert {
                _ = try await self.signCustom(copy, cert: cert, keep: current)
            } else {
                _ = try await self.signAndInstall(copy, reuse: base)
            }
        }
    }

    /// Date d'expiration du profil de Solo (lue dans embedded.mobileprovision).
    var selfExpiresAt: Date? { Self.provisioningExpiry }

    private static let provisioningExpiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    /// Vrai si le travail a réussi. `needsAccount` : faux pour un certificat importé.
    /// `needsPairing` : faux quand rien ne passe par le VPN ni par le compte Apple.
    func run(_ id: UUID, needsAccount: Bool = true, needsPairing: Bool = true, _ work: @escaping () async throws -> Void) async -> Bool {
        guard !isBusy else {
            append("Une autre opération est en cours : réessaie quand elle est finie.")
            lastError = "une autre opération est en cours"
            return false
        }
        guard hasPairing || !needsPairing else {
            lastError = String(localized: "Relie d'abord Solo à cet iPhone : Accueil › Pour commencer.")
            append(lastError)
            toolMessage = lastError
            return false
        }
        busyApp = id
        progress = 0
        let task = UIApplication.shared.beginBackgroundTask(withName: "install")
        defer {
            busyApp = nil
            step = ""
            UIApplication.shared.endBackgroundTask(task)
        }
        do {
            if needsAccount { try await ensureLoggedIn() }
            do {
                try await work()
            } catch let refusal where needsAccount && Self.isSessionRefusal(refusal) {
                // Apple refuse parfois la session une fois (-22411, jeton Xcode) : on se
                // reconnecte et on recommence tout seul, une seule fois.
                append("Apple a refusé la session : reconnexion et nouvel essai…")
                loggedIn = false
                try? await Task.sleep(for: .seconds(2))
                try await ensureLoggedIn()
                try await work()
            }
            return true
        } catch {
            report(error)
            lastError = Self.isNetworkCut(error.localizedDescription) ? Self.networkCut : error.localizedDescription
            return false
        }
    }

    var lastError = ""
    /// Après un refus sans VPN : recommencer avec le VPN.
    private var wantsVPN = false

    /// Refus passager d'Apple sur la session développeur (à réessayer après reconnexion).
    static func isSessionRefusal(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.contains("-22411") || text.contains("Failed to get xcode token") || text.contains("cannot be completed at this time")
    }

    func ensureLoggedIn() async throws {
        if loggedIn { return }
        guard let stored = Credentials.email, let password = Credentials.password(for: stored) else {
            tab = 0
            sidePanel = .account
            throw EngineError(message: "Connecte-toi d'abord à ton identifiant Apple.")
        }
        let email = Self.normalize(stored)
        if email != stored {
            // Ancien enregistrement avec majuscules ou espaces : on le corrige.
            Credentials.save(email: email, password: password)
            appleID = email
        }
        try await signIn(email: email, password: password)
    }

    /// `reuse` : identifiant d'app déjà utilisé par cette app, choisi d'office s'il
    /// faut en réutiliser un (sinon la question est posée à chaque re-signature).
    /// `export` : enregistre l'IPA signée là au lieu de l'installer.
    func signAndInstall(_ ipa: URL, reuse: String? = nil, export: URL? = nil) async throws -> (String, String) {
        try await withTunnel(needed: export == nil) { pairing, port in
            try await self.engine.install(ipa: ipa, pairing: pairing, ip: self.deviceIP, port: port,
                                          prompts: self.makePrompts(reuse: reuse), exportTo: export)
        }
    }

    /// Signe avec un certificat importé. Retourne (identifiant, nom, expiration du profil).
    func signCustom(_ ipa: URL, cert: ImportedCertificate, keep: String?, export: URL? = nil) async throws -> (String, String, String) {
        guard let identity = CertificateStore.identity(cert) else {
            throw EngineError(message: "Certificat « \(cert.name) » introuvable : réimporte-le (Compte › Certificats importés).")
        }
        return try await withTunnel(needed: export == nil, pairingNeeded: export == nil) { pairing, port in
            try await self.engine.installCustom(ipa: ipa, identity: identity, bundleID: keep, pairing: pairing, ip: self.deviceIP,
                                                port: port, prompts: self.makePrompts(), exportTo: export)
        }
    }

    /// Lance `work` avec le fichier d'appairage et le port Remote Pairing connu. Si le
    /// tunnel ne répond pas, le port a peut-être changé (redémarrage) : on cherche par Bonjour.
    func withTunnel<T>(needed: Bool = true, pairingNeeded: Bool = true, _ work: (Data, UInt16) async throws -> T) async throws -> T {
        guard let pairing = PairingStore.load() ?? (pairingNeeded ? nil : Data()) else { throw EngineError(message: "Fichier d'appairage absent.") }
        // Sans Wi‑Fi : on tente le VPN loopback intégré avant de renoncer.
        if needed { await WiFi.prepareTunnel() }
        if needed, !WiFi.canUseTunnel { throw EngineError(message: WiFi.required) }
        saveSettings()
        let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "rpPort")) ?? 0
        let known = saved != 0 ? saved : PairingStore.defaultPort(pairing)
        do {
            return try await work(pairing, known)
        } catch let error as EngineError where needed && error.message.contains("Tunnel Remote Pairing") {
            var tried: Set<UInt16> = [known]
            for port in await RemotePairingDiscovery.ports() where !tried.contains(port) {
                tried.insert(port)
                append("Essai du port \(port)…")
                if let result = try? await work(pairing, port) {
                    UserDefaults.standard.set(Int(port), forKey: "rpPort")
                    return result
                }
            }
            throw error
        }
    }

    func report(_ error: Error) {
        let text = error.localizedDescription
        append("Erreur : \(text)")
        if text.contains(WiFi.marker) {
            if UIApplication.shared.applicationState == .active, wifiPrompt == nil { wifiPrompt = WiFiPrompt(queued: nil) }
            return
        }
        if Self.isNetworkCut(text) {
            append("→ " + Self.networkCut)
        } else if text.contains("PermissionDenied") || text.contains("not permitted") {
            append("→ Autorise Solo dans Réglages › Confidentialité et sécurité › Réseau local.")
        } else if text.contains("Tunnel Remote Pairing") {
            append(NetworkMonitor.shared.diagnostic)
            append("→ Vérifie que ton VPN (Clash Mi ou LocalDevVPN) est allumé, avec l'adresse 10.7.0.1. S'il l'est, coupe-le et rallume-le, puis réessaie.")
        } else if text.contains("0xe8008015") || text.contains("valid provisioning profile") {
            append("→ iOS refuse le profil utilisé pour signer : l'iPhone n'est pas dans le profil, le profil ne couvre pas cet identifiant d'app, ou le certificat a été révoqué. Avec un certificat importé, vérifie-le dans Compte › Signé avec ; sinon re-signe avec ton identifiant Apple.")
        } else if text.contains("anisette") || (text.contains("provision") && !text.contains("profile")) {
            append("→ Le serveur anisette est injoignable : un profil DNS, un bloqueur ou un contrôle parental le bloque peut-être. Essaie un autre serveur dans Réglages (ex. https://ani.sidestore.io) ou désactive le filtre.")
        } else if text.contains("503") || text.contains("502") || text.contains("504") || text.contains("Service Temporarily Unavailable") {
            append("→ Les serveurs d'Apple sont momentanément indisponibles (erreur 503). Solo a déjà réessayé plusieurs fois : réessaie dans quelques minutes.")
            loggedIn = false
        } else if text.contains("Vérification de l'appairage") {
            append("→ L'iPhone ne fait plus confiance à ce fichier d'appairage (réinitialisation, mise à jour, autre ordinateur). Recrée-le : Réglages › Relier cet iPhone (iOS 27 ou plus), ou avec gpslocal-pair sur un Mac ou un PC.")
        } else if text.contains("-29004") {
            append("→ " + Self.loginProblem(error))
            loggedIn = false
        } else if text.contains("-20970") || text.contains("-22406") {
            append("→ Apple refuse l'identifiant ou le mot de passe. Vérifie le mot de passe (pas un mot de passe d'app) et l'adresse e-mail complète.")
            loggedIn = false
        } else if text.contains("Connexion à l'identifiant Apple") {
            append("→ Vérifie l'identifiant et le mot de passe dans Compte.")
            loggedIn = false
        } else if text.contains("maximum number of installed apps") {
            append("→ Compte gratuit : 3 apps installées au maximum sur l'iPhone. Supprime de l'écran d'accueil une app installée avec ce compte, puis réessaie.")
        } else if text.contains("identifiant d'app disponible") {
            append("→ Supprime une app de Solo dont tu n'as plus besoin et réinstalle à la place, ou attends la date indiquée.")
        } else if text.contains("Session développeur") {
            loggedIn = false // la session a peut-être expiré : nouvelle connexion au prochain essai
        }
    }

    // MARK: - Questions posées par le cœur

    /// Relie les rappels du cœur Rust (fil d'arrière-plan) à l'interface.
    func makePrompts(reuse: String? = nil) -> EnginePrompts {
        let prompts = EnginePrompts()
        prompts.progress = { [weak self] text, fraction in
            DispatchQueue.main.async {
                if self?.step != text { self?.append("Étape : \(text)"); self?.updateStepChanged(text) }
                self?.step = text
                // Pas plus d'un affichage par pour cent : chaque changement redessine l'écran.
                if let self, abs(self.progress - fraction) >= 0.01 || fraction >= 1 { self.progress = fraction }
            }
        }
        prompts.twoFactor = { [weak self] info in self?.ask(.twoFactor, info) }
        prompts.certificates = { [weak self] list in self?.ask(.certificates, list) }
        prompts.appIDs = { [weak self] list in
            // L'app utilise déjà un identifiant de la liste : on le reprend sans demander.
            if let reuse, list.split(separator: "\n").contains(where: { $0.split(separator: "\t").first.map(String.init) == reuse }) {
                DispatchQueue.main.async { self?.append("Identifiant d'app réutilisé : \(reuse)") }
                return reuse
            }
            // Bascule automatique sur un autre compte Apple qui a encore des identifiants.
            if UserDefaults.standard.bool(forKey: "autoSwitchAccount"), let next = AppModel.nextAccount(after: Credentials.email) {
                DispatchQueue.main.async { self?.pendingAccountSwitch = next }
                return nil
            }
            let answer = self?.ask(.appIDs, list)
            if let answer, answer.hasPrefix("account:") {
                let email = String(answer.dropFirst("account:".count))
                DispatchQueue.main.async { self?.pendingAccountSwitch = email }
                return nil
            }
            return answer
        }
        return prompts
    }

    /// Appelé hors du fil principal : affiche la question et attend la réponse.
    nonisolated func ask(_ kind: Prompt.Kind, _ text: String) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var answer: String?
        DispatchQueue.main.async {
            // En arrière-plan personne ne peut répondre : on annule et on prévient.
            if UIApplication.shared.applicationState == .background {
                self.append("Question \(kind) en arrière-plan : annulée")
                Self.notify("Solo a besoin de toi",
                            kind == .twoFactor ? "Apple demande un code de validation : ouvre Solo et re-signe tes apps."
                                               : "Ouvre Solo pour terminer la re-signature.")
                answer = nil
                semaphore.signal()
                return
            }
            self.append("Question affichée : \(kind)")
            self.prompt = Prompt(kind: kind, text: text) { value in
                DispatchQueue.main.async { self.append(value == nil ? "Réponse : annulé" : "Réponse donnée") }
                answer = value
                semaphore.signal()
            }
        }
        semaphore.wait()
        return answer
    }

    // MARK: - Re-signature automatique

    static let backgroundTaskID = "local.sideloadlocal.refresh"

    enum Trigger: String { case open = "ouverture de l'app", shortcut = "Raccourcis", background = "arrière-plan", manual = "bouton" }

    /// Date à partir de laquelle une app qui expire à `expires` est re-signée.
    func refreshDate(_ expires: Date) -> Date { expires.addingTimeInterval(-Double(refreshDaysBefore) * 86_400) }

    var appsToRefresh: [SideloadedApp] {
        // Solo lui-même est re-signé à part, en dernier.
        apps.filter { app in !isSelf(app) && app.hasIPA && (app.expiresAt.map { refreshDate($0) <= Date() } ?? false) }
    }

    var selfNeedsRefresh: Bool { selfExpiresAt.map { refreshDate($0) <= Date() } ?? false }

    /// Prochaine re-signature prévue (apps installées et Solo).
    var nextAutoRefresh: Date? {
        ([selfExpiresAt] + apps.filter(\.hasIPA).map(\.expiresAt)).compactMap { $0 }.map(refreshDate).min()
    }

    /// Re-signe ce qui expire bientôt, puis Solo lui-même en dernier
    /// (iOS ferme l'app pendant sa propre mise à jour). Vrai si tout a réussi.
    @discardableResult
    func autoRefreshNow(_ trigger: Trigger) async -> Bool {
        if trigger == .open || trigger == .background {
            guard autoRefresh else { return true }
        }
        if trigger == .open, let last = lastAutoAttempt, Date().timeIntervalSince(last) < 15 * 60 { return true }
        guard !autoRunning, !isBusy else { lastAutoSummary = "Une opération est déjà en cours."; return false }
        guard hasPairing, Credentials.email != nil || defaultCertificate != nil || apps.contains(where: { certificate(for: $0) != nil }) else {
            lastAutoSummary = "Importe le fichier d'appairage et connecte ton identifiant Apple d'abord."
            if trigger != .open { append(lastAutoSummary) }
            return false
        }
        let due = appsToRefresh
        // Re-signer Solo ferme l'app, donc arrête la position simulée : jamais tout seul pendant une simulation.
        let selfDue = selfNeedsRefresh && !((trigger == .open || trigger == .background) && GPSModel.shared.isActive)
        // Sans Wi‑Fi (ni VPN allumé pour l'essai en données mobiles), on attend, sans erreur ni notification.
        // À la demande, on tente le VPN loopback intégré ; en tâche de fond, on ne force rien.
        if trigger == .manual || trigger == .shortcut { await WiFi.prepareTunnel() }
        let ready = trigger == .manual || trigger == .shortcut ? WiFi.canUseTunnel : WiFi.tunnelIsLikely
        if (!due.isEmpty || selfDue), !ready {
            lastAutoSummary = String(localized: "En attente du Wi‑Fi : la re-signature se fera dès que l'iPhone sera en Wi‑Fi.")
            if trigger != .open { append(lastAutoSummary) }
            if trigger == .manual || trigger == .shortcut { wifiPrompt = WiFiPrompt(queued: lastAutoSummary) }
            scheduleBackgroundRefresh()
            return false
        }
        guard !due.isEmpty || selfDue else {
            lastAutoSummary = "Rien à re-signer pour l'instant."
            if trigger != .open { append(lastAutoSummary) }
            scheduleBackgroundRefresh()
            return true
        }
        lastAutoAttempt = Date()
        autoRunning = true
        defer { autoRunning = false; scheduleBackgroundRefresh() }
        append("Re-signature automatique (\(trigger.rawValue)) : \(due.count) app(s)\(selfDue ? " + Solo" : "")")

        var done: [String] = []
        for app in due {
            // Toute seule, sans confirmation : seulement avec le VPN.
            guard await install(app, direct: false) else {
                lastAutoSummary = "Échec pour \(app.name) : \(lastError)"
                Self.notify("Re-signature impossible", "\(app.name) : \(lastError)")
                return false
            }
            done.append(app.name)
        }
        lastAutoSummary = done.isEmpty ? "" : "Re-signée(s) : \(done.joined(separator: ", "))."
        if selfDue {
            if UIApplication.shared.applicationState != .active {
                Self.notify("Solo re-signé", (lastAutoSummary + " Solo se met à jour.").trimmingCharacters(in: .whitespaces))
            }
            // Si tout va bien, iOS ferme l'app ici.
            guard await refreshSelf() else {
                lastAutoSummary += " Échec pour Solo : \(lastError)"
                Self.notify("Re-signature de Solo impossible", lastError)
                return false
            }
        } else if UIApplication.shared.applicationState != .active {
            Self.notify("Apps re-signées", lastAutoSummary)
        }
        return true
    }

    /// À appeler au lancement, avant la fin du démarrage de l'app.
    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: nil) { task in
            let work = Task { @MainActor in
                let ok = await AppModel.shared.autoRefreshNow(.background)
                task.setTaskCompleted(success: ok)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    /// Demande à iOS de lancer la re-signature en arrière-plan à la prochaine échéance.
    func scheduleBackgroundRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
        guard autoRefresh, let next = nextAutoRefresh else { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = max(next, Date().addingTimeInterval(15 * 60))
        do { try BGTaskScheduler.shared.submit(request) } catch { append("Arrière-plan non planifié : \(error.localizedDescription)") }
    }

    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    nonisolated static func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }


    // MARK: - Mises à jour depuis GitHub

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Dépôt GitHub (« propriétaire/nom ») : mises à jour et crédits. Dans Info.plist.
    nonisolated static var repository: String {
        Bundle.main.object(forInfoDictionaryKey: "SLUpdateRepository") as? String ?? ""
    }

    /// Auteur affiché dans les crédits : le propriétaire du dépôt GitHub.
    static var author: String { String(repository.split(separator: "/").first ?? "") }

    /// Vrai si `a` est une version plus récente que `b` (1.10 > 1.9, 1.3.1 > 1.3).
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let parse = { (v: String) in v.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let x = parse(a), y = parse(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    var isUpdating: Bool {
        switch updatePhase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    private func logUpdate(_ text: String, error: Bool = false) {
        updateLog.append(UpdateLogLine(text: text, isError: error))
        if updateLog.count > 200 { updateLog.removeFirst(updateLog.count - 200) }
        append((error ? "Mise à jour, erreur : " : "Mise à jour : ") + text)
    }

    /// Regarde la dernière release GitHub. `manual` : bouton « Rechercher » ; sinon au plus
    /// une fois toutes les 6 h (à l'ouverture de l'app).
    func checkForUpdate(manual: Bool = false) async {
        guard !Self.repository.isEmpty, !isUpdating else { return }
        if case .ready = updatePhase { return }
        if !manual, let last = lastUpdateCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
        lastUpdateCheck = Date()
        if manual {
            updatePhase = .checking
            logUpdate("Recherche d'une mise à jour sur GitHub…")
        }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("SideloadLocal/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw EngineError(message: "GitHub a répondu \(status)") }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]],
                  let asset = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }),
                  let link = asset["browser_download_url"] as? String, let ipaURL = URL(string: link), ipaURL.scheme == "https"
            else { throw EngineError(message: "la dernière release n'a pas d'IPA") }
            let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            guard Self.isNewer(version, than: Self.currentVersion) else {
                latestKnownUpdate = nil
                updatePhase = .upToDate
                if manual { logUpdate("Tu as déjà la dernière version (\(Self.currentVersion)).") }
                return
            }
            let update = AppUpdate(version: version, notes: (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                   ipaURL: ipaURL, pageURL: (json["html_url"] as? String).flatMap(URL.init(string:)),
                                   size: asset["size"] as? Int64 ?? (asset["size"] as? Int).map(Int64.init) ?? 0)
            latestKnownUpdate = update
            updatePhase = .available(update)
            logUpdate("Mise à jour disponible : \(Self.currentVersion) → \(version).")
            // Fenêtre une seule fois par version (la bannière verte reste).
            if !manual, UserDefaults.standard.string(forKey: "alertedVersion") != version {
                UserDefaults.standard.set(version, forKey: "alertedVersion")
                updateAlert = update
            }
        } catch {
            if manual {
                updatePhase = .failed("Recherche impossible : \(error.localizedDescription)")
                logUpdate("Recherche impossible : \(error.localizedDescription)", error: true)
            } else {
                append("Recherche de mise à jour : \(error.localizedDescription)")
            }
        }
    }

    /// Versions de Solo publiées sur GitHub, la plus récente d'abord.
    func soloVersions() async throws -> [AppUpdate] {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases?per_page=30")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw EngineError(message: "GitHub a répondu \(status)")
        }
        return list.compactMap { json -> AppUpdate? in
            guard json["draft"] as? Bool != true, let tag = json["tag_name"] as? String,
                  let asset = (json["assets"] as? [[String: Any]])?.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }),
                  let link = asset["browser_download_url"] as? String, let url = URL(string: link), url.scheme == "https" else { return nil }
            return AppUpdate(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")), notes: json["body"] as? String ?? "",
                             ipaURL: url, pageURL: nil, size: (asset["size"] as? NSNumber)?.int64Value ?? 0)
        }
        .sorted { Self.isNewer($0.version, than: $1.version) }
    }

    /// Étape 1 : télécharge l'IPA (barre de progression) et vérifie que c'est Solo.
    func downloadUpdate(_ update: AppUpdate) async {
        guard !isUpdating else { return }
        guard !isBusy else { logUpdate("Une installation est en cours : réessaie quand elle est finie.", error: true); return }
        updatePhase = .downloading(0)
        logUpdate("Téléchargement de Solo \(update.version)…")
        do {
            let delegate = DownloadProgress { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .downloading = self.updatePhase else { return }
                    self.updatePhase = .downloading(fraction)
                }
            }
            let (temp, response) = try await URLSession.shared.download(from: update.ipaURL, delegate: delegate)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw EngineError(message: "GitHub a répondu \(status)") }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("SideloadLocal-\(update.version).ipa")
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: temp, to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
            logUpdate("Téléchargée (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))).")
            let app = try LibraryStore.importIPA(file)
            // Sécurité : on n'installe par-dessus l'app que si c'est bien Solo.
            guard isSelf(app) else {
                try? FileManager.default.removeItem(at: app.ipaURL)
                if let icon = app.ipaIconURL { try? FileManager.default.removeItem(at: icon) }
                throw EngineError(message: "l'IPA téléchargée n'est pas Solo (\(app.sourceBundleID ?? "?"))")
            }
            if let old = downloadedUpdate { try? FileManager.default.removeItem(at: old.ipaURL) }
            downloadedUpdate = app
            logUpdate("Vérifiée : c'est bien Solo. Touche « Redémarrer » pour appliquer.")
            updatePhase = .ready(update)
        } catch {
            updatePhase = .failed("Téléchargement impossible : \(error.localizedDescription)")
            logUpdate("Téléchargement impossible : \(error.localizedDescription)", error: true)
        }
    }

    /// Étape 2 (« Redémarrer ») : signe et installe la nouvelle version par-dessus l'app.
    /// iOS ferme alors l'app ; on la rouvre et la nouvelle version est en place.
    func applyUpdate() async {
        guard case let .ready(update) = updatePhase, let app = downloadedUpdate else { return }
        guard !isBusy else { logUpdate("Une installation est en cours : réessaie quand elle est finie.", error: true); return }
        updatePhase = .installing(update)
        logUpdate("Installation de la version \(update.version)…")
        if await updateSelf(from: app) {
            downloadedUpdate = nil
            logUpdate("Version \(update.version) installée. Redémarrage de Solo…")
            // iOS ferme normalement l'app tout seul ; sinon on la ferme : rouvre-la.
            UserDefaults.standard.synchronize()
            try? await Task.sleep(for: .seconds(1.5))
            exit(0)
        } else {
            downloadedUpdate = nil
            updatePhase = .failed("Installation impossible : \(lastError)")
            logUpdate("Installation impossible : \(lastError)", error: true)
            if lastError.contains("Wi‑Fi") {
                logUpdate("Connecte l'iPhone à un Wi‑Fi, puis touche « Réessayer ».", error: true)
            } else if lastError.contains("Tunnel") || lastError.contains("appairage") {
                logUpdate("Vérifie que ton VPN (Clash Mi ou LocalDevVPN) est allumé, puis réessaie.", error: true)
            }
        }
    }

    /// Ouvre l'écran Mises à jour (réglages de Solo).
    func openUpdates() {
        openSettings()
        showUpdates = true
    }

    func openSettings() {
        tab = 5
        SoloModel.shared.close()
    }

    /// Recommence après un échec.
    func retryUpdate() async {
        if let update = latestKnownUpdate { await downloadUpdate(update) } else { await checkForUpdate(manual: true) }
    }

    /// Appelé par le cœur pendant l'installation : recopie les étapes dans le journal.
    func updateStepChanged(_ step: String) {
        if case .installing = updatePhase { logUpdate(step) }
    }

}

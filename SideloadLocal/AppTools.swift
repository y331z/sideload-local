import SwiftUI
import WidgetKit
import ActivityKit

// MARK: - Plusieurs apps d'un coup

struct BatchProgress: Equatable {
    let title: String
    var index: Int
    let total: Int
    var name: String
    var stopping = false
}

extension AppModel {
    /// Apps re-signées par « Tout re-signer » (Solo passe en dernier).
    var resignableApps: [SideloadedApp] { apps.filter { $0.hasIPA && $0.isInstalled && !isSelf($0) } }

    func updateAll() async {
        let list = appsWithUpdates
        await runBatch(title: String(localized: "Mise à jour des apps"), list) { app in
            guard let update = app.available else { return true }
            return await self.installVersion(update, for: app, explicit: false)
        }
    }

    /// Re-signe toutes les apps installées, puis Solo lui-même (iOS ferme alors l'app).
    func resignAll() async {
        let ok = await runBatch(title: String(localized: "Re-signature des apps"), resignableApps) { app in await self.install(app) }
        if ok { await refreshSelf() }
    }

    /// Vrai si tout a réussi. Un échec n'arrête pas les suivantes, sauf sans Wi‑Fi.
    @discardableResult
    private func runBatch(title: String, _ list: [SideloadedApp], _ work: (SideloadedApp) async -> Bool) async -> Bool {
        guard batch == nil, !isBusy else { return false }
        guard WiFi.canUseTunnel || list.allSatisfy({ usesDirect(certificate(for: $0)) }) else { wifiPrompt = WiFiPrompt(queued: nil); return false }
        guard !list.isEmpty else { return true }
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        batch = BatchProgress(title: title, index: 0, total: list.count, name: "")
        append("\(title) : \(list.count) app(s).")
        var failed: [String] = []
        var stopped = false
        for (n, item) in list.enumerated() {
            if batch?.stopping == true { stopped = true; break }
            batch?.index = n + 1
            batch?.name = item.name
            // Version à jour de la fiche : elle a pu changer pendant les installations précédentes.
            guard let app = apps.first(where: { $0.id == item.id }) else { continue }
            if await !work(app) {
                failed.append("\(app.name) : \(lastError)")
                if lastError.contains(WiFi.marker) { stopped = true; break }
            }
        }
        batch = nil
        if !failed.isEmpty {
            toolMessage = String(localized: "\(list.count - failed.count) app(s) sur \(list.count) terminée(s).") + "\n" + failed.joined(separator: "\n")
        }
        return failed.isEmpty && !stopped
    }
}

/// Avancée de l'ensemble, en haut de l'onglet Apps.
struct BatchBanner: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let batch = model.batch {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(batch.title).font(.subheadline.bold())
                        Spacer()
                        Text("\(batch.index) sur \(batch.total)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(1, (Double(max(0, batch.index - 1)) + model.progress) / Double(max(1, batch.total))))
                    HStack {
                        Text([batch.name, model.step].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button(batch.stopping ? "Arrêt après cette app…" : "Arrêter") { model.batch?.stopping = true }
                            .font(.caption).buttonStyle(.borderless).disabled(batch.stopping)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}

// MARK: - Données d'une app

struct DataBackup: Codable, Identifiable, Hashable {
    var id = UUID()
    var file: String
    var bundleID: String
    var appName: String
    var date: Date
    var size: Int64
    /// Faite toute seule juste avant une restauration.
    var automatic: Bool

    var url: URL { DataBackupStore.directory.appendingPathComponent(file) }
}

/// « 2026-12-22 14.05.09 », pour les noms de fichiers.
func fileStamp() -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH.mm.ss"
    return format.string(from: Date())
}

enum DataBackupStore {
    /// Visible dans Fichiers › Sur mon iPhone › Solo › Données.
    static var directory: URL {
        let url = FoundIPAStore.documents.appendingPathComponent("Données", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var index: URL { directory.appendingPathComponent(".index.json") }

    static func load() -> [DataBackup] {
        guard let data = try? Data(contentsOf: index), let list = try? JSONDecoder().decode([DataBackup].self, from: data) else { return [] }
        // Supprimée dans Fichiers : elle disparaît de la liste.
        return list.filter { FileManager.default.fileExists(atPath: $0.url.path) }
    }

    static func save(_ list: [DataBackup]) {
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: index, options: .atomic) }
    }
}

extension AppModel {
    func dataBackups(for app: SideloadedApp) -> [DataBackup] {
        // Sans l'équipe : la même app signée avec un autre compte retrouve ses sauvegardes.
        let base = app.bundleID.map(Self.baseBundleID)
        return dataBackups.filter { Self.baseBundleID($0.bundleID) == base }.sorted { $0.date > $1.date }
    }

    @discardableResult
    func backupData(of app: SideloadedApp, automatic: Bool = false) async -> Bool {
        guard let bundleID = app.bundleID else { return false }
        let safe = app.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let file = "\(safe) \(fileStamp()).zip"
        let url = DataBackupStore.directory.appendingPathComponent(file)
        let ok = await run(app.id, needsAccount: false) {
            self.append("Sauvegarde des données de « \(app.name) »…")
            try await self.withTunnel { pairing, port in
                try await self.engine.appData(bundleID: bundleID, file: url, restore: false, pairing: pairing, ip: self.deviceIP, port: port, prompts: self.makePrompts())
            }
        }
        if ok {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            dataBackups.append(DataBackup(file: file, bundleID: bundleID, appName: app.name, date: Date(), size: Int64(size), automatic: automatic))
            DataBackupStore.save(dataBackups)
            if !automatic { toolMessage = String(localized: "Données de « \(app.name) » sauvegardées. Tu les retrouves dans Fichiers › Sur mon iPhone › Solo › Données.") }
        } else if !lastError.contains(WiFi.marker) {
            toolMessage = String(localized: "Sauvegarde impossible : \(lastError)")
        }
        return ok
    }

    /// Remplace les données actuelles, après en avoir fait une copie de sécurité.
    func restoreData(_ backup: DataBackup, to app: SideloadedApp) async {
        guard let bundleID = app.bundleID else { return }
        guard await backupData(of: app, automatic: true) else { return }
        let ok = await run(app.id, needsAccount: false) {
            self.append("Restauration des données de « \(app.name) » (\(backup.date.formatted()))…")
            try await self.withTunnel { pairing, port in
                try await self.engine.appData(bundleID: bundleID, file: backup.url, restore: true, pairing: pairing, ip: self.deviceIP, port: port, prompts: self.makePrompts())
            }
        }
        toolMessage = ok ? String(localized: "Données de « \(app.name) » restaurées. Ouvre l'app pour vérifier.")
                         : String(localized: "Restauration interrompue : \(lastError)\nTes données d'avant sont dans la sauvegarde automatique : restaure-la si l'app a un problème.")
    }

    func deleteBackup(_ backup: DataBackup) {
        try? FileManager.default.removeItem(at: backup.url)
        dataBackups.removeAll { $0.id == backup.id }
        DataBackupStore.save(dataBackups)
    }
}

struct DataBackupsView: View {
    @EnvironmentObject private var model: AppModel
    let appID: UUID
    @State private var restoring: DataBackup?

    private var app: SideloadedApp? { model.apps.first { $0.id == appID } }

    var body: some View {
        List {
            if let app {
                Section {
                    Button { Task { await model.backupData(of: app) } } label: { Label("Sauvegarder maintenant", systemImage: "tray.and.arrow.down") }
                        .disabled(model.isBusy)
                    if model.busyApp == app.id { ProgressView(value: model.progress) { Text(model.step).font(.caption) } }
                } footer: { InfoNote {
                    Text("Copie les documents et réglages de l'app (comptes connectés dans l'app exclus : iOS les garde à part). Ferme l'app avant de sauvegarder ou de restaurer. Marche seulement avec une signature de développement, comme ton identifiant Apple. Les sauvegardes ne sont pas chiffrées.")
                } }
                let list = model.dataBackups(for: app)
                Section("Sauvegardes") {
                    if list.isEmpty { Text("Aucune sauvegarde.").foregroundStyle(.secondary) }
                    ForEach(list) { backup in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(backup.date.formatted(date: .abbreviated, time: .shortened))
                                Text((backup.automatic ? String(localized: "Automatique") + " · " : "") + ByteCountFormatter.string(fromByteCount: backup.size, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShareLink(item: backup.url) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless)
                            Button("Restaurer") { restoring = backup }.buttonStyle(.bordered).controlSize(.small).disabled(model.isBusy)
                        }
                    }
                    .onDelete { $0.map { list[$0] }.forEach(model.deleteBackup) }
                }
            }
        }
        .navigationTitle("Données de l'app")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remplacer les données actuelles ?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
                            titleVisibility: .visible, presenting: restoring) { backup in
            Button("Restaurer", role: .destructive) { if let app { Task { await model.restoreData(backup, to: app) } } }
        } message: { _ in Text("Ferme d'abord l'app. Ses données actuelles sont sauvegardées avant d'être remplacées.") }
    }
}

// MARK: - JIT

enum DeveloperImage {
    private static let base = URL(string: "https://github.com/doronz88/DeveloperDiskImage/raw/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/")!
    static var directory: URL {
        let url = appSupport.appendingPathComponent("DDI", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func download() async throws {
        for name in ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"] {
            let destination = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            let (temp, response) = try await URLSession.shared.download(from: base.appendingPathComponent(name))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError(message: String(localized: "Téléchargement de l'image développeur impossible.")) }
            try FileManager.default.moveItem(at: temp, to: destination)
        }
    }
}

extension AppModel {
    /// Ouvre l'app avec JIT (utile aux émulateurs). À refaire à chaque ouverture de l'app.
    func openWithJIT(_ app: SideloadedApp) async {
        guard let bundleID = app.bundleID else { return }
        let ok = await run(app.id, needsAccount: false) {
            self.append("JIT pour « \(app.name) »…")
            try await self.withTunnel { pairing, port in
                let start = { try await self.engine.enableJIT(bundleID: bundleID, imageDirectory: DeveloperImage.directory, pairing: pairing,
                                                              ip: self.deviceIP, port: port, prompts: self.makePrompts()) }
                do { try await start() } catch let error as EngineError where error.message == "IMAGE" {
                    self.step = String(localized: "Téléchargement de l'image développeur d'Apple…")
                    try await DeveloperImage.download()
                    try await start()
                }
            }
        }
        if ok { append("JIT activé pour « \(app.name) ».") } else if !lastError.contains(WiFi.marker) {
            toolMessage = String(localized: "JIT impossible : \(lastError)")
        }
    }
}

// MARK: - Widget et Dynamic Island

/// Activité en direct (écran verrouillé, Dynamic Island) pendant une installation.
@MainActor
enum LiveProgress {
    private static var activity: Activity<SigningActivity>?

    static func show(_ state: SigningActivity.ContentState) {
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))
        if let activity {
            Task { await activity.update(content) }
        } else if ActivityAuthorizationInfo().areActivitiesEnabled, UIApplication.shared.applicationState == .active {
            activity = try? Activity.request(attributes: SigningActivity(), content: content)
        }
    }

    static var isAvailable: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    static func end() {
        guard let current = activity else { return }
        activity = nil
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }

    /// iOS ferme l'app quand elle se met à jour elle-même : l'activité restait affichée.
    static func endOrphans() {
        for old in Activity<SigningActivity>.activities { Task { await old.end(nil, dismissalPolicy: .immediate) } }
    }
}

extension AppModel {
    func activityChanged() {
        reportedProgress = progress
        guard let id = busyApp, !step.isEmpty else {
            // Entre deux apps d'une même série, l'activité reste affichée.
            if busyApp == nil, batch == nil { LiveProgress.end() }
            return
        }
        let name = apps.first { $0.id == id }?.name ?? "Solo"
        LiveProgress.show(.init(appName: name, step: step, progress: min(1, max(0, progress)),
                                count: batch.map { String(localized: "\($0.index) sur \($0.total)") } ?? ""))
    }

    /// Donne au widget la date d'expiration de chaque app installée.
    func publishWidget() {
        var items = apps.filter { $0.isInstalled && !isSelf($0) }.compactMap { app in
            app.expiresAt.map { WidgetSnapshot.Item(id: app.id.uuidString, name: app.name, expires: $0) }
        }
        if let date = selfExpiresAt { items.append(.init(id: "self", name: "Solo", expires: date)) }
        guard items != lastWidgetItems else { return }
        lastWidgetItems = items
        if WidgetSnapshot(items: items, updated: Date()).save() { WidgetCenter.shared.reloadAllTimelines() }
    }
}

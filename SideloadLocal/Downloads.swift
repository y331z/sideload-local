import SwiftUI

/// Téléchargement d'une IPA depuis une source : file d'attente, pause, reprise.
struct DownloadItem: Codable, Identifiable, Hashable {
    enum State: String, Codable { case waiting, running, paused, failed, done }

    var id = UUID()
    var name: String
    var bundleID: String
    var iconURL: URL?
    var version: AvailableVersion
    /// Nil pour un lien direct vers une .ipa : pas de mises à jour.
    var source: UpdateSource?
    var state: State = .waiting
    var received: Int64 = 0
    var total: Int64 = 0
    var error: String?
    /// Nom complet dans la source, avec le tweak.
    var variant: String?

    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
}

/// Télécharge avec une session d'arrière-plan : iOS continue même si l'app est fermée.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()
    nonisolated static let sessionID = "local.sideloadlocal.downloads"
    /// Téléchargements en même temps.
    private static let limit = 2

    @Published private(set) var items: [DownloadItem] = []
    /// Appelé par iOS quand il relance l'app pour finir un téléchargement.
    var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    /// Fichiers Telegram : lus par Solo elle-même, donc seulement quand l'app est ouverte.
    private var telegram: [UUID: (attempt: UUID, task: Task<Void, Never>)] = [:]

    private static var directory: URL {
        let url = appSupport.appendingPathComponent("Telechargements", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var index: URL { directory.appendingPathComponent("liste.json") }
    private static func partURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).telegram") }
    private static func resumeURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).reprise") }
    private nonisolated static func fileURL(_ id: UUID) -> URL {
        appSupport.appendingPathComponent("Telechargements", isDirectory: true).appendingPathComponent("\(id.uuidString).ipa")
    }

    override private init() {
        super.init()
        if let data = try? Data(contentsOf: Self.index), let list = try? JSONDecoder().decode([DownloadItem].self, from: data) { items = list }
        reconnect()
    }

    /// Retrouve les téléchargements qu'iOS a continués sans l'app.
    private func reconnect() {
        session.getAllTasks { [weak self] running in
            Task { @MainActor in
                guard let self else { return }
                for task in running.compactMap({ $0 as? URLSessionDownloadTask }) {
                    guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)), self.items.contains(where: { $0.id == id }) else { task.cancel(); continue }
                    if self.tasks[id] == nil { self.tasks[id] = task }
                }
                for item in self.items where item.state == .running && self.tasks[item.id] == nil && self.telegram[item.id] == nil {
                    // Fini pendant que l'app était fermée, ou perdu : on repart du bon endroit.
                    if FileManager.default.fileExists(atPath: Self.fileURL(item.id).path) { self.finish(item.id) } else { self.set(item.id) { $0.state = .waiting } }
                }
                self.startNext()
            }
        }
    }

    var active: [DownloadItem] { items.filter { $0.state != .done } }

    func item(for bundleID: String) -> DownloadItem? { items.last { $0.bundleID == bundleID && $0.state != .done } }

    // MARK: Actions

    /// `title` : nom donné à l'app dans la bibliothèque.
    func add(_ item: StoreApp, version: AvailableVersion, title: String) {
        let app = item.app
        guard self.item(for: app.bundleID) == nil else { return }
        items.append(DownloadItem(name: title, bundleID: app.bundleID, iconURL: app.iconURL, version: version,
                                  source: item.updateSource, total: version.size, variant: StoreModel.shared.variantName(item)))
        AppModel.shared.append("Téléchargement ajouté : \(app.name) \(version.version) (\(item.sourceName))")
        startNext()
    }

    func pause(_ id: UUID) {
        set(id) { $0.state = .paused }
        telegram[id]?.task.cancel()
        if let task = tasks.removeValue(forKey: id) {
            task.cancel { data in
                Task { @MainActor in
                    if let data { try? data.write(to: Self.resumeURL(id), options: .atomic) }
                    self.startNext()
                }
            }
        }
        startNext()
    }

    func resume(_ id: UUID) {
        set(id) { $0.state = .waiting; $0.error = nil }
        startNext()
    }

    func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        if let running = telegram.removeValue(forKey: id) {
            running.task.cancel()
            Task { await running.task.value; try? FileManager.default.removeItem(at: Self.partURL(id)) }
        }
        try? FileManager.default.removeItem(at: Self.partURL(id))
        try? FileManager.default.removeItem(at: Self.resumeURL(id))
        try? FileManager.default.removeItem(at: Self.fileURL(id))
        items.removeAll { $0.id == id }
        save()
        startNext()
    }

    func clearDone() {
        items.removeAll { $0.state == .done }
        save()
    }

    // MARK: Interne

    private func set(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: Self.index, options: .atomic) }
    }

    private func startNext() {
        while items.filter({ $0.state == .running }).count < Self.limit, let next = items.first(where: { $0.state == .waiting }) {
            if next.version.telegram != nil { startTelegram(next); continue }
            let resume = Self.resumeURL(next.id)
            let task: URLSessionDownloadTask
            if let data = try? Data(contentsOf: resume) {
                task = session.downloadTask(withResumeData: data)
                try? FileManager.default.removeItem(at: resume)
            } else {
                task = session.downloadTask(with: next.version.url)
            }
            task.taskDescription = next.id.uuidString
            tasks[next.id] = task
            set(next.id) { $0.state = .running }
            task.resume()
        }
    }

    /// Reprend là où le fichier s'est arrêté.
    private func startTelegram(_ item: DownloadItem) {
        let id = item.id, attempt = UUID(), previous = telegram[id]?.task, part = Self.partURL(item.id)
        set(id) { $0.state = .running }
        // iOS laisse quelques secondes de plus si on quitte l'app pendant le téléchargement.
        let extra = ExtraTime()
        let task = Task {
            // Un essai mis en pause peut encore écrire dans le même fichier.
            await previous?.value
            defer { extra.end() }
            do {
                try Task.checkCancellation()
                try await TelegramModel.shared.download(item.version.url, to: part) { received, total in
                    Task { @MainActor in DownloadManager.shared.advance(id, attempt, received, total) }
                }
                guard telegram[id]?.attempt == attempt, !Task.isCancelled else { return }
                telegram[id] = nil
                try? FileManager.default.removeItem(at: Self.fileURL(id))
                try FileManager.default.moveItem(at: part, to: Self.fileURL(id))
                finish(id)
            } catch {
                guard telegram[id]?.attempt == attempt, items.first(where: { $0.id == id })?.state == .running else { return }
                telegram[id] = nil
                fail(id, error.localizedDescription)
            }
        }
        telegram[id] = (attempt, task)
    }

    private func advance(_ id: UUID, _ attempt: UUID, _ received: Int64, _ total: Int64) {
        guard telegram[id]?.attempt == attempt, let i = items.firstIndex(where: { $0.id == id }), items[i].state == .running else { return }
        // Une centaine de mises à jour de l'écran par fichier, au plus.
        guard received >= items[i].received + total / 100 || received < items[i].received || received == total else { return }
        items[i].received = received
        if total > 0 { items[i].total = total }
    }

    /// Vérifie l'IPA puis l'ajoute à « Mes apps », sans l'installer.
    private func finish(_ id: UUID) {
        // Annule un éventuel deuxième essai du même fichier (relance de l'app au mauvais moment).
        tasks.removeValue(forKey: id)?.cancel()
        guard let item = items.first(where: { $0.id == id }), item.state != .done else { return }
        do {
            try AppModel.shared.adoptDownload(Self.fileURL(id), item: item)
            set(id) { $0.state = .done; $0.error = nil }
            if UIApplication.shared.applicationState != .active {
                AppModel.notify(String(localized: "Téléchargement terminé"), String(localized: "\(item.name) est dans Mes apps, prête à installer."))
            }
        } catch {
            fail(id, error.localizedDescription)
        }
        startNext()
    }

    private func fail(_ id: UUID, _ text: String) {
        tasks[id] = nil
        try? FileManager.default.removeItem(at: Self.fileURL(id))
        set(id) { $0.state = .failed; $0.error = text }
        if let item = items.first(where: { $0.id == id }) { AppModel.shared.append("Téléchargement de « \(item.name) » : \(text)") }
        startNext()
    }
}

/// Quelques secondes d'activité en plus après avoir quitté l'app. Il faut les rendre à temps, sinon iOS ferme l'app.
@MainActor
private final class ExtraTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() { id = UIApplication.shared.beginBackgroundTask(withName: "Telegram") { [weak self] in MainActor.assumeIsolated { self?.end() } } }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// iOS appelle ces fonctions sur le fil principal (delegateQueue: .main).
extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        MainActor.assumeIsolated {
            guard let i = items.firstIndex(where: { $0.id == id }), items[i].state == .running else { return }
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : items[i].version.size
            // Pas plus d'une centaine de mises à jour de l'écran par fichier.
            guard total <= 0 || totalBytesWritten - items[i].received > total / 100 || totalBytesWritten < items[i].received else { return }
            items[i].received = totalBytesWritten
            items[i].total = total
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        // Le fichier temporaire disparaît dès la fin de cette fonction : on le déplace ici.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let file = Self.fileURL(id)
        var problem: String?
        if (200..<300).contains(status) {
            try? FileManager.default.removeItem(at: file)
            do { try FileManager.default.moveItem(at: location, to: file) } catch { problem = error.localizedDescription }
        } else {
            problem = "\(downloadTask.originalRequest?.url?.host ?? "serveur") a répondu \(status)"
        }
        MainActor.assumeIsolated { if let problem { fail(id, problem) } else { finish(id) } }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        MainActor.assumeIsolated {
            // Mis en pause ou annulé par l'utilisateur : ce n'est pas un échec.
            // (Ou un ancien essai, déjà remplacé par un nouveau.)
            guard let item = items.first(where: { $0.id == id }), item.state == .running, tasks[id]?.taskIdentifier == task.taskIdentifier else { return }
            if let resume { try? resume.write(to: Self.resumeURL(id), options: .atomic) }
            fail(id, error.localizedDescription)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            backgroundCompletion?()
            backgroundCompletion = nil
        }
    }
}

/// Reçoit d'iOS la fin des téléchargements faits en arrière-plan.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = DownloadManager.shared
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.sessionID else { completionHandler(); return }
        DownloadManager.shared.backgroundCompletion = completionHandler
    }
}

extension AppModel {
    func adoptDownload(_ file: URL, item: DownloadItem) throws {
        guard let details = readIPADetails(file, iconURL: nil) else { throw EngineError(message: String(localized: "Le fichier téléchargé n'est pas une IPA lisible.")) }
        // Une source annonce l'identifiant de ses apps ; un lien direct ou GitHub, non.
        guard item.source?.kind != .altstore || details.bundleID == item.bundleID else {
            throw EngineError(message: String(localized: "Ce n'est pas l'app annoncée par la source (\(details.bundleID)) : rien n'est ajouté."))
        }
        if item.version.telegram != nil {
            StoreModel.shared.identify(item.version.url, bundleID: details.bundleID, name: details.name, version: details.version, files: details.fingerprint)
        }
        var app = try LibraryStore.adopt(file, name: item.name)
        app.source = item.source
        app.variant = item.variant
        app.sourceVersion = item.version.version.isEmpty ? nil : item.version.version
        if let i = apps.firstIndex(where: { !$0.hasIPA && $0.sourceBundleID == app.sourceBundleID && $0.custom?.isCopy != true }) {
            attach(app, to: i)
            apps[i].source = app.source
            apps[i].variant = app.variant
            apps[i].sourceVersion = app.sourceVersion
            LibraryStore.save(apps)
        } else if let existing = apps.first(where: { isSameApp($0, app) }) {
            duplicate = DuplicateImport(new: app, existing: existing)
        } else {
            apps.insert(app, at: 0)
            LibraryStore.save(apps)
            append("« \(app.name) » \(app.displayVersion ?? "") ajoutée à Mes apps (pas encore installée).")
        }
    }
}

// MARK: - Écran

struct DownloadsView: View {
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        List {
            if manager.items.isEmpty {
                ContentUnavailableView("Aucun téléchargement", systemImage: "arrow.down.circle", description: Text("Touche « Obtenir » dans le Store."))
            }
            ForEach(manager.items) { item in
                HStack(spacing: 12) {
                    RemoteIcon(url: item.iconURL, size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.subheadline.bold()).lineLimit(1)
                        if item.state == .running || item.state == .paused { ProgressView(value: item.fraction) }
                        Text(caption(item)).font(.caption).foregroundStyle(item.state == .failed ? .red : .secondary).lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    switch item.state {
                    case .running, .waiting:
                        Button { manager.pause(item.id) } label: { Image(systemName: "pause.circle.fill").font(.title2) }.accessibilityLabel("Pause")
                    case .paused, .failed:
                        Button { manager.resume(item.id) } label: { Image(systemName: item.state == .failed ? "arrow.clockwise.circle.fill" : "play.circle.fill").font(.title2) }
                            .accessibilityLabel("Reprendre")
                    case .done:
                        Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
                    }
                }
                .buttonStyle(.borderless)
                .swipeActions { Button("Supprimer", role: .destructive) { manager.cancel(item.id) } }
            }
        }
        .navigationTitle("Téléchargements")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if manager.items.contains(where: { $0.state == .done }) { Button("Effacer") { manager.clearDone() } } }
    }

    private func caption(_ item: DownloadItem) -> String {
        let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        switch item.state {
        case .waiting: return String(localized: "En attente")
        case .running: return item.total > 0 ? String(localized: "\(size(item.received)) sur \(size(item.total))") : size(item.received)
        case .paused: return String(localized: "En pause")
        case .failed: return item.error ?? String(localized: "Échec")
        case .done: return String(localized: "Dans Mes apps, pas encore installée")
        }
    }
}

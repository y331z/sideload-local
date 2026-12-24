import SwiftUI
import UniformTypeIdentifiers

/// Sauvegarde de Solo : apps, sources et réglages. Jamais les mots de passe,
/// les certificats ni le fichier d'appairage.
struct LibraryBackupInfo: Codable {
    var format = 1
    var version: String
    var date: Date
    var apps: [SideloadedApp]
    var sources: [String]
    var withIPA: Bool
    /// Réglages simples (thème, couleur, re-signature…).
    var strings: [String: String]
    var flags: [String: Bool]
    var numbers: [String: Int]
}

enum LibraryBackup {
    private static let stringKeys = ["theme", "accent", "anisette", "ip", "travelMode", SoloTool.startKey, StoreView.startKey, AppPageStyle.key, "installProgress"]
    private static let flagKeys = ["autoRefresh", "autoSwitchAccount", "liquidGlass", "reduceAnimations", "realistic"]
    private static let numberKeys = ["refreshDaysBefore"]

    /// Crée l'archive dans un dossier temporaire. Appelé hors du fil principal.
    static func create(apps: [SideloadedApp], sources: [String], withIPA: Bool) throws -> URL {
        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("sauvegarde", isDirectory: true)
        try? files.removeItem(at: work)
        let content = work.appendingPathComponent("contenu", isDirectory: true)
        try files.createDirectory(at: content.appendingPathComponent("IPA/Tweaks"), withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let info = LibraryBackupInfo(
            version: AppModel.currentVersion, date: Date(), apps: apps, sources: sources, withIPA: withIPA,
            strings: stringKeys.reduce(into: [:]) { $0[$1] = defaults.string(forKey: $1) },
            flags: flagKeys.reduce(into: [:]) { $0[$1] = defaults.object(forKey: $1) as? Bool },
            numbers: numberKeys.reduce(into: [:]) { $0[$1] = defaults.object(forKey: $1) as? Int })
        try JSONEncoder().encode(info).write(to: content.appendingPathComponent("sauvegarde.json"))
        for app in apps {
            var names = [app.iconFile, app.custom?.iconFile].compactMap { $0 }
            if withIPA { names += [app.fileName, app.previousFileName ?? ""] }
            names += (app.custom?.tweaks ?? []).map { "Tweaks/\($0.file)" }
            for name in names where !name.isEmpty {
                let source = LibraryStore.directory.appendingPathComponent(name)
                guard files.fileExists(atPath: source.path) else { continue }
                let target = content.appendingPathComponent("IPA").appendingPathComponent(name)
                // Lien plutôt que copie : pas de place prise en double.
                do { try files.linkItem(at: source, to: target) } catch { try files.copyItem(at: source, to: target) }
            }
        }
        let result = work.appendingPathComponent("Solo \(fileStamp()).zip")
        try archive(content, result, extract: false)
        try? files.removeItem(at: content)
        return result
    }

    /// Extrait et vérifie une sauvegarde. Appelé hors du fil principal.
    static func open(_ url: URL) throws -> (LibraryBackupInfo, URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("restauration", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // Dans iCloud Drive, le fichier n'est peut-être pas encore téléchargé : iOS l'attend ici.
        var failure: Error?
        var coordination: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &coordination) { ready in
            do { try archive(work, ready, extract: true) } catch { failure = error }
        }
        if let error = failure ?? coordination { throw error }
        guard let data = try? Data(contentsOf: work.appendingPathComponent("sauvegarde.json")),
              let info = try? JSONDecoder().decode(LibraryBackupInfo.self, from: data) else {
            try? FileManager.default.removeItem(at: work)
            throw EngineError(message: String(localized: "Ce fichier n'est pas une sauvegarde de Solo."))
        }
        return (info, work)
    }

    static func apply(_ info: LibraryBackupInfo) {
        let defaults = UserDefaults.standard
        for key in stringKeys { if let value = info.strings[key] { defaults.set(value, forKey: key) } }
        for key in flagKeys { if let value = info.flags[key] { defaults.set(value, forKey: key) } }
        for key in numberKeys { if let value = info.numbers[key] { defaults.set(value, forKey: key) } }
    }
}

extension AppModel {
    func makeBackup(withIPA: Bool) async throws -> URL {
        let apps = apps, sources = SourceStore.userSources
        let url = try await Task.detached(priority: .userInitiated) { try LibraryBackup.create(apps: apps, sources: sources, withIPA: withIPA) }.value
        append("Sauvegarde de Solo créée (\(apps.count) app(s)).")
        return url
    }

    /// Ajoute le contenu de la sauvegarde à ce qui est déjà là : rien n'est effacé.
    func restoreBackup(_ url: URL) async throws -> String {
        guard !isBusy else { throw EngineError(message: String(localized: "Une autre opération est en cours.")) }
        let (info, folder) = try await Task.detached(priority: .userInitiated) { try LibraryBackup.open(url) }.value
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = FileManager.default
        /// Déplace un fichier de la sauvegarde. Seuls de simples noms de fichiers sont acceptés.
        func bring(_ name: String, tweak: Bool = false) -> Bool {
            guard !name.isEmpty, name == (name as NSString).lastPathComponent, name != "..", name != "." else { return false }
            let source = folder.appendingPathComponent(tweak ? "IPA/Tweaks" : "IPA").appendingPathComponent(name)
            let target = (tweak ? AppCustomization.tweaksDirectory : LibraryStore.directory).appendingPathComponent(name)
            if files.fileExists(atPath: target.path) { return true }
            return (try? files.moveItem(at: source, to: target)) != nil
        }
        var added = 0, missing = 0
        for var app in info.apps where !apps.contains(where: { $0.id == app.id || ($0.bundleID != nil && $0.bundleID == app.bundleID) || isSameApp($0, app) }) {
            if !bring(app.fileName) { app.fileName = ""; missing += 1 }
            if let name = app.previousFileName, !bring(name) { app.previousFileName = nil; app.previousVersion = nil }
            if let name = app.iconFile, !bring(name) { app.iconFile = nil }
            if var custom = app.custom {
                if let name = custom.iconFile, !bring(name) { custom.iconFile = nil }
                custom.tweaks = custom.tweaks.filter { bring($0.file, tweak: true) }
                app.custom = custom
            }
            // Le certificat n'est pas dans la sauvegarde : retour à l'identifiant Apple s'il manque ici.
            if app.signer != nil, app.signer != "apple", certificate(key: app.signer) == nil { app.signer = nil }
            apps.append(app)
            added += 1
        }
        LibraryStore.save(apps)
        info.sources.forEach(addUserSource)
        LibraryBackup.apply(info)
        let defaults = UserDefaults.standard
        if let value = defaults.object(forKey: "autoRefresh") as? Bool { autoRefresh = value }
        if let value = defaults.object(forKey: "refreshDaysBefore") as? Int { refreshDaysBefore = value }
        if let value = defaults.object(forKey: "autoSwitchAccount") as? Bool { autoSwitchAccount = value }
        if let value = defaults.string(forKey: "ip") { deviceIP = value }
        if let value = defaults.string(forKey: "anisette") { anisetteURL = value }
        saveSettings()
        append("Sauvegarde restaurée : \(added) app(s), \(info.sources.count) source(s).")
        var text = String(localized: "\(added) app(s) et \(info.sources.count) source(s) retrouvées.")
        if missing > 0 { text += "\n" + String(localized: "\(missing) app(s) sans IPA : ajoute-la depuis leur fiche.") }
        return text
    }
}

struct LibraryBackupView: View {
    @EnvironmentObject private var model: AppModel
    @State private var withIPA = true
    @State private var working = false
    @State private var file: URL?
    @State private var saving = false
    @State private var opening = false
    @State private var message: String?

    private var size: Int64 {
        model.apps.flatMap { [$0.ipaURL, $0.previousURL].compactMap { $0 } }.reduce(0) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Inclure les IPA", isOn: $withIPA)
                if withIPA { LabeledContent("Taille", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                Button { create() } label: {
                    HStack {
                        Label("Sauvegarder…", systemImage: "externaldrive.badge.icloud")
                        Spacer()
                        if working { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(working || model.isBusy)
            } header: { Text("Sauvegarder") } footer: { InfoNote {
                Text("Tes apps, tes sources et tes réglages dans un seul fichier, à ranger dans Fichiers ou iCloud Drive. Tes mots de passe, tes certificats et le fichier d'appairage n'y sont jamais.")
            } }
            Section {
                Button { opening = true } label: { Label("Restaurer une sauvegarde…", systemImage: "arrow.counterclockwise") }
                    .disabled(working || model.isBusy)
            } header: { Text("Restaurer") } footer: { InfoNote {
                Text("Les apps et sources de la sauvegarde s'ajoutent à celles déjà là. Rien n'est effacé.")
            } }
        }
        .navigationTitle("Sauvegarde")
        .navigationBarTitleDisplayMode(.inline)
        .fileMover(isPresented: $saving, file: file) { result in
            if case .success = result { message = String(localized: "Sauvegarde enregistrée.") }
            clean()
        } onCancellation: { clean() }
        .background {
            // Deux sélecteurs sur la même vue se gênent : celui-ci est posé à part.
            Color.clear.fileImporter(isPresented: $opening, allowedContentTypes: [.zip]) { result in
                if case let .success(url) = result { restore(url) }
            }
        }
        .alert("Sauvegarde", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func create() {
        working = true
        Task {
            defer { working = false }
            do { file = try await model.makeBackup(withIPA: withIPA); saving = true } catch { message = error.localizedDescription }
        }
    }

    private func restore(_ url: URL) {
        working = true
        Task {
            defer { working = false }
            do { message = try await model.restoreBackup(url) } catch { message = error.localizedDescription }
        }
    }

    private func clean() {
        if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        file = nil
    }
}

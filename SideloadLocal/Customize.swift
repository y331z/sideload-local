import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Changements faits à une app avant de la signer. L'IPA d'origine n'est jamais modifiée.
struct AppCustomization: Codable, Hashable {
    struct Tweak: Codable, Hashable, Identifiable {
        var id: String { file }
        /// Nom du fichier dans le dossier des tweaks.
        var file: String
        /// Nom d'origine (« MonTweak.deb »).
        var name: String
    }

    var name: String?
    var bundleID: String?
    var minimumOS: String?
    /// Icône choisie (PNG), dans le dossier de la bibliothèque.
    var iconFile: String?
    var tweaks: [Tweak] = []
    /// Copie créée avec « Dupliquer » : jamais confondue avec l'app d'origine.
    var isCopy = false

    var iconURL: URL? { iconFile.map { LibraryStore.directory.appendingPathComponent($0) } }
    var isEmpty: Bool { name == nil && bundleID == nil && minimumOS == nil && iconFile == nil && tweaks.isEmpty }

    static var tweaksDirectory: URL {
        let url = LibraryStore.directory.appendingPathComponent("Tweaks", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func tweakURL(_ tweak: Tweak) -> URL { tweaksDirectory.appendingPathComponent(tweak.file) }

    func removeFiles() {
        if let iconURL { try? FileManager.default.removeItem(at: iconURL) }
        tweaks.forEach { try? FileManager.default.removeItem(at: Self.tweakURL($0)) }
    }

    /// Identifiant accepté par iOS : lettres, chiffres, points et tirets.
    static func isValid(bundleID: String) -> Bool {
        let parts = bundleID.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    static func isValid(version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}

enum IconMaker {
    /// Image carrée de 1024 px (recadrée au centre, sans transparence comme le veut iOS).
    static func square(_ image: UIImage, side: CGFloat = 1024) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let scale = max(side / image.size.width, side / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
    }

    /// Tailles demandées par iOS, sous les noms attendus par le cœur (customize.rs).
    static func writeSizes(_ source: URL, to directory: URL) throws {
        guard let image = UIImage(contentsOfFile: source.path) else { throw EngineError(message: "Icône choisie illisible.") }
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, side) in [("SLIcon60x60@2x", 120), ("SLIcon60x60@3x", 180), ("SLIcon76x76@2x~ipad", 152)] {
            guard let data = square(image, side: CGFloat(side)) else { throw EngineError(message: "Icône choisie illisible.") }
            try data.write(to: directory.appendingPathComponent("\(name).png"))
        }
    }
}

extension AppModel {
    /// IPA extraite avec les changements demandés, prête à signer.
    func customized(_ app: SideloadedApp) async throws -> URL {
        guard let custom = app.custom else { return app.ipaURL }
        var lines: [String] = []
        // L'identifiant choisi, sinon celui sous lequel l'app est déjà installée (données gardées).
        if let id = custom.bundleID ?? app.bundleID.map(Self.baseBundleID), id != app.sourceBundleID { lines.append("id\t\(id)") }
        if let name = custom.name { lines.append("nom\t\(name.replacingOccurrences(of: "\n", with: " "))") }
        if let version = custom.minimumOS { lines.append("ios\t\(version)") }
        if let icon = custom.iconURL {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("icones", isDirectory: true)
            try IconMaker.writeSizes(icon, to: directory)
            lines.append("icones\t\(directory.path)")
        }
        for tweak in custom.tweaks {
            // Le cœur reconnaît le type du fichier et son nom : on lui rend le nom d'origine.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tweaks/\(tweak.file)", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let copy = directory.appendingPathComponent(tweak.name)
            try FileManager.default.copyItem(at: AppCustomization.tweakURL(tweak), to: copy)
            lines.append("tweak\t\(copy.path)")
        }
        defer { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("tweaks")) }
        append("Modification de « \(app.name) » avant la signature (\(custom.tweaks.count) tweak(s)).")
        return try await engine.customizeApp(app.ipaURL, options: lines.joined(separator: "\n"))
    }

    /// Enregistre les changements ; ils s'appliquent à la prochaine installation.
    func setCustomization(_ custom: AppCustomization, for app: SideloadedApp) {
        guard busyApp != app.id, let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        let old = apps[i].custom
        // Fichiers qui ne servent plus.
        if let icon = old?.iconURL, icon != custom.iconURL { try? FileManager.default.removeItem(at: icon) }
        for tweak in old?.tweaks ?? [] where !custom.tweaks.contains(tweak) {
            try? FileManager.default.removeItem(at: AppCustomization.tweakURL(tweak))
        }
        if old?.bundleID != custom.bundleID, apps[i].bundleID != nil {
            // Autre identifiant : pour iOS c'est une autre app. L'ancienne reste sur l'iPhone.
            append("« \(app.name) » change d'identifiant : elle s'installera à côté de l'ancienne.")
            apps[i].bundleID = nil
            apps[i].installedAt = nil
            apps[i].onDevice = nil
            apps[i].profileExpiresAt = nil
        }
        if let name = custom.name {
            apps[i].name = name
        } else if old?.name != nil, let original = readIPADetails(app.ipaURL, iconURL: nil)?.name, !original.isEmpty {
            apps[i].name = original
        }
        apps[i].custom = custom.isEmpty && !custom.isCopy ? nil : custom
        LibraryStore.save(apps)
        append("Changements de « \(apps[i].name) » enregistrés.")
    }

    /// Deuxième exemplaire d'une app : autre identifiant, donc autre compte et autres données.
    func makeCopy(of app: SideloadedApp) {
        guard app.hasIPA, let source = app.sourceBundleID, !source.isEmpty else { return }
        do {
            var copy = SideloadedApp(fileName: UUID().uuidString + ".ipa", name: app.name)
            // Lien vers le même contenu : la copie ne prend pas de place en plus.
            do { try FileManager.default.linkItem(at: app.ipaURL, to: copy.ipaURL) } catch {
                try FileManager.default.copyItem(at: app.ipaURL, to: copy.ipaURL)
            }
            LibraryStore.readInfo(&copy)
            var custom = AppCustomization()
            custom.minimumOS = app.custom?.minimumOS
            var number = 2
            let base = Self.baseBundleID(app.custom?.isCopy == true ? source : app.wantedBundleID ?? source)
            while apps.contains(where: { $0.wantedBundleID == "\(base).copie\(number)" }) { number += 1 }
            custom.bundleID = "\(base).copie\(number)"
            custom.name = "\(app.name) \(number)"
            custom.isCopy = true
            if let icon = app.custom?.iconURL {
                let file = "custom-\(UUID().uuidString).png"
                try FileManager.default.copyItem(at: icon, to: LibraryStore.directory.appendingPathComponent(file))
                custom.iconFile = file
            }
            for tweak in app.custom?.tweaks ?? [] {
                let file = "\(UUID().uuidString).\((tweak.name as NSString).pathExtension.lowercased())"
                try FileManager.default.copyItem(at: AppCustomization.tweakURL(tweak), to: AppCustomization.tweaksDirectory.appendingPathComponent(file))
                custom.tweaks.append(.init(file: file, name: tweak.name))
            }
            copy.custom = custom
            copy.name = custom.name ?? app.name
            copy.source = app.source
            copy.sourceVersion = app.sourceVersion
            copy.signer = app.signer
            let index = apps.firstIndex { $0.id == app.id } ?? 0
            apps.insert(copy, at: min(index + 1, apps.count))
            LibraryStore.save(apps)
            append("« \(app.name) » dupliquée : \(copy.name) (\(custom.bundleID ?? "")).")
            toolMessage = String(localized: "« \(copy.name) » est dans Mes apps. Change son icône si tu veux, puis installe-la. Avec un compte gratuit, elle compte dans la limite de 3 apps.")
        } catch { toolMessage = String(localized: "Copie impossible : \(error.localizedDescription)") }
    }

    /// Télécharge ElleKit, le moteur dont ont besoin la plupart des tweaks, depuis son dépôt officiel.
    func downloadElleKit() async throws -> AppCustomization.Tweak {
        let page = URL(string: "https://api.github.com/repos/tealbathingsuit/ellekit/releases?per_page=10")!
        let releases = try await SourceClient.json(page) as? [[String: Any]] ?? []
        let links = releases.flatMap { $0["assets"] as? [[String: Any]] ?? [] }
            .compactMap { $0["browser_download_url"] as? String }
            .filter { $0.lowercased().hasSuffix(".deb") }
        guard let link = links.first(where: { $0.contains("arm64") }) ?? links.first, let url = URL(string: link), url.scheme == "https" else {
            throw EngineError(message: String(localized: "ElleKit est introuvable sur GitHub : ajoute son fichier .deb à la main."))
        }
        let (temp, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError(message: String(localized: "Téléchargement d'ElleKit impossible.")) }
        let file = "\(UUID().uuidString).deb"
        try FileManager.default.moveItem(at: temp, to: AppCustomization.tweaksDirectory.appendingPathComponent(file))
        append("ElleKit téléchargé : \(url.lastPathComponent)")
        return .init(file: file, name: url.lastPathComponent)
    }
}

// MARK: - Écran « Modifier l'app »

struct CustomizeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let app: SideloadedApp
    @State private var draft: AppCustomization
    @State private var name: String
    @State private var bundleID: String
    @State private var minimumOS: String
    @State private var photo: PhotosPickerItem?
    @State private var picking: Picking?
    @State private var showPicker = false
    @State private var loading = false
    @State private var message: String?
    @State private var saved = false

    private enum Picking { case icon, tweak }

    init(app: SideloadedApp) {
        self.app = app
        let custom = app.custom ?? AppCustomization()
        _draft = State(initialValue: custom)
        _name = State(initialValue: custom.name ?? "")
        _bundleID = State(initialValue: custom.bundleID ?? "")
        _minimumOS = State(initialValue: custom.minimumOS ?? "")
    }

    private var hasElleKit: Bool {
        draft.tweaks.contains { let n = $0.name.lowercased(); return n.contains("ellekit") || n.contains("substrate") }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    AppIconView(url: draft.iconURL ?? app.ipaIconURL, size: 64)
                    VStack(alignment: .leading, spacing: 8) {
                        PhotosPicker(selection: $photo, matching: .images) { Label("Choisir dans Photos", systemImage: "photo") }
                        Button { picking = .icon; showPicker = true } label: { Label("Choisir un fichier", systemImage: "folder") }
                        if draft.iconFile != nil {
                            Button("Remettre l'icône d'origine", role: .destructive) { draft.iconFile = nil }
                        }
                    }
                    .buttonStyle(.borderless)
                }
                HStack {
                    Text("Nom")
                    TextField(app.name, text: $name).multilineTextAlignment(.trailing)
                }
            } header: { Text("Icône et nom") }

            Section {
                TextField(app.sourceBundleID ?? "com.exemple.app", text: $bundleID)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
                if !bundleID.isEmpty && !AppCustomization.isValid(bundleID: bundleID) {
                    Text("Lettres, chiffres, points et tirets seulement, ex. com.moi.app").font(.caption).foregroundStyle(.red)
                }
            } header: { Text("Identifiant") } footer: { InfoNote {
                Text("Laisse vide pour garder celui de l'app. Avec un autre identifiant, iOS la voit comme une autre app : ses données repartent de zéro, elle utilise un identifiant d'app de ton compte et compte dans la limite de 3 apps. Certaines fonctions (notifications, connexion avec Google…) peuvent ne plus marcher.")
            } }

            Section {
                HStack {
                    Text("iOS minimum")
                    TextField("celui de l'app", text: $minimumOS).multilineTextAlignment(.trailing).keyboardType(.decimalPad)
                }
                if !minimumOS.isEmpty && !AppCustomization.isValid(version: minimumOS.replacingOccurrences(of: ",", with: ".")) {
                    Text("Écris une version comme 16.0").font(.caption).foregroundStyle(.red)
                }
            } footer: { InfoNote {
                Text("Permet d'installer une app qui demande un iOS plus récent que le tien. Elle peut quand même se fermer si elle utilise une nouveauté absente de ton iOS.")
            } }

            Section {
                ForEach(draft.tweaks) { tweak in Label(tweak.name, systemImage: "puzzlepiece.extension").lineLimit(1) }
                    .onDelete { draft.tweaks.remove(atOffsets: $0) }
                Button { picking = .tweak; showPicker = true } label: { Label("Ajouter un tweak (.dylib, .deb)…", systemImage: "plus") }
                if !draft.tweaks.isEmpty && !hasElleKit {
                    Button { addElleKit() } label: {
                        HStack {
                            Label("Ajouter ElleKit", systemImage: "arrow.down.circle")
                            Spacer()
                            if loading { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(loading)
                }
            } header: { Text("Tweaks") } footer: { InfoNote {
                Text("Un tweak ajoute des fonctions à une app. La plupart ont besoin d'ElleKit. L'IPA doit être « déchiffrée » (pas celle de l'App Store), et un tweak fait pour un iPhone jailbreaké peut ne pas marcher. N'ajoute que des fichiers de confiance : ils ont accès aux données de l'app.")
            } }

            if let message { Section { Text(message).foregroundStyle(.red) } }
        }
        .navigationTitle("Modifier l'app")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Enregistrer") { save() }.disabled(!isValid || loading || model.busyApp == app.id)
        }
        .onChange(of: photo) { _, item in if let item { load(item) } }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: picking == .icon ? [.image] : [.data], allowsMultipleSelection: picking == .tweak) { result in
            guard case let .success(urls) = result else { return }
            urls.forEach(add)
        }
        .onDisappear { if !saved { discardNewFiles() } }
    }

    private var isValid: Bool {
        (bundleID.isEmpty || AppCustomization.isValid(bundleID: bundleID))
            && (minimumOS.isEmpty || AppCustomization.isValid(version: minimumOS.replacingOccurrences(of: ",", with: ".")))
    }

    private func save() {
        func text(_ value: String) -> String? {
            let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        draft.name = text(name)
        // Une copie garde toujours son propre identifiant, sinon elle remplacerait l'original.
        draft.bundleID = text(bundleID) ?? (draft.isCopy ? draft.bundleID : nil)
        draft.minimumOS = text(minimumOS.replacingOccurrences(of: ",", with: "."))
        saved = true
        model.setCustomization(draft, for: app)
        dismiss()
    }

    /// « Retour » sans enregistrer : les fichiers copiés pour rien sont supprimés.
    private func discardNewFiles() {
        if let icon = draft.iconURL, icon != app.custom?.iconURL { try? FileManager.default.removeItem(at: icon) }
        for tweak in draft.tweaks where !(app.custom?.tweaks.contains(tweak) ?? false) {
            try? FileManager.default.removeItem(at: AppCustomization.tweakURL(tweak))
        }
    }

    private func setIcon(_ data: Data) {
        guard let image = UIImage(data: data), let png = IconMaker.square(image) else { message = String(localized: "Image illisible."); return }
        let file = "custom-\(UUID().uuidString).png"
        do {
            try png.write(to: LibraryStore.directory.appendingPathComponent(file))
            if let old = draft.iconURL, old != app.custom?.iconURL { try? FileManager.default.removeItem(at: old) }
            draft.iconFile = file
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func load(_ item: PhotosPickerItem) {
        Task {
            if let data = try? await item.loadTransferable(type: Data.self) { setIcon(data) } else { message = String(localized: "Image illisible.") }
            photo = nil
        }
    }

    private func add(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            if picking == .icon { setIcon(try Data(contentsOf: url)); return }
            let kind = url.pathExtension.lowercased()
            guard kind == "dylib" || kind == "deb" else {
                message = String(localized: "« \(url.lastPathComponent) » n'est pas un tweak : choisis un fichier .dylib ou .deb.")
                return
            }
            let file = "\(UUID().uuidString).\(kind)"
            try FileManager.default.copyItem(at: url, to: AppCustomization.tweaksDirectory.appendingPathComponent(file))
            draft.tweaks.append(.init(file: file, name: url.lastPathComponent))
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func addElleKit() {
        loading = true
        Task {
            defer { loading = false }
            do { draft.tweaks.append(try await model.downloadElleKit()); message = nil } catch { message = error.localizedDescription }
        }
    }
}

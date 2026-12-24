import SwiftUI
import UniformTypeIdentifiers
import AppIntents
import ImageIO

extension UTType {
    static let ipa = UTType(importedAs: "com.apple.itunes.ipa")
}

@main
struct SoloApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("theme") private var theme = "system"
    @AppStorage("accent") private var accent = AccentChoice.violet.rawValue
    @AppStorage("reduceAnimations") private var reduceAnimations = false

    init() {
        AppModel.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            SoloRoot()
            .environmentObject(model)
            .tint((AccentChoice(rawValue: accent) ?? .violet).color)
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .transaction { if reduceAnimations { $0.animation = nil } }
            .sheet(item: $model.whatsNew) { info in WhatsNewView(info: info) }
            .modifier(WiFiRequiredAlert(model: model))
            .modifier(ToolMessageAlert(model: model))
            .sheet(item: $model.linkFlow) { flow in LinkFlowView(flow: flow).environmentObject(model) }
            .sheet(item: $model.limitPrompt) { prompt in LimitPromptView(prompt: prompt).environmentObject(model) }
            .alert("Solo", isPresented: Binding(get: { model.linkMessage != nil && model.prompt == nil },
                                                          set: { if !$0 { model.linkMessage = nil } })) {
                Button("OK") { model.linkMessage = nil }
            } message: { Text(model.linkMessage ?? "") }
            .onOpenURL { url in
                guard url.pathExtension.lowercased() == "ipa" else { return }
                model.tab = 0
                SoloModel.shared.open(.tool(.sideload))
                model.importIPA(url)
            }
            .sheet(item: $model.prompt) { prompt in PromptView(prompt: prompt) }
            .sheet(item: $model.signedExport) { export in SignedExportView(export: export) }
            .alert("Cette app est déjà dans tes apps", isPresented: Binding(get: { model.duplicate != nil && model.prompt == nil },
                                                                           set: { _ in }),
                   presenting: model.duplicate) { dup in
                Button("Remplacer") { model.resolveDuplicate(.replace) }
                Button("Garder les deux") { model.resolveDuplicate(.keepBoth) }
                Button("Annuler", role: .cancel) { model.resolveDuplicate(.cancel) }
            } message: { dup in
                Text(dup.existing.installedAt != nil
                     ? "Voulez-vous remplacer « \(dup.existing.name) » par cette autre version ? Elle sera installée par-dessus, sous le même identifiant (tes données sont gardées)."
                     : "Voulez-vous remplacer « \(dup.existing.name) » par cette autre version ?")
            }
            .alert("Mise à jour disponible", isPresented: Binding(get: { model.updateAlert != nil && model.prompt == nil },
                                                                 set: { if !$0 { model.updateAlert = nil } }),
                   presenting: model.updateAlert) { update in
                Button("Mettre à jour") {
                    model.updateAlert = nil
                    model.openUpdates()
                    Task { await model.downloadUpdate(update) }
                }
                Button("Plus tard", role: .cancel) { model.updateAlert = nil }
            } message: { update in
                Text("Solo \(update.version) est disponible (tu as la \(AppModel.currentVersion)).")
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .inactive { GPSModel.shared.appMoved(toForeground: phase == .active) }
                switch phase {
                case .active: Task {
                    // La simulation d'abord : elle se reconnecte tout de suite si le tunnel a sauté.
                    await GPSModel.shared.refreshNow()
                    await model.scanIPAs()
                    await model.checkForUpdate()
                    await model.processWiFiQueue(refresh: false)
                    await model.autoRefreshNow(.open)
                    await model.checkAppUpdates(manual: false)
                }
                case .background: model.scheduleBackgroundRefresh()
                default: break
                }
            }
            .task { if model.autoRefresh { model.requestNotifications() } }
        }
    }
}

/// Résultat d'une action (JIT, données, « Tout re-signer »…).
struct ToolMessageAlert: ViewModifier {
    @ObservedObject var model: AppModel

    func body(content: Content) -> some View {
        content.background {
            Color.clear.alert("Solo", isPresented: Binding(get: { model.toolMessage != nil }, set: { if !$0 { model.toolMessage = nil } })) {
                Button("OK") { model.toolMessage = nil }
            } message: { Text(model.toolMessage ?? "") }
        }
    }
}

// MARK: - Raccourcis

/// « Re-signer les apps » : à mettre dans une automatisation Raccourcis
/// (ex. tous les jours à 4 h, exécuter immédiatement).
struct RefreshAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Re-signer les apps"
    static var description = IntentDescription("Re-signe les apps qui expirent bientôt, puis Solo lui-même. Le VPN doit être allumé.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        await model.autoRefreshNow(.shortcut)
        return .result(dialog: IntentDialog(stringLiteral: model.lastAutoSummary.isEmpty ? "Terminé." : model.lastAutoSummary))
    }
}

struct SoloShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAppsIntent(),
                    phrases: ["Re-signer les apps avec \(.applicationName)"],
                    shortTitle: "Re-signer les apps",
                    systemImageName: "arrow.clockwise")
        AppShortcut(intent: GoToPlaceIntent(),
                    phrases: ["Va à \(\.$place) avec \(.applicationName)", "Aller à \(\.$place) avec \(.applicationName)", "Change ma position avec \(.applicationName)"],
                    shortTitle: "Aller à un favori",
                    systemImageName: "mappin.and.ellipse")
        AppShortcut(intent: StopSimulationIntent(),
                    phrases: ["Arrête la simulation avec \(.applicationName)"],
                    shortTitle: "Arrêter la simulation",
                    systemImageName: "location.slash")
        AppShortcut(intent: OpenToolIntent(),
                    phrases: ["Ouvre \(\.$tool) avec \(.applicationName)", "Ouvre \(\.$tool) dans \(.applicationName)"],
                    shortTitle: "Ouvrir un outil",
                    systemImageName: "square.grid.2x2")
    }
}

// MARK: - Apps

/// Ce que le sélecteur de fichiers de la bibliothèque doit importer.
enum AppsImport {
    case ipa, folder, attach(SideloadedApp)
}

struct AppsView: View {
    @EnvironmentObject private var model: AppModel
    /// Ce que le sélecteur importe : gardé tel quel jusqu'à l'ouverture suivante.
    @State private var importTarget: AppsImport = .ipa
    @State private var showingImporter = false
    @State private var askingLink = false
    @State private var link = ""

    private func open(_ target: AppsImport) {
        importTarget = target
        showingImporter = true
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LibraryHeader {
                        Button { open(.ipa) } label: { Label("Ajouter une IPA…", systemImage: "doc.badge.plus") }
                        Button { askingLink = true } label: { Label("Ajouter depuis un lien…", systemImage: "link.badge.plus") }
                        Button { open(.folder) } label: { Label("Chercher les IPA dans un dossier…", systemImage: "folder.badge.plus") }
                        Button { Task { await model.detectInstalledApps(manual: true) } } label: {
                            Label("Détecter les apps signées de l'iPhone", systemImage: "iphone.and.arrow.forward")
                        }
                    }
                    SigningCard().padding(.top, 4)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                if !model.isReady {
                    Section {
                        NavigationLink { SetupView() } label: { Label("Pour commencer", systemImage: "sparkles").foregroundStyle(.orange) }
                    }
                }
                UpdateBanner()
                WiFiBanner()
                BatchBanner()
                if !model.appsWithUpdates.isEmpty {
                    Section {
                        ForEach(model.appsWithUpdates) { app in
                            if let update = app.available {
                                UpdateCard(app: app, update: update)
                                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                    .listRowBackground(Color.clear)
                            }
                        }
                        UpdateAllButton()
                    }
                }
                Section {
                    ToolRow(tool: .gps)
                    if model.apps.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Les apps que tu télécharges arrivent ici.").foregroundStyle(.secondary)
                            Button("Découvrir") { model.tab = 3 }.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary)
                        }
                        .padding(.vertical, 4)
                    }
                    ForEach(model.apps) { app in
                        NavigationLink { AppDetailView(appID: app.id) } label: { AppRow(app: app) { open(.attach(app)) } }
                    }
                        .onDelete { indexes in indexes.map { model.apps[$0] }.forEach(model.remove) }
                        .deleteDisabled(model.isBusy)
                    if !model.resignableApps.isEmpty {
                        Button { Task { await model.resignAll() } } label: { Label("Tout re-signer", systemImage: "arrow.triangle.2.circlepath") }
                            .disabled(model.isBusy || model.batch != nil)
                    }
                } header: {
                    Text("Mes apps")
                } footer: { InfoNote {
                    Text("Apps avec l'identifiant Apple gratuit sur l'iPhone : \(model.freeAppsInstalled)/3 (Solo compris), à re-signer tous les 7 jours. Avec un certificat importé : pas de limite, selon son profil. Touche une app pour l'installer, la re-signer, voir ses versions, sa source et sa signature. Glisse vers la gauche pour la retirer de la liste.")
                } }
                Section("Outils") {
                    ForEach(SoloTool.builtIn.filter { $0 != .gps }) { ToolRow(tool: $0) }
                }
                FoundIPAsSection(open: open)
                DeviceAppsSection()
                Section("Solo") {
                    Button {
                        Task { await model.refreshSelf() }
                    } label: {
                        HStack(spacing: 12) {
                        AppIconView(url: Bundle.main.url(forResource: "AppIcon60x60@2x", withExtension: "png"))
                        VStack(alignment: .leading) {
                            Text("Re-signer Solo")
                            if let date = model.selfExpiresAt {
                                Text("Expire \(date.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        }
                    }
                    .disabled(model.isBusy)
                }
            }
            .navigationTitle("Bibliothèque")
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0).background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: .top)
            }
            .navigationDestination(item: $model.sidePanel) { _ in AccountView() }
            .navigationDestination(item: $model.openedApp) { AppDetailView(appID: $0) }
            .refreshable {
                await uninterrupted {
                    await model.scanIPAs()
                    await model.detectInstalledApps(manual: true)
                }
            }
            .alert("Ajouter depuis un lien", isPresented: $askingLink) {
                TextField("Adresse d'un site, d'un dépôt ou d'une .ipa", text: $link)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Ajouter") {
                    let text = link
                    link = ""
                    model.startLink(text)
                }
                Button("Annuler", role: .cancel) { link = "" }
            } message: {
                Text("Page web, dépôt GitHub, source AltStore ou lien direct vers une .ipa.")
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: importingFolder ? [.folder] : [.ipa, .zip, .data]) { result in
                guard case let .success(url) = result else { return }
                switch importTarget {
                case .ipa: model.importIPA(url)
                case .folder: model.addIPAFolder(url)
                case .attach(let app): model.attachIPA(url, to: app)
                }
            }
        }
    }

    private var importingFolder: Bool {
        if case .folder = importTarget { return true }
        return false
    }
}

/// IPA trouvées dans Fichiers : « Installer » ou « Signer ».
struct FoundIPAsSection: View {
    @EnvironmentObject private var model: AppModel
    let open: (AppsImport) -> Void

    var body: some View {
        Section {
            if model.foundIPAs.isEmpty {
                Text(model.scanningIPAs ? "Recherche des IPA…" : "Aucune IPA trouvée.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.foundIPAs) { ipa in FoundIPARow(ipa: ipa) }
            Button { open(.folder) } label: { Label("Chercher dans un autre dossier…", systemImage: "folder.badge.plus") }
                .disabled(model.isBusy)
        } header: {
            HStack {
                Text("IPA sur l'iPhone")
                Spacer()
                if model.scanningIPAs { ProgressView().controlSize(.small) }
            }
        } footer: { InfoNote {
            Text("Range tes .ipa dans Fichiers › Sur mon iPhone › Solo, ou ajoute un dossier (Téléchargements…). « Installer » ajoute l'app à Mes apps et l'installe. « Signer » crée une IPA signée dans Fichiers › Sur mon iPhone › Solo › Signées, sans l'installer.")
        } }
    }
}

struct FoundIPARow: View {
    @EnvironmentObject private var model: AppModel
    let ipa: FoundIPA

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                AppIconView(url: ipa.iconURL, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ipa.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text([ipa.folder, ByteCountFormatter.string(fromByteCount: ipa.size, countStyle: .file),
                          model.isInLibrary(ipa) ? "déjà dans Mes apps" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            HStack {
                Button("Installer") { model.installFound(ipa) }
                    .buttonStyle(.accent)
                Button {
                    Task { await model.signFound(ipa) }
                } label: {
                    if model.signingFound == ipa.id { ProgressView().controlSize(.small) } else { Text("Signer") }
                }
                .buttonStyle(.bordered)
                Spacer()
            }
            .disabled(model.isBusy)
            .controlSize(.small)
            if model.signingFound == ipa.id {
                ProgressView(value: model.progress) { Text(model.step).font(.caption) }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Apps signées trouvées sur l'iPhone (Sideloadly, AltStore, certificat…).
struct DeviceAppsSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Section {
            Button {
                Task { await model.detectInstalledApps(manual: true) }
            } label: {
                HStack {
                    Label("Détecter", systemImage: "iphone.and.arrow.forward")
                    Spacer()
                    if model.detectingApps { ProgressView().controlSize(.small) }
                }
            }
            .disabled(model.isBusy)
            if !model.deviceSummary.isEmpty {
                Text(model.deviceSummary).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Apps déjà signées")
        } footer: { InfoNote {
            Text("Les apps déjà signées sur l'iPhone (Sideloadly, AltStore, certificat…) sont ajoutées à Mes apps avec leur date d'expiration. Pour les re-signer, ajoute leur IPA depuis le détail de l'app. Le VPN doit être allumé.")
        } }
    }
}

struct AppRow: View {
    @EnvironmentObject private var model: AppModel
    let app: SideloadedApp
    /// Ouvre le sélecteur de fichiers pour ajouter l'IPA de cette app.
    var attachIPA: () -> Void = {}
    @AppStorage("installProgress") private var progressStyle = "bar"
    private var ring: Bool { progressStyle == "ring" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                AppIconView(url: app.iconURL)
                    .overlay {
                        if ring, model.busyApp == app.id {
                            ZStack {
                                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.black.opacity(0.55))
                                ProgressRing(value: model.progress).padding(7).environment(\.colorScheme, .dark)
                            }
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name).font(.headline).lineLimit(1)
                        if app.available != nil {
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green).font(.caption)
                                .accessibilityLabel("Mise à jour disponible")
                        }
                    }
                    Text(app.displayVersion.map { String(localized: "Version \($0)") } ?? (app.hasIPA ? String(localized: "Version inconnue") : String(localized: "IPA à ajouter")))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if model.waitingForWiFi.contains(app.id) {
                        Label("En attente du Wi‑Fi", systemImage: "wifi.exclamationmark")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 8)
                RemainingTime(expires: app.expiresAt, installed: app.isInstalled)
            }
            if model.busyApp == app.id {
                if ring { Text(model.step).font(.caption).foregroundStyle(.secondary) } else {
                    ProgressView(value: model.progress) { Text(model.step).font(.caption) }
                }
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Picker("Signer avec", selection: Binding(get: { model.certificate(for: app)?.id.uuidString ?? "apple" },
                                                     set: { model.setSigner($0, for: app) })) {
                Label("Identifiant Apple", systemImage: "person.crop.circle").tag("apple")
                ForEach(model.importedCertificates) { cert in
                    Label(cert.title, systemImage: "checkmark.seal").tag(cert.id.uuidString)
                }
            }
            .pickerStyle(.menu)
            if app.hasIPA {
                Button { Task { await model.install(app) } } label: {
                    Label(app.isInstalled ? "Re-signer et installer" : "Installer", systemImage: "arrow.down.app")
                }
                OtherMethodButton(app: app)
                Button { Task { await model.exportSigned(app) } } label: {
                    Label("Signer (créer l'IPA signée)", systemImage: "signature")
                }
            }
            Button(action: attachIPA) {
                Label(app.hasIPA ? "Remplacer l'IPA…" : "Ajouter l'IPA…", systemImage: "doc.badge.plus")
            }
        }
    }
}

/// Temps restant avant l'expiration : « 6 jours », « 5 h », « Expirée ».
struct RemainingTime: View {
    let expires: Date?
    let installed: Bool

    var body: some View {
        Text(text)
            .font(.subheadline.monospacedDigit().weight(.medium))
            .foregroundStyle(color)
            .accessibilityLabel(expires.map { "Expire \($0.formatted(date: .abbreviated, time: .shortened))" } ?? text)
    }

    static func text(_ expires: Date?, installed: Bool) -> String {
        guard let expires else { return installed ? "" : String(localized: "Non installée") }
        let seconds = expires.timeIntervalSinceNow
        if seconds <= 0 { return String(localized: "Expirée") }
        let days = Int((seconds / 86_400).rounded(.down))
        if days >= 1 { return days == 1 ? String(localized: "1 jour") : String(localized: "\(days) jours") }
        return String(localized: "\(max(1, Int(seconds / 3600))) h")
    }

    private var text: String { Self.text(expires, installed: installed) }

    private var color: Color {
        guard let expires else { return .secondary }
        let left = expires.timeIntervalSinceNow
        return left < 86_400 ? .red : left < 2 * 86_400 ? .orange : .secondary
    }
}

/// Petit bouton ⓘ : les explications d'une section, affichées dans une bulle.
struct InfoNote<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var shown = false

    var body: some View {
        HStack {
            Spacer()
            Button { shown = true } label: {
                Image(systemName: "info.circle").imageScale(.medium).foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Informations")
            .popover(isPresented: $shown) {
                content
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
                    .frame(width: 320, alignment: .leading)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }
}

/// IPA signée par « Signer » : où la trouver, et la partager.
struct SignedExportView: View {
    let export: SignedExport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.seal.fill").font(.system(size: 56)).foregroundStyle(.green)
                Text("« \(export.name) » est signée").font(.title3.bold()).multilineTextAlignment(.center)
                Text("Elle est dans Fichiers › Sur mon iPhone › Solo › Signées › \(export.url.lastPathComponent)")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                ShareLink(item: export.url) {
                    Label("Partager l'IPA signée", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.accent)
                Spacer()
            }
            .padding(24)
            .toolbar { Button("OK") { dismiss() } }
        }
        .presentationDetents([.medium])
    }
}

/// Icônes déjà chargées : pas de relecture du disque à chaque affichage.
enum IconCache {
    private static let cache = NSCache<NSString, UIImage>()
    static func image(_ url: URL) -> UIImage? {
        let key = url.path as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let image = small(url) ?? UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    /// Réduite et décodée une fois pour toutes : une icône de 1024 px ralentit le défilement.
    private static func small(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 300]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// Icône d'app aux coins arrondis, ou une icône neutre si l'IPA n'en a pas.
struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 48

    var body: some View {
        Group {
            if let url, let image = IconCache.image(url) {
                Image(uiImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.18)
                    .foregroundStyle(.secondary)
                    .background(Color(.secondarySystemFill))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// « Tirer pour actualiser » jusqu'au bout : SwiftUI annule sa tâche si l'écran se redessine
/// pendant la lecture, et les demandes en cours échouaient.
@MainActor
func uninterrupted(_ work: @escaping @MainActor () async -> Void) async {
    await Task { await work() }.value
}

// MARK: - Compte

struct AccountView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            SigningSection()
            if let id = model.appleID {
                Section {
                    LabeledContent("Identifiant Apple", value: id)
                    LabeledContent("État", value: model.loggedIn ? "Connecté" : "Connexion au prochain envoi")
                    Button("Oublier cet identifiant", role: .destructive) { model.logout() }
                } footer: { InfoNote {
                    Text("Le mot de passe est gardé uniquement dans le trousseau de cet iPhone, pour re-signer les apps sans le retaper.")
                } }
                AccountsSection()
                Section("Compte développeur") {
                    NavigationLink { AppIDsView() } label: { Label("Identifiants d'app", systemImage: "number.square") }
                    NavigationLink { CertificatesView() } label: { Label("Certificats", systemImage: "checkmark.seal") }
                }
            } else {
                LoginForm()
            }
            Section {
                NavigationLink("Journal (diagnostic)") { JournalView() }
            }
        }
        .navigationTitle("Compte")
    }
}

/// Choix de la signature : identifiant Apple ou certificat importé.
struct SigningSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Section {
            NavigationLink { SignerPickerView() } label: {
                LabeledContent("Signé avec", value: model.defaultCertificate?.title ?? (model.appleID ?? String(localized: "Identifiant Apple")))
            }
            NavigationLink {
                ImportedCertificatesView()
            } label: {
                LabeledContent {
                    Text("\(model.importedCertificates.count)")
                } label: {
                    Label("Certificats importés (.p12)", systemImage: "checkmark.seal")
                }
            }
        } header: {
            Text("Signature")
        } footer: { InfoNote {
            Text(model.defaultCertificate == nil
                 ? "Les nouvelles apps sont signées avec ton identifiant Apple (certificat gratuit, 7 jours). Tu peux aussi importer un autre certificat (.p12 + .mobileprovision) : compte développeur payant, entreprise…"
                 : "Les nouvelles apps sont signées avec le certificat importé, sans identifiant Apple. Chaque app garde la signature choisie (touche longuement une app pour la changer).")
        } }
    }
}

/// Liste des certificats importés.
struct ImportedCertificatesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var adding = false
    @State private var pending: ImportedCertificate?

    var body: some View {
        List {
            Section {
                Button { adding = true } label: { Label("Importer un certificat…", systemImage: "plus.circle.fill") }
            } footer: { InfoNote {
                Text("Il faut le certificat (.p12) avec son mot de passe, et le profil (.mobileprovision) qui contient cet iPhone (ou un profil d'entreprise). Le mot de passe est gardé dans le trousseau de l'iPhone.")
            } }
            if !model.importedCertificates.isEmpty {
                Section("Certificats (\(model.importedCertificates.count))") {
                    ForEach(model.importedCertificates) { cert in
                        CertificateDetails(cert: cert, isDefault: model.defaultSigner == cert.id.uuidString)
                            .swipeActions {
                                Button("Supprimer", role: .destructive) { pending = cert }
                            }
                            .contextMenu {
                                Button { model.defaultSigner = cert.id.uuidString } label: { Label("Signer avec par défaut", systemImage: "checkmark") }
                                Button(role: .destructive) { pending = cert } label: { Label("Supprimer", systemImage: "trash") }
                            }
                    }
                }
            }
        }
        .navigationTitle("Certificats importés")
        .sheet(isPresented: $adding) { ImportCertificateView() }
        .confirmationDialog("Supprimer ce certificat de Solo ?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { cert in
            Button("Supprimer « \(cert.title) »", role: .destructive) { model.removeCertificate(cert) }
        } message: { _ in
            Text("Les apps déjà installées avec continuent de marcher jusqu'à l'expiration de leur profil. Elles seront ensuite re-signées avec ton identifiant Apple.")
        }
    }
}

struct CertificateDetails: View {
    let cert: ImportedCertificate
    var isDefault = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(cert.title).font(.headline)
                if isDefault { Text("par défaut").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(.green.opacity(0.2))) }
            }
            Text(cert.name).font(.caption).foregroundStyle(.secondary)
            Text("Profil « \(cert.profileName) » · \(cert.isWildcard ? "toutes les apps (\(cert.appID))" : cert.appID)")
                .font(.caption).foregroundStyle(.secondary)
            Text(cert.allDevices ? "Entreprise : tous les iPhone" : "iPhone enregistrés dans le profil")
                .font(.caption).foregroundStyle(.secondary)
            if let expires = cert.expires {
                Text(cert.isExpired ? "Expiré le \(expires.formatted(date: .long, time: .omitted))" : "Valable jusqu'au \(expires.formatted(date: .long, time: .omitted))")
                    .font(.caption).foregroundStyle(cert.isExpired ? .red : .secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Import d'un certificat : .p12, mot de passe, .mobileprovision.
struct ImportCertificateView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private enum Pick { case p12, profile }
    @State private var picking: Pick = .p12
    @State private var showingPicker = false
    @State private var p12: URL?
    @State private var profile: URL?
    @State private var password = ""
    @State private var error: String?
    @State private var warning: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { picking = .p12; showingPicker = true } label: {
                        LabeledContent("Certificat (.p12)", value: p12?.lastPathComponent ?? "Choisir…")
                    }
                    SecureField("Mot de passe du .p12", text: $password)
                        .textContentType(.password)
                    Button { picking = .profile; showingPicker = true } label: {
                        LabeledContent("Profil (.mobileprovision)", value: profile?.lastPathComponent ?? "Choisir…")
                    }
                } footer: { InfoNote {
                    Text("Exporte le certificat avec sa clé privée en .p12 (Trousseau sur Mac), et télécharge le profil sur developer.apple.com. Le mot de passe peut être vide s'il n'y en a pas.")
                } }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout) }
                }
                if let warning {
                    Section { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
                }
            }
            .navigationTitle("Importer un certificat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(warning == nil ? "Annuler" : "OK") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Importer") { submit() }.disabled(p12 == nil || profile == nil || warning != nil)
                }
            }
            .fileImporter(isPresented: $showingPicker, allowedContentTypes: picking == .p12 ? [.pkcs12, .data, .item] : [.data, .item]) { result in
                guard case let .success(url) = result else { return }
                if picking == .p12 { p12 = url } else { profile = url }
                error = nil
            }
        }
    }

    private func submit() {
        guard let p12, let profile else { return }
        do {
            warning = try model.importCertificate(p12: p12, profile: profile, password: password)
            password = ""
            if warning == nil { dismiss() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct LoginForm: View {
    @EnvironmentObject private var model: AppModel
    @State private var email = Credentials.email ?? ""
    @State private var password = ""

    var body: some View {
        Section {
            TextField("Identifiant Apple (e-mail)", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Mot de passe", text: $password)
                .textContentType(.password)
            Button {
                Task { await model.login(email: email, password: password); password = "" }
            } label: {
                if model.isBusy { ProgressView() } else { Text("Se connecter") }
            }
            .disabled(email.isEmpty || password.isEmpty || model.isBusy)
            if model.isBusy, !model.step.isEmpty {
                Text(model.step).font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.loginError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        } header: {
            Text("Identifiant Apple")
        } footer: { InfoNote {
            Text("Sert à créer le certificat gratuit qui signe tes apps, comme Sideloadly. Un compte Apple secondaire est conseillé. Le mot de passe est envoyé uniquement à Apple.")
        } }
    }
}

// MARK: - Réglages du module Sideload

struct SideloadSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            InstallMethodSection()
            Section {
                Toggle("Re-signer automatiquement", isOn: $model.autoRefresh)
                    .onChange(of: model.autoRefresh) { _, on in if on { model.requestNotifications() } }
                Stepper(value: $model.refreshDaysBefore, in: 1...6) {
                    LabeledContent("Quand", value: model.refreshDaysBefore == 1 ? "la veille de l'expiration" : "\(model.refreshDaysBefore) jours avant")
                }
                if let next = model.nextAutoRefresh {
                    LabeledContent("Prochaine", value: next <= Date() ? "dès que possible" : next.formatted(date: .abbreviated, time: .shortened))
                }
                Button("Re-signer maintenant ce qui expire bientôt") {
                    Task { await model.autoRefreshNow(.manual) }
                }
                .disabled(model.isBusy)
                if !model.lastAutoSummary.isEmpty {
                    Text(model.lastAutoSummary).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Re-signature automatique")
            } footer: { InfoNote {
                Text("Les apps (puis Solo lui-même) sont re-signées à l'ouverture de l'app et en arrière-plan quand iOS le permet. Pour une heure fixe : app Raccourcis › Automatisation › Heure de la journée › action « Re-signer les apps » › Exécuter immédiatement. Le VPN doit être allumé (active « Connexion à la demande »). Si Apple demande un code, une notification te prévient.")
            } }
            Section {
                LabeledContent("Serveur anisette") {
                    TextField("https://ani.iloader.app", text: $model.anisetteURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .multilineTextAlignment(.trailing)
                }
                NavigationLink { AnisetteServersView() } label: { Label("Choisir un serveur", systemImage: "server.rack") }
            } header: {
                Text("Connexion à Apple")
            } footer: { InfoNote {
                Text("Le serveur anisette fournit les identifiants de « machine » demandés par Apple à la connexion ; il ne reçoit jamais ton mot de passe. Changement pris en compte en quittant cet onglet.")
            } }
            Section {
                LabeledContent("Solo", value: "Fichiers › Sur mon iPhone")
                ForEach(Array(model.ipaFolders.enumerated()), id: \.offset) { _, folder in
                    Label(folder.lastPathComponent, systemImage: "folder")
                }
                .onDelete { $0.forEach(model.removeIPAFolder(at:)) }
            } header: {
                Text("Dossiers où chercher les IPA")
            } footer: { InfoNote {
                Text("Les .ipa de ces dossiers s'affichent dans la bibliothèque avec « Installer » et « Signer ». Ajoute un dossier (Téléchargements…) avec le bouton + de la bibliothèque ; glisse vers la gauche pour en retirer un.")
            } }
        }
        .navigationTitle("Installation et re-signature")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { model.saveSettings() }
    }
}

// MARK: - Réglages de Solo

/// Ce qui sert à tous les modules.
struct SoloSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SoloTool.startKey) private var startTool = ""
    @AppStorage("theme") private var theme = "system"
    @AppStorage("installProgress") private var progressStyle = "bar"
    @AppStorage(StoreView.startKey) private var startPage = "store"
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Aspect") {
                    segmented("Apparence", $theme, [("Sombre", "dark"), ("Clair", "light"), ("Comme l'iPhone", "system")])
                    segmented("Avancée d'une installation", $progressStyle, [("Barre", "bar"), ("Anneau", "ring")])
                    segmented("Page de départ", $startPage, [("Store", "store"), ("Sources", "sources")])
                }
                Section("Icône sur la page d'une app") { AppPageStylePicker() }
                Section("Couleur") { AccentPicker() }
                Section("Signature") {
                    NavigationLink { AccountView() } label: {
                        LabeledContent {
                            Text(model.defaultCertificate?.title ?? (model.appleID.map { AppModel.censor($0) } ?? String(localized: "Non connecté"))).lineLimit(1)
                        } label: { Label("Compte et certificats", systemImage: "person.crop.circle") }
                    }
                    Toggle(isOn: $model.autoRefresh) { Label("Re-signer automatiquement", systemImage: "arrow.triangle.2.circlepath") }
                        .onChange(of: model.autoRefresh) { _, on in if on { model.requestNotifications() } }
                    NavigationLink { SideloadSettingsView() } label: { Label("Installation et re-signature", systemImage: "signature") }
                }
                Section {
                    // Comme « Journal » : une ligne avec la flèche à droite, qui ouvre l'écran
                    // Mises à jour (« Rechercher une mise à jour », version installée).
                    NavigationLink { UpdateView() } label: {
                        HStack {
                            Label("Mises à jour", systemImage: "arrow.down.circle")
                            Spacer()
                            if model.latestKnownUpdate != nil {
                                Text("1").font(.caption.bold()).foregroundStyle(.white)
                                    .frame(minWidth: 20, minHeight: 20).background(Circle().fill(.green))
                                    .accessibilityLabel("Mise à jour disponible")
                            }
                        }
                    }
                }
                Section {
                    NavigationLink { SetupView() } label: { Label("Pour commencer", systemImage: "sparkles") }
                }
                Section {
                    if OnDevicePairing.isSupported {
                        NavigationLink("Relier cet iPhone avec un code") {
                            OnDevicePairingView(name: "Solo", replacing: model.hasPairing) { try model.savePairing($0) }
                        }
                    }
                    Button(model.hasPairing ? "Remplacer GPSLocal-iPhone.plist" : "Importer GPSLocal-iPhone.plist") { importing = true }
                } header: {
                    Text("Appairage")
                } footer: { InfoNote {
                    Text("Un seul fichier pour le Sideload et le GPS. Il se crée sur cet iPhone (iOS 27 ou plus), ou avec gpslocal-pair sur un Mac ou un PC.")
                } }
                Section {
                    NavigationLink { ConnectionView() } label: {
                        LabeledContent {
                            ConnectionBadge()
                        } label: { Label("État de la connexion", systemImage: "wifi") }
                    }
                    LabeledContent("IP (tunnel)") {
                        TextField("10.7.0.1", text: $model.deviceIP)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Connexion à l'iPhone")
                } footer: { InfoNote {
                    Text("Le Sideload et le GPS passent par un VPN local (Clash Mi ou LocalDevVPN). Les autres outils n'en ont pas besoin.")
                } }
                Section {
                    Picker(selection: $startTool) {
                        Text("Store").tag("")
                        ForEach(SoloTool.builtIn) { Text($0.title).tag($0.rawValue) }
                    } label: { Label("Ouvrir au lancement", systemImage: "square.grid.2x2") }
                    NavigationLink { AppearanceView() } label: { Label("Icône de Solo et effets", systemImage: "paintpalette") }
                    NavigationLink { LanguageView() } label: {
                        LabeledContent {
                            Text(Bundle.main.preferredLocalizations.first == "en" ? "English" : "Français")
                        } label: { Label("Langue", systemImage: "globe") }
                    }
                } header: {
                    Text("Personnaliser")
                }
                Section {
                    NavigationLink { LibraryBackupView() } label: { Label("Sauvegarde", systemImage: "externaldrive") }
                    NavigationLink { JournalView() } label: { Label("Journal", systemImage: "text.alignleft") }
                } footer: { InfoNote {
                    Text("Journal : tout ce que fait l'app, étape par étape. En cas de problème, partage-le : il ne contient ni ton mot de passe ni tes jetons.")
                } }
                CreditsSection(app: "Solo")
            }
            .navigationTitle("Réglages")
            .navigationBarTitleDisplayMode(.inline)
            .homeButton()
            .navigationDestination(isPresented: $model.showUpdates) { UpdateView() }
            .onDisappear { model.saveSettings() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
                if case let .success(url) = result { model.importPairing(url) }
            }
        }
    }
}

private extension SoloSettingsView {
    /// Titre, puis un choix sur toute la largeur.
    func segmented(_ title: LocalizedStringKey, _ value: Binding<String>, _ choices: [(LocalizedStringKey, String)]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
            Picker(title, selection: value) {
                ForEach(choices, id: \.1) { Text($0.0).tag($0.1) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Mises à jour

/// Bannière verte en haut de « Mes apps » quand une mise à jour est disponible.
struct UpdateBanner: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let update = model.latestKnownUpdate {
            Section {
                Button { model.openUpdates() } label: {
                    Label {
                        Text(bannerText(update))
                    } icon: {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    .foregroundStyle(.green)
                }
            }
        }
    }

    private func bannerText(_ update: AppUpdate) -> String {
        switch model.updatePhase {
        case .downloading: return "Téléchargement de Solo \(update.version)…"
        case .ready: return "Solo \(update.version) est prête : touche pour redémarrer."
        case .installing: return "Installation de Solo \(update.version)…"
        default: return "Mise à jour disponible : Solo \(update.version)"
        }
    }
}

/// Écran Mises à jour : rechercher, télécharger (barre d'avancée), journal, redémarrer.
struct UpdateView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var network = NetworkMonitor.shared
    @AppStorage(WiFi.trialKey) private var cellularTrial = true

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    AppIconView(url: Bundle.main.url(forResource: "AppIcon60x60@2x", withExtension: "png"), size: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Solo").font(.headline)
                        Text("Version \(AppModel.currentVersion)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            if !network.wifi, !cellularTrial {
                Section {
                    Label("Le téléchargement marche en données mobiles, mais l'installation demande le Wi‑Fi.", systemImage: "wifi.exclamationmark")
                        .font(.callout).foregroundStyle(.orange)
                    Button("Ouvrir les réglages Wi‑Fi") { NetworkMonitor.openWiFiSettings() }
                }
            }
            Section { status } footer: { footer }
            if case .available(let update) = model.updatePhase, !update.notes.isEmpty {
                Section("Nouveautés") {
                    Text(update.notes).font(.callout).textSelection(.enabled)
                }
            }
            Section {
                NavigationLink { SoloVersionsView() } label: { Label("Autres versions", systemImage: "clock.arrow.circlepath") }
                    .disabled(model.isUpdating)
            }
            if !model.updateLog.isEmpty {
                Section("Journal") {
                    ForEach(model.updateLog.reversed()) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: line.isError ? "xmark.circle.fill" : "checkmark.circle")
                                .foregroundStyle(line.isError ? .red : .secondary)
                                .font(.caption)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(line.text).font(.caption).foregroundStyle(line.isError ? .red : .primary)
                                Text(line.date.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("Mises à jour")
        .navigationBarTitleDisplayMode(.inline)
        .task { if case .idle = model.updatePhase { await model.checkForUpdate(manual: true) } }
        .refreshable { await uninterrupted { if !model.isUpdating { await model.checkForUpdate(manual: true) } } }
    }

    @ViewBuilder private var status: some View {
        switch model.updatePhase {
        case .idle, .upToDate:
            Label("Tu as déjà la dernière version.", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            Button("Rechercher une mise à jour") { Task { await model.checkForUpdate(manual: true) } }
        case .checking:
            HStack { ProgressView(); Text("Recherche sur GitHub…").foregroundStyle(.secondary) }
        case .available(let update):
            Label("Mise à jour disponible : \(update.version)", systemImage: "arrow.down.circle.fill").foregroundStyle(.green)
            Button {
                Task { await model.downloadUpdate(update) }
            } label: {
                Text(update.size > 0 ? "Mettre à jour (\(ByteCountFormatter.string(fromByteCount: update.size, countStyle: .file)))" : "Mettre à jour")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.green)
            .disabled(model.isBusy)
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 8) {
                Text("Téléchargement… \(Int(fraction * 100)) %").font(.callout)
                ProgressView(value: fraction).tint(.green)
            }
        case .ready(let update):
            VStack(alignment: .leading, spacing: 8) {
                Text("Version \(update.version) prête.").font(.callout)
                ProgressView(value: 1).tint(.green)
            }
            Button {
                Task { await model.applyUpdate() }
            } label: {
                Label("Redémarrer", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.green)
            .disabled(model.isBusy)
        case .installing(let update):
            VStack(alignment: .leading, spacing: 8) {
                Text("Installation de la version \(update.version)…").font(.callout)
                ProgressView(value: model.progress).tint(.green)
                if !model.step.isEmpty { Text(model.step).font(.caption).foregroundStyle(.secondary) }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            Button("Réessayer") { Task { await model.retryUpdate() } }
        }
    }

    @ViewBuilder private var footer: some View {
        switch model.updatePhase {
        case .ready:
            Text("« Redémarrer » installe la nouvelle version par-dessus l'app, qui se ferme ensuite : rouvre-la. Tes apps et réglages sont gardés. Le VPN doit être allumé.")
        case .installing:
            Text("Ne quitte pas l'app. Elle se fermera toute seule à la fin.")
        default:
            Text("Les mises à jour viennent des releases GitHub de Solo et s'installent directement sur l'iPhone, sans ordinateur.")
        }
    }
}

// MARK: - Crédits

struct CreditsSection: View {
    let app: String

    var body: some View {
        Section {
            LabeledContent("Développé par", value: AppModel.author)
            if let url = URL(string: "https://github.com/\(AppModel.repository)") {
                Link(destination: url) {
                    Label("Code source sur GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
            }
        } header: {
            Text("Crédits")
        } footer: {
            Text("\(app) \(AppModel.currentVersion) · libre et gratuit (licence MIT).")
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 8)
        }
    }
}

// MARK: - Questions

struct PromptView: View {
    let prompt: Prompt
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var answered = false

    var body: some View {
        NavigationStack {
            Form {
                switch prompt.kind {
                case .twoFactor:
                    Section {
                        Text(prompt.text.split(separator: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n"))
                        TextField("Code à 6 chiffres", text: $text)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.title2.monospacedDigit())
                        Button("Valider") { reply(text) }.disabled(text.count < 6)
                    } header: { Text("Code de validation") }
                    Section("Pas reçu ?") {
                        Button("Envoyer sur mes appareils Apple") { reply("d") }
                        Button("Renvoyer le code") { reply("r") }
                        ForEach(numbers, id: \.0) { id, number in
                            Button("SMS au \(number)") { reply("p\(id)") }
                        }
                    }
                case .certificates:
                    Section {
                        Text("Ton compte Apple a déjà le nombre maximal de certificats. Choisis-en un à révoquer : les apps signées avec lui (par exemple via Sideloadly) cesseront de s'ouvrir jusqu'à leur réinstallation.")
                        ForEach(certificates, id: \.serial) { cert in
                            Button("Révoquer « \(cert.name) » (\(cert.machine))", role: .destructive) { reply(cert.serial) }
                        }
                    } header: { Text("Certificats") }
                case .appIDs:
                    Section {
                        Text("Ton compte Apple gratuit a utilisé ses 10 identifiants d'app de la semaine. Tu peux installer cette app sous un identifiant déjà créé : l'app qui l'utilisait sera remplacée sur l'iPhone.")
                        ForEach(Credentials.accounts.filter { $0 != Credentials.email }, id: \.self) { email in
                            Button {
                                reply("account:" + email)
                            } label: {
                                Label("Utiliser l'autre compte \(email)", systemImage: "person.crop.circle.badge.plus")
                            }
                        }
                        ForEach(appIDs, id: \.id) { item in
                            Button {
                                reply(item.id)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(item.name.isEmpty ? item.id : item.name)
                                    Text("\(item.id) · libéré le \(item.expires)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: { Text("Identifiants d'app") }
                }
            }
            .navigationTitle(prompt.kind == .twoFactor ? "Validation" : prompt.kind == .certificates ? "Certificats" : "Identifiants d'app")
            .toolbar { Button("Annuler") { reply(nil) } }
            .onDisappear { if !answered { prompt.answer(nil) } }
        }
        .interactiveDismissDisabled()
    }

    private var numbers: [(String, String)] {
        prompt.text.split(separator: "\n").filter { $0.hasPrefix("#") }.compactMap { line in
            let parts = line.dropFirst().split(separator: "\t", maxSplits: 1)
            return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
        }
    }

    private var certificates: [(serial: String, name: String, machine: String)] {
        prompt.text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return parts.count >= 3 ? (parts[0], parts[1], parts[2]) : nil
        }
    }

    private var appIDs: [(id: String, name: String, expires: String)] {
        prompt.text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return parts.count >= 3 ? (parts[0], parts[1], parts[2]) : nil
        }
    }

    private func reply(_ value: String?) {
        guard !answered else { return }
        answered = true
        prompt.answer(value)
        dismiss()
    }
}

// MARK: - Journal

struct JournalView: View {
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "Journal vide." : text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: text) { proxy.scrollTo("end") }
        }
        .navigationTitle("Journal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(copied ? "Copié" : "Copier") {
                    UIPasteboard.general.string = text
                    copied = true
                }
                ShareLink(item: AppModel.journalURL)
                Menu {
                    Button("Effacer le journal", role: .destructive) {
                        try? Data().write(to: AppModel.journalURL)
                        lastSize = .max
                        load()
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .task {
            while !Task.isCancelled {
                load()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @State private var lastSize: UInt64 = .max

    /// Les 400 dernières lignes, en ne lisant que la fin du fichier, et seulement s'il a changé.
    private func load() {
        let url = AppModel.journalURL
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        guard size != lastSize else { return }
        lastSize = size
        guard let handle = try? FileHandle(forReadingFrom: url) else { text = ""; return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: size > 96_000 ? size - 96_000 : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(400).joined(separator: "\n")
        if tail != text { text = tail }
    }
}

// MARK: - Identifiants d'app

struct AppIDsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var pending: AppIDItem?

    var body: some View {
        List {
            Section {
                if let left = model.appIDsLeft {
                    LabeledContent("Restants cette semaine", value: left)
                }
                if let error = model.accountError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                }
            } footer: { InfoNote {
                Text("Compte gratuit : 10 identifiants créés par période de 7 jours. Attention : en supprimer un ne rend pas d'emplacement tout de suite, Apple compte ceux créés sur 7 jours ; la place revient à la date d'expiration.")
            } }
            Section("Identifiants (\(model.appIDs.count))") {
                ForEach(model.appIDs) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name.isEmpty ? item.bundleID : item.name)
                        Text(item.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                        if !item.expires.isEmpty {
                            Text("Expire le \(item.expires)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Supprimer", role: .destructive) { pending = item }
                    }
                }
            }
        }
        .overlay { if model.accountLoading { ProgressView() } }
        .navigationTitle("Identifiants d'app")
        .task { await model.loadAppIDs() }
        .refreshable { await uninterrupted { await model.loadAppIDs() } }
        .confirmationDialog("Supprimer cet identifiant ?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { item in
            Button("Supprimer \(item.bundleID)", role: .destructive) { Task { await model.deleteAppID(item) } }
        } message: { item in
            Text("L'app « \(item.name) » déjà installée continue de marcher jusqu'à l'expiration de son profil, mais ne pourra plus être re-signée sous cet identifiant.")
        }
    }
}

// MARK: - Certificats

struct CertificatesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var pending: CertificateItem?

    var body: some View {
        List {
            Section {
                if let error = model.accountError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                }
            } footer: { InfoNote {
                Text("Compte gratuit : 2 certificats au maximum. Révoquer un certificat empêche de s'ouvrir les apps signées avec lui (par exemple via Sideloadly sur ce PC ou ce Mac) jusqu'à leur réinstallation.")
            } }
            Section("Certificats (\(model.certificates.count))") {
                ForEach(model.certificates) { cert in
                    HStack(spacing: 12) {
                        Image(systemName: icon(cert)).font(.title2).frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cert.ours ? "Cet iPhone (Solo)" : cert.machine.isEmpty ? "Appareil inconnu" : cert.machine)
                            Text(kind(cert)).font(.caption).foregroundStyle(.secondary)
                            if !cert.expires.isEmpty {
                                Text("Expire le \(cert.expires)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions {
                        Button("Révoquer", role: .destructive) { pending = cert }
                    }
                }
            }
        }
        .overlay { if model.accountLoading { ProgressView() } }
        .navigationTitle("Certificats")
        .task { await model.loadCertificates() }
        .refreshable { await uninterrupted { await model.loadCertificates() } }
        .confirmationDialog("Révoquer ce certificat ?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { cert in
            Button("Révoquer « \(cert.ours ? "cet iPhone" : cert.machine) »", role: .destructive) { Task { await model.revoke(cert) } }
        } message: { cert in
            Text(cert.ours
                 ? "Les apps installées par Solo (dont Solo) cesseront de s'ouvrir jusqu'à leur re-signature. Un nouveau certificat sera créé à la prochaine installation."
                 : "Les apps signées avec ce certificat sur « \(cert.machine) » cesseront de s'ouvrir jusqu'à leur réinstallation. Irréversible.")
        }
    }

    private func icon(_ cert: CertificateItem) -> String {
        let m = cert.machine.lowercased()
        if cert.ours || m.contains("iphone") { return "iphone" }
        if m.contains("mac") { return "laptopcomputer" }
        if m.hasPrefix("desktop-") || m.hasPrefix("laptop-") || m.contains("pc") { return "pc" }
        return "questionmark.app"
    }

    private func kind(_ cert: CertificateItem) -> String {
        switch icon(cert) {
        case "iphone": return "iPhone"
        case "laptopcomputer": return "Mac"
        case "pc": return "PC Windows"
        default: return cert.name
        }
    }
}

/// Fenêtre « Connexion impossible : Wi‑Fi requis ». À part de la vue principale :
/// dans la même expression, le compilateur n'arrive plus à vérifier les types.
struct WiFiRequiredAlert: ViewModifier {
    @ObservedObject var model: AppModel

    private var isPresented: Binding<Bool> {
        Binding(get: { model.wifiPrompt != nil && model.prompt == nil },
                set: { if !$0 { model.wifiPrompt = nil } })
    }

    func body(content: Content) -> some View {
        content.alert("Connexion impossible", isPresented: isPresented, presenting: model.wifiPrompt) { _ in
            Button("Réglages Wi‑Fi") { model.wifiPrompt = nil; NetworkMonitor.openWiFiSettings() }
            Button("OK", role: .cancel) { model.wifiPrompt = nil }
        } message: { p in
            Text(text(p))
        }
    }

    private func text(_ prompt: WiFiPrompt) -> String {
        if let queued = prompt.queued {
            return "Connecte l'iPhone à un réseau Wi‑Fi.\n\n\(queued)"
        }
        return String(localized: "Wi‑Fi requis pour parler à l'iPhone. Connecte-toi à un réseau Wi‑Fi, puis réessaie.")
    }
}

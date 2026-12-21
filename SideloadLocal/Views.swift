import SwiftUI
import UniformTypeIdentifiers
import AppIntents

extension UTType {
    static let ipa = UTType(importedAs: "com.apple.itunes.ipa")
}

@main
struct SideloadLocalApp: App {
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppModel.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.tab) {
                AppsView().tabItem { Label("Apps", systemImage: "square.stack.3d.up") }.tag(0)
                AccountView().tabItem { Label("Compte", systemImage: "person.crop.circle") }.tag(1)
                SettingsView().tabItem { Label("Réglages", systemImage: "gearshape") }.tag(2)
            }
            .environmentObject(model)
            .onOpenURL { url in if url.pathExtension.lowercased() == "ipa" { model.importIPA(url) } }
            .sheet(item: $model.prompt) { prompt in PromptView(prompt: prompt) }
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
                Text("Sideload Local \(update.version) est disponible (tu as la \(AppModel.currentVersion)).")
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: Task {
                    await model.checkForUpdate()
                    await model.autoRefreshNow(.open)
                }
                case .background: model.scheduleBackgroundRefresh()
                default: break
                }
            }
            .task { if model.autoRefresh { model.requestNotifications() } }
        }
    }
}

// MARK: - Raccourcis

/// « Re-signer les apps » : à mettre dans une automatisation Raccourcis
/// (ex. tous les jours à 4 h, exécuter immédiatement).
struct RefreshAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Re-signer les apps"
    static var description = IntentDescription("Re-signe les apps qui expirent bientôt, puis Sideload Local lui-même. LocalDevVPN doit être connecté.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        await model.autoRefreshNow(.shortcut)
        return .result(dialog: IntentDialog(stringLiteral: model.lastAutoSummary.isEmpty ? "Terminé." : model.lastAutoSummary))
    }
}

struct SideloadLocalShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAppsIntent(),
                    phrases: ["Re-signer les apps avec \(.applicationName)"],
                    shortTitle: "Re-signer les apps",
                    systemImageName: "arrow.clockwise")
    }
}

// MARK: - Apps

struct AppsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var importing = false

    var body: some View {
        NavigationStack {
            List {
                if !model.hasPairing {
                    Section {
                        Label("Importe GPSLocal-iPhone.plist dans Réglages pour commencer.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
                UpdateBanner()
                Section {
                    if model.apps.isEmpty {
                        Text("Ajoute une IPA avec le bouton +, ou ouvre un fichier .ipa avec Sideload Local depuis Fichiers ou Safari.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.apps) { app in AppRow(app: app) }
                        .onDelete { indexes in indexes.map { model.apps[$0] }.forEach(model.remove) }
                        .deleteDisabled(model.isBusy)
                } header: {
                    Text("Mes apps")
                } footer: {
                    Text("Avec un identifiant Apple gratuit : 3 apps à la fois, à re-signer tous les 7 jours. LocalDevVPN doit être connecté.")
                }
                Section("Sideload Local") {
                    Button {
                        Task { await model.refreshSelf() }
                    } label: {
                        HStack(spacing: 12) {
                        AppIconView(url: Bundle.main.url(forResource: "AppIcon60x60@2x", withExtension: "png"))
                        VStack(alignment: .leading) {
                            Text("Re-signer Sideload Local (7 jours)")
                            if let date = model.selfExpiresAt {
                                Text("Expire \(date.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        }
                    }
                    .disabled(model.isBusy)
                }
                if !model.log.isEmpty {
                    Section("Journal") {
                        ForEach(Array(model.log.suffix(20).enumerated().reversed()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Sideload Local")
            .toolbar {
                Button { importing = true } label: { Image(systemName: "plus") }.disabled(model.isBusy)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.ipa, .zip, .data]) { result in
                if case let .success(url) = result { model.importIPA(url) }
            }
        }
    }
}

struct AppRow: View {
    @EnvironmentObject private var model: AppModel
    let app: SideloadedApp

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                AppIconView(url: app.iconURL)
                VStack(alignment: .leading) {
                    Text(app.name).font(.headline)
                    if let expires = app.expiresAt {
                        Text(expires < Date() ? "Expirée : re-signe-la"
                             : model.autoRefresh ? "Expire \(expires.formatted(.relative(presentation: .named))) · re-signée auto \(model.refreshDate(expires).formatted(.relative(presentation: .named)))"
                             : "Expire \(expires.formatted(.relative(presentation: .named)))")
                            .font(.caption)
                            .foregroundStyle(expires < Date().addingTimeInterval(24 * 3600) ? .red : .secondary)
                    } else {
                        Text("Pas encore installée").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(app.installedAt == nil ? "Installer" : "Re-signer") {
                    Task { await model.install(app) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy)
            }
            if model.busyApp == app.id {
                ProgressView(value: model.progress) { Text(model.step).font(.caption) }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Icône d'app aux coins arrondis, ou une icône neutre si l'IPA n'en a pas.
struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 48

    var body: some View {
        Group {
            if let url, let image = UIImage(contentsOfFile: url.path) {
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

// MARK: - Compte

struct AccountView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                if let id = model.appleID {
                    Section {
                        LabeledContent("Identifiant Apple", value: id)
                        LabeledContent("État", value: model.loggedIn ? "Connecté" : "Connexion au prochain envoi")
                        Button("Oublier cet identifiant", role: .destructive) { model.logout() }
                    } footer: {
                        Text("Le mot de passe est gardé uniquement dans le trousseau de cet iPhone, pour re-signer les apps sans le retaper.")
                    }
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
        } footer: {
            Text("Sert à créer le certificat gratuit qui signe tes apps, comme Sideloadly. Un compte Apple secondaire est conseillé. Le mot de passe est envoyé uniquement à Apple.")
        }
    }
}

// MARK: - Réglages

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(model.hasPairing ? "Remplacer GPSLocal-iPhone.plist" : "Importer GPSLocal-iPhone.plist") { importing = true }
                } header: {
                    Text("Appairage")
                } footer: {
                    Text("Le même fichier que GPS Local, créé une fois avec gpslocal-pair sur un Mac ou un PC.")
                }
                Section {
                    LabeledContent("IP (tunnel)") {
                        TextField("10.7.0.1", text: $model.deviceIP)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Serveur anisette") {
                        TextField("https://ani.iloader.app", text: $model.anisetteURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Connexion")
                } footer: {
                    Text("Le serveur anisette fournit les identifiants de « machine » demandés par Apple à la connexion ; il ne reçoit jamais ton mot de passe. Changement pris en compte en quittant cet onglet.")
                }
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
                } footer: {
                    Text("Les apps (puis Sideload Local lui-même) sont re-signées à l'ouverture de l'app et en arrière-plan quand iOS le permet. Pour une heure fixe : app Raccourcis › Automatisation › Heure de la journée › action « Re-signer les apps » › Exécuter immédiatement. LocalDevVPN doit être connecté (active « Connexion à la demande »). Si Apple demande un code, une notification te prévient.")
                }
                Section {
                    Button { model.showUpdates = true } label: {
                        LabeledContent {
                            if model.latestKnownUpdate != nil {
                                Text("1").font(.caption.bold()).foregroundStyle(.white)
                                    .frame(minWidth: 20, minHeight: 20).background(Circle().fill(.green))
                            } else {
                                Text(AppModel.currentVersion)
                            }
                        } label: {
                            Label("Mises à jour", systemImage: "arrow.down.circle")
                        }
                    }
                    .foregroundStyle(.primary)
                }
                Section {
                    NavigationLink("Journal") { JournalView() }
                } header: {
                    Text("Diagnostic")
                } footer: {
                    Text("Tout ce que fait l'app, étape par étape. En cas de problème, partage-le : il ne contient ni ton mot de passe ni tes jetons.")
                }
                CreditsSection(app: "Sideload Local")
            }
            .navigationTitle("Réglages")
            .navigationDestination(isPresented: $model.showUpdates) { UpdateView() }
            .onDisappear { model.saveSettings() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
                if case let .success(url) = result { model.importPairing(url) }
            }
        }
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
        case .downloading: return "Téléchargement de Sideload Local \(update.version)…"
        case .ready: return "Sideload Local \(update.version) est prête : touche pour redémarrer."
        case .installing: return "Installation de Sideload Local \(update.version)…"
        default: return "Mise à jour disponible : Sideload Local \(update.version)"
        }
    }
}

/// Écran Mises à jour : rechercher, télécharger (barre d'avancée), journal, redémarrer.
struct UpdateView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    AppIconView(url: Bundle.main.url(forResource: "AppIcon60x60@2x", withExtension: "png"), size: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sideload Local").font(.headline)
                        Text("Version \(AppModel.currentVersion)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section { status } footer: { footer }
            if case .available(let update) = model.updatePhase, !update.notes.isEmpty {
                Section("Nouveautés") {
                    Text(update.notes).font(.callout).textSelection(.enabled)
                }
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
        .refreshable { if !model.isUpdating { await model.checkForUpdate(manual: true) } }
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
            Text("« Redémarrer » installe la nouvelle version par-dessus l'app, qui se ferme ensuite : rouvre-la. Tes apps et réglages sont gardés. LocalDevVPN doit être connecté.")
        case .installing:
            Text("Ne quitte pas l'app. Elle se fermera toute seule à la fin.")
        default:
            Text("Les mises à jour viennent des releases GitHub de Sideload Local et s'installent directement sur l'iPhone, sans ordinateur.")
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

    /// Les 400 dernières lignes.
    private func load() {
        guard let data = try? Data(contentsOf: AppModel.journalURL) else { text = ""; return }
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
            } footer: {
                Text("Compte gratuit : 10 identifiants créés par période de 7 jours. Attention : en supprimer un ne rend pas d'emplacement tout de suite, Apple compte ceux créés sur 7 jours ; la place revient à la date d'expiration.")
            }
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
        .refreshable { await model.loadAppIDs() }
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
            } footer: {
                Text("Compte gratuit : 2 certificats au maximum. Révoquer un certificat empêche de s'ouvrir les apps signées avec lui (par exemple via Sideloadly sur ce PC ou ce Mac) jusqu'à leur réinstallation.")
            }
            Section("Certificats (\(model.certificates.count))") {
                ForEach(model.certificates) { cert in
                    HStack(spacing: 12) {
                        Image(systemName: icon(cert)).font(.title2).frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cert.ours ? "Cet iPhone (Sideload Local)" : cert.machine.isEmpty ? "Appareil inconnu" : cert.machine)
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
        .refreshable { await model.loadCertificates() }
        .confirmationDialog("Révoquer ce certificat ?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { cert in
            Button("Révoquer « \(cert.ours ? "cet iPhone" : cert.machine) »", role: .destructive) { Task { await model.revoke(cert) } }
        } message: { cert in
            Text(cert.ours
                 ? "Les apps installées par Sideload Local (dont Sideload Local) cesseront de s'ouvrir jusqu'à leur re-signature. Un nouveau certificat sera créé à la prochaine installation."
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

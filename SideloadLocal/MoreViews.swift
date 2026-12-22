import SwiftUI

// MARK: - Apparence

/// Couleurs d'accent proposées.
enum AccentChoice: String, CaseIterable, Identifiable {
    case violet, bleu, vert, orange, rose, rouge, menthe, gris
    var id: String { rawValue }
    var color: Color {
        switch self {
        case .violet: return Color(red: 0.45, green: 0.32, blue: 0.98)
        case .bleu: return .blue
        case .vert: return .green
        case .orange: return .orange
        case .rose: return .pink
        case .rouge: return .red
        case .menthe: return .mint
        case .gris: return .gray
        }
    }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// Icônes de l'app proposées (déclarées dans Info.plist › CFBundleAlternateIcons).
struct AppIconChoice: Identifiable {
    let id: String
    let title: String
    /// Nom pour setAlternateIconName (nil = icône d'origine).
    let alternate: String?
    var preview: URL? { Bundle.main.url(forResource: alternate.map { "AppIcon-\($0)60x60@2x" } ?? "AppIcon60x60@2x", withExtension: "png") }

    static let all: [AppIconChoice] = [AppIconChoice(id: "origine", title: "Violet", alternate: nil)]
        + ["Bleu", "Vert", "Orange", "Rose", "Clair", "Noir", "Neon"].map { AppIconChoice(id: $0, title: $0 == "Neon" ? "Néon" : $0, alternate: $0) }
}

extension View {
    /// Fond « Liquid Glass » (iOS 26) si activé, sinon un fond coloré simple.
    @ViewBuilder
    func slCard(_ tint: Color, glass: Bool) -> some View {
        #if compiler(>=6.2)
        if glass, #available(iOS 26.0, *) {
            self.padding(12).glassEffect(.regular.tint(tint.opacity(0.35)).interactive(), in: .rect(cornerRadius: 18))
        } else {
            self.padding(12).background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(tint.opacity(0.16)))
        }
        #else
        self.padding(12).background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(tint.opacity(0.16)))
        #endif
    }
}

struct AppearanceView: View {
    @AppStorage("theme") private var theme = "system"
    @AppStorage("accent") private var accent = AccentChoice.violet.rawValue
    @AppStorage("liquidGlass") private var liquidGlass = true
    @AppStorage("reduceAnimations") private var reduceAnimations = false
    @State private var currentIcon = UIApplication.shared.alternateIconName
    @State private var iconError: String?

    var body: some View {
        Form {
            Section("Thème") {
                Picker("Apparence", selection: $theme) {
                    Text("Système").tag("system")
                    Text("Clair").tag("light")
                    Text("Sombre").tag("dark")
                }
                .pickerStyle(.segmented)
            }
            Section("Couleur") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 14) {
                    ForEach(AccentChoice.allCases) { choice in
                        Button {
                            accent = choice.rawValue
                        } label: {
                            VStack(spacing: 4) {
                                Circle().fill(choice.color).frame(width: 34, height: 34)
                                    .overlay(Circle().stroke(Color.primary, lineWidth: accent == choice.rawValue ? 3 : 0).padding(-4))
                                Text(choice.title).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }
            Section {
                Toggle("Effet Liquid Glass", isOn: $liquidGlass)
                Toggle("Réduire les animations", isOn: $reduceAnimations)
            } footer: { InfoNote {
                Text("Liquid Glass s'applique aux bannières et cartes de Sideload Local (iOS 26 ou plus). Les barres d'iOS suivent toujours le réglage du système.")
            } }
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 16) {
                    ForEach(AppIconChoice.all) { icon in
                        Button {
                            setIcon(icon)
                        } label: {
                            VStack(spacing: 6) {
                                AppIconView(url: icon.preview, size: 58)
                                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(Color.accentColor, lineWidth: currentIcon == icon.alternate ? 3 : 0).padding(-3))
                                Text(icon.title).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
                if let iconError { Text(iconError).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Icône de l'app")
            } footer: { InfoNote {
                Text("iOS affiche une petite fenêtre de confirmation quand l'icône change.")
            } }
        }
        .navigationTitle("Apparence")
    }

    private func setIcon(_ icon: AppIconChoice) {
        guard UIApplication.shared.supportsAlternateIcons else { iconError = "Cet iPhone ne permet pas de changer l'icône."; return }
        UIApplication.shared.setAlternateIconName(icon.alternate) { error in
            DispatchQueue.main.async {
                if let error { iconError = error.localizedDescription } else { currentIcon = icon.alternate; iconError = nil }
            }
        }
    }
}

// MARK: - Serveurs anisette

struct AnisetteServersView: View {
    @EnvironmentObject private var model: AppModel
    static let known = ["https://ani.iloader.app", "https://ani.sidestore.io", "https://ani.sidestore.app", "https://ani.sidestore.zip"]
    @State private var results: [String: String] = [:]
    @State private var custom = ""

    var body: some View {
        List {
            Section {
                ForEach(Self.known + (Self.known.contains(model.anisetteURL) ? [] : [model.anisetteURL]), id: \.self) { url in
                    Button {
                        model.anisetteURL = url
                        model.saveSettings()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(string: url)?.host ?? url).foregroundStyle(.primary)
                                if let r = results[url] { Text(r).font(.caption).foregroundStyle(r.hasPrefix("OK") ? .green : .red) }
                            }
                            Spacer()
                            if model.anisetteURL == url { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                    }
                    .disabled(model.isBusy)
                }
            } footer: { InfoNote {
                Text("Le serveur anisette fournit les identifiants de « machine » demandés par Apple. Il ne reçoit jamais ton mot de passe. Si la connexion échoue, essaie un autre serveur.")
            } }
            Section("Autre serveur") {
                TextField("https://…", text: $custom)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Utiliser ce serveur") {
                    model.anisetteURL = custom.trimmingCharacters(in: .whitespaces)
                    model.saveSettings()
                }
                .disabled(!custom.hasPrefix("https://") || model.isBusy)
            }
        }
        .navigationTitle("Serveur anisette")
        .toolbar { Button("Tester") { Task { await testAll() } } }
        .task { await testAll() }
    }

    /// Temps de réponse de chaque serveur (GET /v3/client_info).
    private func testAll() async {
        await withTaskGroup(of: (String, String).self) { group in
            for url in Self.known {
                group.addTask {
                    let start = Date()
                    guard let u = URL(string: url + "/v3/client_info") else { return (url, "Lien invalide") }
                    var request = URLRequest(url: u)
                    request.timeoutInterval = 8
                    do {
                        let (_, response) = try await URLSession.shared.data(for: request)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        return (url, status == 200 ? "OK · \(ms) ms" : "Erreur \(status)")
                    } catch {
                        return (url, "Injoignable")
                    }
                }
            }
            for await (url, text) in group { results[url] = text }
        }
    }
}

// MARK: - Limite de 3 apps

struct LimitPromptView: View {
    @EnvironmentObject private var model: AppModel
    let prompt: LimitPrompt
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Avec un identifiant Apple gratuit, iOS n'accepte que 3 apps à la fois (Sideload Local compris). Choisis une app à retirer de l'iPhone pour installer « \(prompt.app.name) ». Son IPA reste dans Sideload Local : tu pourras la réinstaller plus tard (ses données seront perdues).")
                        .font(.callout)
                }
                Section("Retirer de l'iPhone") {
                    ForEach(prompt.candidates) { app in
                        Button {
                            dismiss()
                            Task { await model.freeSlot(removing: app, for: prompt) }
                        } label: {
                            HStack(spacing: 12) {
                                AppIconView(url: app.iconURL, size: 40)
                                VStack(alignment: .leading) {
                                    Text(app.name).foregroundStyle(.primary)
                                    if let e = app.expiresAt { Text("Expire \(e.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Image(systemName: "trash").foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
            .navigationTitle("3 apps au maximum")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Annuler") { model.limitPrompt = nil; dismiss() } }
        }
    }
}

// MARK: - Détail d'une app : versions, source, signature

struct AppDetailView: View {
    @EnvironmentObject private var model: AppModel
    let appID: UUID
    @State private var versions: [AvailableVersion] = []
    @State private var note: String?
    @State private var loading = false
    @State private var sourceText = ""
    @State private var confirm: AvailableVersion?
    @State private var showRemove = false
    @State private var attaching = false

    private var app: SideloadedApp? { model.apps.first { $0.id == appID } }

    var body: some View {
        if let app {
            List {
                Section {
                    HStack(spacing: 14) {
                        AppIconView(url: app.iconURL, size: 64)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name).font(.title3.bold())
                            Text(app.bundleID ?? app.sourceBundleID ?? "").font(.caption.monospaced()).foregroundStyle(.secondary)
                            if let v = app.displayVersion { Text("Version \(v)").font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }
                    .padding(.vertical, 4)
                    if let e = app.expiresAt {
                        LabeledContent("Expire", value: e.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let account = app.appleAccount, model.certificate(for: app) == nil {
                        LabeledContent("Compte Apple", value: AppModel.censor(account))
                    }
                    if app.onDevice == true, let signer = app.deviceSigner, app.installedAt == nil {
                        LabeledContent("Signée par", value: signer)
                    }
                    if !(app.fingerprint ?? []).isEmpty {
                        LabeledContent("Mod", value: (app.fingerprint ?? []).joined(separator: ", "))
                    }
                }
                if let update = app.available {
                    Section {
                        UpdateCard(app: app, update: update)
                    }
                }
                Section {
                    if app.hasIPA {
                        Button(app.isInstalled ? "Re-signer et installer" : "Installer") { Task { await model.install(app) } }
                        Button("Signer (créer l'IPA signée)") { Task { await model.exportSigned(app) } }
                    }
                    if app.hasPrevious {
                        Button("Revenir à la version précédente\(app.previousVersion.map { " (\($0))" } ?? "")") { Task { await model.rollback(app) } }
                    }
                    if app.isInstalled, app.bundleID != nil {
                        Button("Retirer de l'iPhone…", role: .destructive) { showRemove = true }
                    }
                    NavigationLink { SignerPickerView(appID: app.id) } label: {
                        LabeledContent("Signé avec", value: model.signerName(for: app))
                    }
                    Button(app.hasIPA ? "Remplacer l'IPA…" : "Ajouter l'IPA…") { attaching = true }
                }
                .disabled(model.isBusy)
                if model.busyApp == app.id {
                    Section { ProgressView(value: model.progress) { Text(model.step).font(.caption) } }
                }
                sourceSection(app)
                if app.source != nil { versionsSection(app) }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $attaching, allowedContentTypes: [.ipa, .zip, .data]) { result in
                if case let .success(url) = result { model.attachIPA(url, to: app) }
            }
            .task(id: app.source) { await loadVersions(app) }
            .refreshable { await loadVersions(app) }
            .confirmationDialog("Installer \(confirm?.version ?? "") ?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                                titleVisibility: .visible, presenting: confirm) { v in
                Button(model.order(of: v, for: app, in: versions) == .older ? "Rétrograder vers \(v.version)" : "Installer \(v.version)",
                       role: model.order(of: v, for: app, in: versions) == .older ? .destructive : nil) {
                    Task { await model.installVersion(v, for: app, explicit: true) }
                }
            } message: { v in
                Text(confirmMessage(v, app))
            }
            .confirmationDialog("Retirer « \(app.name) » de l'iPhone ?", isPresented: $showRemove, titleVisibility: .visible) {
                Button("Retirer", role: .destructive) { Task { await model.removeFromDevice(app) } }
            } message: {
                Text(app.hasIPA ? "Ses données sur l'iPhone sont supprimées. L'IPA reste dans Sideload Local pour la réinstaller." : "Ses données sont supprimées, et elle disparaît de la liste (pas d'IPA gardée).")
            }
        } else {
            Text("App introuvable.").foregroundStyle(.secondary)
        }
    }

    private func confirmMessage(_ v: AvailableVersion, _ app: SideloadedApp) -> String {
        switch model.order(of: v, for: app, in: versions) {
        case .older: return "C'est une version plus ancienne que la tienne (\(app.displayVersion ?? "?")). Tu risques de perdre des fonctions. L'IPA actuelle est gardée pour revenir en arrière."
        case .same: return "C'est la version que tu as déjà."
        case .unknown: return "Impossible de savoir si elle est plus récente que la tienne (\(app.displayVersion ?? "?")). L'IPA actuelle est gardée pour revenir en arrière."
        case .newer: return "Version plus récente. L'IPA actuelle est gardée pour revenir en arrière."
        }
    }

    @ViewBuilder private func sourceSection(_ app: SideloadedApp) -> some View {
        Section {
            if let source = app.source {
                LabeledContent("Source", value: source.label)
                Button("Retirer la source", role: .destructive) { model.setSource(nil, for: app) }
            } else if let suggested = app.suggestedSource {
                Text("Source trouvée automatiquement : \(suggested.label)").font(.callout)
                HStack {
                    Button("Utiliser") { model.acceptSuggestion(for: app) }.buttonStyle(.borderedProminent)
                    Button("Ignorer") { model.rejectSuggestion(for: app) }.buttonStyle(.bordered)
                }
            }
            TextField("Lien GitHub ou source AltStore", text: $sourceText)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(app.source == nil ? "Définir la source" : "Changer la source") {
                if let s = UpdateSource.parse(sourceText) { model.setSource(s, for: app); sourceText = "" } else { note = "Lien non reconnu : colle un lien github.com/… ou l'URL d'une source AltStore." }
            }
            .disabled(sourceText.isEmpty)
        } header: {
            Text("Source des mises à jour")
        } footer: { InfoNote {
            Text("Sideload Local ne propose que des versions plus récentes que la tienne, de cette source seulement. Avant d'installer, il vérifie dans l'IPA que c'est la même app, pas plus ancienne, et le même mod.")
        } }
    }

    @ViewBuilder private func versionsSection(_ app: SideloadedApp) -> some View {
        Section {
            if loading { HStack { ProgressView(); Text("Lecture de la source…").foregroundStyle(.secondary) } }
            if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            ForEach(versions) { v in
                Button {
                    confirm = v
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(v.version).font(.body.monospacedDigit()).foregroundStyle(.primary)
                                badge(model.order(of: v, for: app, in: versions), installed: v.version == model.baseline(for: app, in: versions))
                                if v.prerelease { Text("bêta").font(.caption2.bold()).foregroundStyle(.orange) }
                            }
                            Text([v.date?.formatted(date: .abbreviated, time: .omitted),
                                  v.size > 0 ? ByteCountFormatter.string(fromByteCount: v.size, countStyle: .file) : nil]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.down.circle").foregroundStyle(Color.accentColor)
                    }
                }
                .disabled(model.isBusy)
            }
        } header: {
            Text("Toutes les versions (\(versions.count))")
        } footer: { InfoNote {
            Text("Touche une version pour l'installer, y compris une plus ancienne (après confirmation).")
        } }
    }

    @ViewBuilder private func badge(_ order: VersionOrder, installed: Bool) -> some View {
        if installed {
            Text("installée").font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(.green))
        } else if order == .newer {
            Text("plus récente").font(.caption2.bold()).foregroundStyle(.green)
        } else if order == .older {
            Text("plus ancienne").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func loadVersions(_ app: SideloadedApp) async {
        guard app.source != nil else { versions = []; return }
        loading = true
        defer { loading = false }
        do {
            let result = try await model.versions(for: app)
            versions = result.versions
            note = result.note
        } catch {
            note = error.localizedDescription
        }
    }
}

/// Bannière « Nouvelle version de … » avec Mettre à jour / Ignorer.
struct UpdateCard: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("liquidGlass") private var liquidGlass = true
    let app: SideloadedApp
    let update: AvailableVersion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                AppIconView(url: app.iconURL, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Nouvelle version de \(app.name)").font(.subheadline.bold())
                    Text("\(app.displayVersion ?? "?") → \(update.version) · \(update.sourceName)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !update.notes.isEmpty {
                Text(update.notes).font(.caption).lineLimit(3).foregroundStyle(.secondary)
            }
            HStack {
                Button("Mettre à jour") { Task { await model.installVersion(update, for: app, explicit: false) } }
                    .buttonStyle(.borderedProminent).tint(.green)
                Button("Ignorer cette version") { model.ignore(update, for: app) }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            .disabled(model.isBusy)
            if model.busyApp == app.id {
                ProgressView(value: model.progress) { Text(model.step).font(.caption) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .slCard(.green, glass: liquidGlass)
    }
}

// MARK: - Onglet Sources

struct SourcesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var newSource = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.appsWithUpdates.isEmpty {
                        Text(model.checkingAppUpdates ? "Recherche des nouvelles versions…" : (model.appUpdatesSummary.isEmpty ? "Aucune mise à jour pour l'instant." : model.appUpdatesSummary))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.appsWithUpdates) { app in
                        if let update = app.available {
                            UpdateCard(app: app, update: update).listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                        }
                    }
                    Button {
                        Task { await model.checkAppUpdates(manual: true) }
                    } label: {
                        HStack {
                            Label("Rechercher les mises à jour", systemImage: "arrow.clockwise")
                            Spacer()
                            if model.checkingAppUpdates { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(model.checkingAppUpdates)
                } header: {
                    Text("Mises à jour des apps")
                } footer: { InfoNote {
                    Text("Pour les apps qui ont une source (lien GitHub ou source AltStore). Jamais de version plus ancienne proposée toute seule.")
                } }

                let suggestions = model.apps.filter { $0.suggestedSource != nil }
                if !suggestions.isEmpty {
                    Section {
                        ForEach(suggestions) { app in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    AppIconView(url: app.iconURL, size: 32)
                                    VStack(alignment: .leading) {
                                        Text(app.name).font(.subheadline.bold())
                                        Text(app.suggestedSource?.label ?? "").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                HStack {
                                    Button("Utiliser cette source") { model.acceptSuggestion(for: app) }.buttonStyle(.borderedProminent)
                                    Button("Ignorer") { model.rejectSuggestion(for: app) }.buttonStyle(.bordered)
                                }
                                .controlSize(.small)
                            }
                        }
                    } header: {
                        Text("Sources trouvées automatiquement")
                    } footer: { InfoNote {
                        Text("Trouvées par identifiant d'app (sources AltStore) ou par nom (GitHub). À confirmer : avant toute mise à jour, Sideload Local vérifie que c'est la même app et le même mod.")
                    } }
                }

                Section {
                    ForEach(SourceStore.userSources, id: \.self) { link in
                        NavigationLink { CatalogView(link: link) } label: {
                            Label(URL(string: link)?.host ?? link, systemImage: "shippingbox")
                        }
                    }
                    .onDelete { $0.map { SourceStore.userSources[$0] }.forEach(model.removeUserSource) }
                    TextField("Lien d'une source AltStore ou d'un dépôt GitHub", text: $newSource)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Ajouter") {
                        let link = newSource
                        newSource = ""
                        model.startLink(link)
                    }
                    .disabled(newSource.isEmpty || model.isBusy)
                } header: {
                    Text("Mes sources")
                } footer: { InfoNote {
                    Text("Une source AltStore / SideStore (lien .json) donne une liste d'apps à installer. Un lien GitHub (github.com/…/…) ajoute la dernière .ipa du dépôt à Mes apps et le garde comme source. Un dépôt qui ne publie que des .deb ne peut pas servir : un .deb est un tweak pour iPhone jailbreaké, pas une app.")
                } }
            }
            .navigationTitle("Sources")
            .refreshable { await model.checkAppUpdates(manual: true) }
        }
    }
}

/// Apps d'une source AltStore.
struct CatalogView: View {
    @EnvironmentObject private var model: AppModel
    let link: String
    @State private var catalog: SourceClient.Catalog?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if catalog == nil && error == nil { HStack { ProgressView(); Text("Lecture de la source…").foregroundStyle(.secondary) } }
            ForEach(catalog?.apps ?? []) { app in
                HStack(spacing: 12) {
                    AsyncImage(url: app.iconURL) { image in image.resizable() } placeholder: { Color(.secondarySystemFill) }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.subheadline.bold())
                        Text([app.versions.first?.version, app.developer.isEmpty ? nil : app.developer].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if !app.subtitle.isEmpty { Text(app.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer()
                    Button(model.apps.contains { $0.sourceBundleID == app.bundleID && $0.hasIPA } ? "Mettre à jour" : "Obtenir") {
                        if let existing = model.apps.first(where: { $0.sourceBundleID == app.bundleID && $0.hasIPA }), let v = app.versions.first {
                            let source = UpdateSource(kind: .altstore, location: link)
                            if existing.source != source { model.setSource(source, for: existing) }
                            Task { await model.installVersion(v, for: existing, explicit: false) }
                        } else {
                            model.startCatalogApp(app, sourceURL: link)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isBusy || app.versions.isEmpty)
                }
            }
        }
        .navigationTitle(catalog?.name ?? "Source")
        .task {
            guard let url = URL(string: link) else { error = "Lien invalide."; return }
            do { catalog = try await SourceClient.catalog(url) } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Comptes Apple

struct AccountsSection: View {
    @EnvironmentObject private var model: AppModel
    @State private var adding = false

    var body: some View {
        Section {
            ForEach(model.accounts, id: \.self) { email in
                Button {
                    model.switchAccount(email)
                } label: {
                    HStack {
                        Label(email, systemImage: email == model.appleID ? "person.crop.circle.fill.badge.checkmark" : "person.crop.circle")
                            .foregroundStyle(.primary)
                        Spacer()
                        if email == model.appleID { Text("actif").font(.caption).foregroundStyle(.green) }
                    }
                }
                .swipeActions { Button("Oublier", role: .destructive) { model.removeAccount(email) } }
                .disabled(model.isBusy)
            }
            Button { adding = true } label: { Label("Ajouter un compte Apple", systemImage: "plus") }
            Toggle("Changer de compte si plus d'identifiant d'app", isOn: $model.autoSwitchAccount)
        } header: {
            Text("Comptes Apple (\(model.accounts.count))")
        } footer: { InfoNote {
            Text("Touche un compte pour l'utiliser. Chaque app est re-signée avec le compte qui l'a installée. Quand un compte n'a plus d'identifiant d'app (0 sur 10), Sideload Local peut passer tout seul au compte suivant.")
        } }
        .sheet(isPresented: $adding) {
            NavigationStack {
                Form { LoginForm() }
                    .navigationTitle("Ajouter un compte")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Fermer") { adding = false } }
            }
            .environmentObject(model)
        }
    }
}


// MARK: - Signer avec

/// Choix de la signature : comptes Apple et certificats importés, avec leur validité.
/// `appID` nil : signature par défaut des nouvelles apps.
struct SignerPickerView: View {
    @EnvironmentObject private var model: AppModel
    var appID: UUID?
    @State private var statuses: [UUID: CertificateStatus] = [:]
    @State private var addingAccount = false
    @State private var addingCertificate = false

    private var app: SideloadedApp? { appID.flatMap { id in model.apps.first { $0.id == id } } }

    /// Signature choisie : « apple:<email> » ou l'identifiant du certificat.
    private var selected: String {
        if let app {
            if let cert = model.certificate(for: app) { return cert.id.uuidString }
            return "apple:" + (app.appleAccount ?? model.appleID ?? "")
        }
        return model.defaultCertificate?.id.uuidString ?? "apple:" + (model.appleID ?? "")
    }

    var body: some View {
        List {
            Section {
                ForEach(model.accounts, id: \.self) { email in
                    Button { choose(account: email) } label: {
                        row(title: email, detail: String(localized: "Certificat gratuit · 7 jours par installation"),
                            status: email == model.appleID ? String(localized: "Compte actif") : nil, statusColor: .green,
                            icon: "person.crop.circle", checked: selected == "apple:" + email)
                    }
                }
                Button { addingAccount = true } label: { Label("Ajouter un compte Apple", systemImage: "plus") }
            } header: {
                Text("Comptes Apple")
            }
            Section {
                ForEach(model.importedCertificates) { cert in
                    Button { choose(certificate: cert) } label: {
                        row(title: cert.title, detail: expiry(cert), status: statusText(statuses[cert.id], cert),
                            statusColor: statusColor(statuses[cert.id], cert), icon: "checkmark.seal",
                            checked: selected == cert.id.uuidString)
                    }
                }
                Button { addingCertificate = true } label: { Label("Importer un certificat…", systemImage: "plus") }
            } header: {
                Text("Certificats importés")
            } footer: { InfoNote {
                Text("La révocation est vérifiée auprès d'Apple (OCSP) à l'ouverture de cet écran. « Inconnu » : Apple n'a pas pu répondre (pas de réseau, certificat d'une autre autorité…). Une app re-signée avec un autre compte ou un autre certificat peut être installée comme une deuxième app si le profil ne permet pas de garder son identifiant.")
            } }
        }
        .navigationTitle("Signé avec")
        .task {
            for cert in model.importedCertificates {
                statuses[cert.id] = await CertificateStore.status(of: cert)
            }
        }
        .sheet(isPresented: $addingAccount) {
            NavigationStack {
                Form { LoginForm() }
                    .navigationTitle("Ajouter un compte").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Fermer") { addingAccount = false } }
            }
            .environmentObject(model)
        }
        .sheet(isPresented: $addingCertificate) { ImportCertificateView().environmentObject(model) }
    }

    private func row(title: String, detail: String, status: String?, statusColor: Color, icon: String, checked: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 30).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                if let status { Text(status).font(.caption.weight(.semibold)).foregroundStyle(statusColor) }
            }
            Spacer()
            if checked { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
        }
    }

    private func expiry(_ cert: ImportedCertificate) -> String {
        guard let date = cert.expires else { return cert.name }
        let left = RemainingTime.text(date, installed: true)
        return cert.isExpired ? String(localized: "Expiré le \(date.formatted(date: .abbreviated, time: .omitted))")
                              : String(localized: "Encore \(left) · jusqu'au \(date.formatted(date: .abbreviated, time: .omitted))")
    }

    private func statusText(_ status: CertificateStatus?, _ cert: ImportedCertificate) -> String {
        switch status {
        case .valid: return String(localized: "Valide (non révoqué)")
        case .revoked: return String(localized: "Révoqué")
        case .expired: return String(localized: "Expiré")
        case .unknown: return String(localized: "Révocation : inconnu")
        case nil: return String(localized: "Vérification…")
        }
    }

    private func statusColor(_ status: CertificateStatus?, _ cert: ImportedCertificate) -> Color {
        switch status {
        case .valid: return .green
        case .revoked, .expired: return .red
        default: return .secondary
        }
    }

    private func choose(account email: String) {
        if let app {
            model.setAppleAccount(email, for: app)
        } else {
            model.defaultSigner = "apple"
            model.switchAccount(email)
        }
    }

    private func choose(certificate cert: ImportedCertificate) {
        if let app { model.setSigner(cert.id.uuidString, for: app) } else { model.defaultSigner = cert.id.uuidString }
    }
}


// MARK: - Langue

struct LanguageView: View {
    static let choices: [(code: String?, title: String)] = [(nil, "Langue de l'iPhone"), ("fr", "Français"), ("en", "English")]
    @State private var current: String? = (UserDefaults.standard.array(forKey: "SLLanguage") as? [String])?.first
    @State private var restart = false

    var body: some View {
        List {
            Section {
                ForEach(Self.choices, id: \.title) { choice in
                    Button {
                        apply(choice.code)
                    } label: {
                        HStack {
                            Text(choice.title).foregroundStyle(.primary)
                            Spacer()
                            if current == choice.code { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                    }
                }
            } footer: { InfoNote {
                Text("La langue change au prochain lancement de Sideload Local. Le journal (diagnostic) reste en français.")
            } }
        }
        .navigationTitle("Langue")
        .alert("Redémarrer Sideload Local ?", isPresented: $restart) {
            Button("Redémarrer") { exit(0) }
            Button("Plus tard", role: .cancel) {}
        } message: {
            Text("La nouvelle langue s'affiche quand l'app est rouverte.")
        }
    }

    private func apply(_ code: String?) {
        current = code
        if let code {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
            UserDefaults.standard.set([code], forKey: "SLLanguage")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            UserDefaults.standard.removeObject(forKey: "SLLanguage")
        }
        restart = true
    }
}


// MARK: - Ajouter depuis un lien : chargement puis aperçu

struct LinkFlowView: View {
    @EnvironmentObject private var model: AppModel
    let flow: LinkFlow

    var body: some View {
        VStack(spacing: 16) {
            switch flow {
            case .loading(let title):
                Spacer()
                Text(title).font(.headline)
                ProgressView(value: model.linkProgress)
                    .progressViewStyle(.linear)
                    .animation(.linear(duration: 0.1), value: model.linkProgress)
                Spacer()
                Button("Annuler", role: .cancel) { model.cancelLinkFlow() }
                    .buttonStyle(.bordered)
            case .app(let p):
                Group {
                    if let icon = p.icon { AppIconView(url: icon, size: 96) }
                    else { AsyncImage(url: p.remoteIcon) { $0.resizable() } placeholder: { Color(.secondarySystemFill) }
                            .frame(width: 96, height: 96).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
                }
                .padding(.top, 8)
                Text(p.name).font(.title2.bold()).multilineTextAlignment(.center)
                VStack(spacing: 4) {
                    if !p.version.isEmpty { Text("Version \(p.version)").foregroundStyle(.secondary) }
                    if !p.developer.isEmpty { Text("Développeur : \(p.developer)").foregroundStyle(.secondary) }
                    if !p.bundleID.isEmpty { Text(p.bundleID).font(.caption.monospaced()).foregroundStyle(.tertiary) }
                }
                Spacer()
                buttons(add: "Ajouter aux apps")
            case .source(let p):
                AsyncImage(url: p.icon) { $0.resizable() } placeholder: {
                    Image(systemName: "shippingbox.fill").resizable().scaledToFit().padding(20).foregroundStyle(Color.accentColor)
                }
                .frame(width: 96, height: 96).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.top, 8)
                Text(p.name).font(.title2.bold()).multilineTextAlignment(.center)
                VStack(spacing: 4) {
                    Text("Source · \(p.appCount) app(s)").foregroundStyle(.secondary)
                    if !p.developer.isEmpty { Text("Développeur : \(p.developer)").foregroundStyle(.secondary) }
                }
                Spacer()
                buttons(add: "Ajouter la source")
            }
        }
        .padding(24)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }

    private func buttons(add: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Button { model.cancelLinkFlow() } label: { Text("Annuler").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
            Button { model.confirmLinkFlow() } label: { Text(add).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.large)
    }
}


// MARK: - Connexion (Wi‑Fi requis pour LocalDevVPN)

/// État court : « Wi‑Fi » en vert, « Données mobiles » en orange.
struct ConnectionBadge: View {
    @ObservedObject private var network = NetworkMonitor.shared

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: network.wifi ? "wifi" : network.cellular ? "antenna.radiowaves.left.and.right" : "wifi.slash")
            Text(network.summary)
        }
        .foregroundStyle(network.wifi ? .green : .orange)
    }
}

/// Bannière en haut de l'onglet Apps quand l'iPhone n'est pas en Wi‑Fi.
struct WiFiBanner: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var network = NetworkMonitor.shared

    var body: some View {
        if !network.wifi {
            Section {
                NavigationLink { ConnectionView() } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(network.online ? "Données mobiles : Wi‑Fi requis" : "Hors ligne", systemImage: "wifi.exclamationmark")
                            .font(.subheadline.bold()).foregroundStyle(.orange)
                        Text(model.waitingForWiFi.isEmpty
                             ? String(localized: "Installer et re-signer attendent le Wi‑Fi. Signer en IPA, sources et mises à jour marchent.")
                             : String(localized: "\(model.waitingForWiFi.count) installation(s) en attente du Wi‑Fi."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// Réglages › État de la connexion : ce qui marche en 4G, ce qui attend le Wi‑Fi.
struct ConnectionView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var network = NetworkMonitor.shared

    var body: some View {
        List {
            Section {
                status("Wi‑Fi", network.wifi ? String(localized: "Connecté") : String(localized: "Non connecté"), ok: network.wifi)
                status("Données mobiles", network.cellular ? String(localized: "Disponibles") : String(localized: "Indisponibles"), ok: network.cellular)
                status("Internet", network.online ? String(localized: "Accessible") : String(localized: "Hors ligne"), ok: network.online)
                status("LocalDevVPN (iPhone)", network.wifi ? String(localized: "Utilisable") : String(localized: "Wi‑Fi requis"), ok: network.wifi)
            } header: {
                Text("État")
            } footer: { InfoNote {
                Text("LocalDevVPN ne marche qu'en Wi‑Fi (allumer le Wi‑Fi sans se connecter à un réseau ne suffit pas). Sans Wi‑Fi, tout ce qui parle à l'iPhone attend ; ce qui ne parle qu'à Internet marche aussi en données mobiles. Les installations en attente partent toutes seules dès que le Wi‑Fi revient, l'app ouverte.")
            } }

            Section("En données mobiles") {
                capability("Signer une app en IPA (Fichiers)", works: true)
                capability("Mises à jour des apps, sources, téléchargements", works: true)
                capability("Comptes Apple, certificats, identifiants d'app", works: true)
                capability("Installer ou re-signer une app", works: false)
                capability("Mettre à jour Sideload Local", works: false)
                capability("Détecter les apps de l'iPhone", works: false)
            }

            if !model.waitingForWiFi.isEmpty {
                Section("En attente du Wi‑Fi") {
                    ForEach(model.apps.filter { model.waitingForWiFi.contains($0.id) }) { app in
                        HStack(spacing: 12) {
                            AppIconView(url: app.iconURL, size: 32)
                            Text(app.name)
                            Spacer()
                            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                        }
                        .swipeActions { Button("Annuler", role: .destructive) { model.cancelWaiting(app) } }
                    }
                    if network.wifi {
                        Button("Installer maintenant") { Task { await model.processWiFiQueue(refresh: false) } }
                            .disabled(model.isBusy)
                    }
                }
            }

            Section {
                Button { NetworkMonitor.openWiFiSettings() } label: { Label("Ouvrir les réglages Wi‑Fi", systemImage: "wifi") }
                Button { NetworkMonitor.openAppSettings() } label: { Label("Autorisations de Sideload Local (réseau local)", systemImage: "lock.shield") }
                Button {
                    Task { await model.detectInstalledApps(manual: true) }
                } label: {
                    HStack {
                        Label("Tester la connexion à l'iPhone", systemImage: "iphone.radiowaves.left.and.right")
                        Spacer()
                        if model.detectingApps { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(model.isBusy)
                if !model.deviceSummary.isEmpty {
                    Text(model.deviceSummary).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Réglages de connexion")
            }
        }
        .navigationTitle("Connexion")
    }

    /// Une ligne normale : titre à gauche, icône et état à droite.
    private func status(_ title: LocalizedStringKey, _ value: String, ok: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                Text(value)
            }
            .foregroundStyle(ok ? .green : .orange)
        }
    }

    private func capability(_ title: LocalizedStringKey, works: Bool) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: works ? "checkmark.circle.fill" : "wifi.exclamationmark").foregroundStyle(works ? .green : .orange)
        }
    }
}

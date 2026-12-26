import SwiftUI

/// « Restaurer » : remettre une ancienne version d'une app de l'App Store.
struct RestoreView: View {
    @ObservedObject private var restore = RestoreModel.shared
    @State private var query = ""
    @State private var genre = StoreGenre.all

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Nom de l'app, ou lien App Store", text: $query)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit(search)
                        .onChange(of: query) { _, text in if text.isEmpty { restore.clearSearch() } }
                    if restore.searching {
                        ProgressView()
                    } else if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).accessibilityLabel("Effacer")
                    }
                }
            }
            RestoreErrorRow(text: restore.error)
            if !restore.results.isEmpty {
                Section("Résultats") { ForEach(restore.results) { app in link(app) } }
            } else {
                catalog
            }
            if let account = restore.account {
                Section {
                    LabeledContent("Compte", value: AppModel.censor(account))
                    Button("Se déconnecter", role: .destructive) { Task { await restore.signOut() } }
                        .disabled(restore.downloading != nil)
                }
            }
        }
        .navigationTitle("Restaurer")
        .navigationBarTitleDisplayMode(.inline)
        .task { await restore.check() }
        .task(id: genre) { await restore.loadChart(genre) }
        .refreshable {
            let genre = genre
            await uninterrupted { await restore.loadChart(genre, force: true) }
        }
    }

    @ViewBuilder private var catalog: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { ForEach(StoreGenre.allCases) { chip($0) } }.padding(.horizontal, 16)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        Section {
            if let apps = restore.charts[genre] {
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in link(app, rank: index + 1) }
            } else if let problem = restore.chartProblem {
                RestoreErrorRow(text: problem)
                Button("Réessayer") { Task { await restore.loadChart(genre) } }
            } else {
                HStack(spacing: 10) { ProgressView(); Text("Chargement…").foregroundStyle(.secondary) }
            }
        } header: { Text("Les plus populaires : \(RestoreModel.countryName)") } footer: {
            Text("Classement d'Apple dans le pays où tu es. Pour restaurer une app, il faut l'avoir déjà téléchargée avec ton compte ; une app gratuite peut être ajoutée au moment de choisir la version.")
        }
    }

    private func chip(_ item: StoreGenre) -> some View {
        let selected = item == genre
        return Button { genre = item } label: {
            Label(item.title, systemImage: item.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color(.systemBackground) : Color.primary)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(selected ? Color.primary : Color(.secondarySystemGroupedBackground), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func link(_ app: RestoreApp, rank: Int? = nil) -> some View {
        NavigationLink(value: StoreRoute.restoreApp(app)) { RestoreAppRow(app: app, rank: rank) }
    }

    private func search() {
        let text = query
        Task { await restore.search(text) }
    }
}

extension StoreGenre {
    var title: LocalizedStringKey {
        switch self {
        case .all: return "Toutes"
        case .social: return "Réseaux sociaux"
        case .entertainment: return "Divertissement"
        case .games: return "Jeux"
        case .photo: return "Photo et vidéo"
        case .music: return "Musique"
        case .shopping: return "Shopping"
        case .travel: return "Voyages"
        case .food: return "Cuisine et boissons"
        case .sports: return "Sports"
        case .health: return "Forme et santé"
        case .productivity: return "Productivité"
        case .utilities: return "Utilitaires"
        case .finance: return "Finance"
        case .education: return "Éducation"
        case .news: return "Actualités"
        case .lifestyle: return "Style de vie"
        case .navigation: return "Navigation"
        case .weather: return "Météo"
        case .books: return "Livres"
        case .magazines: return "Magazines et journaux"
        case .business: return "Entreprise"
        case .design: return "Graphisme et design"
        case .reference: return "Référence"
        case .medical: return "Médecine"
        case .developer: return "Développement"
        }
    }
}

private struct RestoreErrorRow: View {
    let text: String?

    var body: some View {
        if let text { Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
    }
}

private struct RestoreAppRow: View {
    let app: RestoreApp
    var rank: Int?

    var body: some View {
        HStack(spacing: 12) {
            if let rank { Text("\(rank)").font(.subheadline.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary).frame(minWidth: 24) }
            RemoteIcon(url: app.icon, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline).lineLimit(1)
                Text(app.developer).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

private struct RestoreProgressRow: View {
    let progress: RestoreProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(progress.label).font(.subheadline)
            if let fraction = progress.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
        }
        .padding(.vertical, 4)
    }
}

/// Connexion à l'App Store, déjà remplie avec le compte Apple de Solo s'il y en a un.
private struct RestoreSignIn: View {
    @ObservedObject private var restore = RestoreModel.shared
    @State private var email = Credentials.email ?? ""
    @State private var password = Credentials.email.flatMap { Credentials.password(for: $0) } ?? ""
    @State private var code = ""

    var body: some View {
        Section {
            TextField("Identifiant Apple (e-mail)", text: $email)
                .textContentType(.username).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Mot de passe", text: $password).textContentType(.password)
            if restore.needsCode { TextField("Code à 6 chiffres", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode) }
            RestoreErrorRow(text: restore.error)
            if let progress = restore.progress {
                RestoreProgressRow(progress: progress)
            } else {
                Button("Se connecter") { Task { await restore.signIn(email: email, password: password, code: code); code = "" } }
                    .disabled(email.isEmpty || password.isEmpty || restore.signingIn || (restore.needsCode && code.isEmpty))
            }
        } header: { Text("Compte de l'App Store") } footer: {
            Text("Utilise le compte avec lequel tu as téléchargé l'app. La première connexion télécharge environ 240 Mo chez Apple. Le mot de passe est gardé chiffré sur cet iPhone et envoyé uniquement à Apple.")
        }
    }
}

/// Les versions d'une app, de la plus récente à la plus ancienne.
struct RestoreAppView: View {
    let app: RestoreApp
    @ObservedObject private var restore = RestoreModel.shared
    @State private var chosen: RestoreVersion?

    var body: some View {
        List {
            Section { RestoreAppRow(app: app) }
            if !restore.checked {
                HStack(spacing: 10) { ProgressView(); Text("Préparation…").foregroundStyle(.secondary) }
            } else if restore.account == nil {
                RestoreSignIn()
            } else {
                content
            }
        }
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        // Dès la connexion au compte, la liste des versions se charge.
        .task(id: restore.account) {
            await restore.check()
            if restore.account != nil { await restore.open(app) }
        }
        .alert("Installer la version \(chosen?.name ?? "") ?", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }), presenting: chosen) { version in
            Button("Installer") { Task { await restore.install(version, of: app) } }
            Button("Annuler", role: .cancel) {}
        } message: { _ in
            Text("Avant : retire l'app actuelle de l'iPhone. « Décharger l'app » (Réglages › Général › Stockage) garde ses données, mais sans garantie.\n\nAprès : coupe Réglages › App Store › Mises à jour des apps, sinon iOS remettra la dernière version.")
        }
    }

    @ViewBuilder private var content: some View {
        if restore.downloading != nil {
            Section {
                if let progress = restore.progress { RestoreProgressRow(progress: progress) }
                Button("Annuler", role: .cancel) { restore.cancel() }
            }
        }
        RestoreErrorRow(text: restore.error)
        if restore.canGetFree {
            Button("Ajouter cette app gratuite à mon compte") { Task { await restore.open(app, getFree: true) } }
        }
        if restore.loadingVersions {
            HStack(spacing: 10) { ProgressView(); Text("Recherche des versions…").foregroundStyle(.secondary) }
        } else if !restore.versions.isEmpty {
            Section("Versions") {
                ForEach(restore.versions) { version in
                    Button { chosen = version } label: {
                        HStack {
                            Text(version.name ?? String(localized: "Version \(version.id)")).foregroundStyle(version.name == nil ? Color.secondary : Color.primary)
                            Spacer()
                            if let date = version.date { Text(date.formatted(date: .abbreviated, time: .omitted)).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(restore.downloading != nil)
                    .onAppear { restore.appeared(version) }
                }
            }
        }
    }
}

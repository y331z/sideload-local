import SwiftUI

/// « Restaurer » : remettre une ancienne version d'une app de l'App Store.
struct RestoreView: View {
    @ObservedObject private var restore = RestoreModel.shared
    @State private var query = ""

    var body: some View {
        List {
            if !restore.checked {
                HStack(spacing: 10) { ProgressView(); Text("Préparation…").foregroundStyle(.secondary) }
            } else if let account = restore.account {
                Section {
                    HStack(spacing: 10) {
                        TextField("Nom de l'app, ou lien App Store", text: $query)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit(search)
                        if restore.searching { ProgressView() }
                        else { Button(action: search) { Image(systemName: "magnifyingglass") }.accessibilityLabel("Rechercher").disabled(query.isEmpty) }
                    }
                } footer: { Text("Choisis une app que tu as déjà téléchargée avec ce compte Apple.") }
                RestoreErrorRow(text: restore.error)
                if !restore.results.isEmpty {
                    Section {
                        ForEach(restore.results) { app in
                            NavigationLink(value: StoreRoute.restoreApp(app)) { RestoreAppRow(app: app) }
                        }
                    }
                }
                Section {
                    LabeledContent("Compte", value: AppModel.censor(account))
                    Button("Se déconnecter", role: .destructive) { Task { await restore.signOut() } }
                        .disabled(restore.downloading != nil)
                }
            } else {
                RestoreSignIn()
            }
        }
        .navigationTitle("Restaurer")
        .navigationBarTitleDisplayMode(.inline)
        .task { await restore.check() }
    }

    private func search() {
        let text = query
        Task { await restore.search(text) }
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

    var body: some View {
        HStack(spacing: 12) {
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
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await restore.open(app) }
        .alert("Installer la version \(chosen?.name ?? "") ?", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }), presenting: chosen) { version in
            Button("Installer") { Task { await restore.install(version, of: app) } }
            Button("Annuler", role: .cancel) {}
        } message: { _ in
            Text("Avant : retire l'app actuelle de l'iPhone. « Décharger l'app » (Réglages › Général › Stockage) garde ses données, mais sans garantie.\n\nAprès : coupe Réglages › App Store › Mises à jour des apps, sinon iOS remettra la dernière version.")
        }
    }
}

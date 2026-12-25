import SwiftUI

/// « Pour commencer » : seulement les étapes utiles, cochées au fur et à mesure.
struct SetupView: View {
    private enum Way: String { case account, certificate }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("setupWay") private var saved = ""
    @State private var addingCertificate = false
    @State private var importingPairing = false

    private var way: Way {
        Way(rawValue: saved) ?? (model.defaultCertificate == nil ? .account : .certificate)
    }

    var body: some View {
        Form {
            Section {
                Picker("Signer avec", selection: Binding(get: { way }, set: { saved = $0.rawValue })) {
                    Text("Compte Apple").tag(Way.account)
                    Text("Certificat").tag(Way.certificate)
                }
                .pickerStyle(.segmented)
            } footer: {
                switch way {
                case .account: Text("Gratuit. 3 apps au maximum, à re-signer tous les 7 jours. Passe par un VPN local.")
                case .certificate: Text("Pour un compte développeur payant ou un certificat d'entreprise. S'installe sans VPN, même en données mobiles.")
                }
            }
            switch way {
            case .account: accountSteps
            case .certificate: certificateStep
            }
            if isDone {
                Section {
                    Label("Tout est prêt.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button("Ajouter une app") {
                        model.tab = 3
                        SoloModel.shared.open(.home)
                        dismiss()
                    }
                } footer: {
                    Text("Choisis une app dans le Store, ou ajoute un fichier .ipa ou un lien avec +.")
                }
            }
        }
        .navigationTitle("Pour commencer")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $addingCertificate, onDismiss: useImported) { ImportCertificateView() }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
            if case let .success(url) = result { model.importPairing(url) }
        }
    }

    /// Le certificat qu'on vient d'importer ici sert tout de suite.
    private func useImported() {
        if model.defaultCertificate == nil, let cert = model.importedCertificates.last { model.defaultSigner = cert.id.uuidString }
    }

    private var isDone: Bool {
        switch way {
        case .account: return model.appleID != nil && model.hasPairing
        case .certificate: return model.defaultCertificate != nil
        }
    }

    /// Profil Clash Mi du projet StikDebug : renvoie 10.7.0.1 vers l'iPhone lui-même.
    private static let profileURL = "https://raw.githubusercontent.com/StikDebug/StikDebug/main/loopback.yaml"

    @ViewBuilder private var accountSteps: some View {
        if model.appleID == nil {
            LoginForm()
        } else {
            Section("1. Compte Apple") { done("Compte enregistré") }
        }
        Section {
            if model.hasPairing {
                done("Solo est relié à cet iPhone")
                if OnDevicePairing.isSupported {
                    NavigationLink("Relier de nouveau") { OnDevicePairingView(name: "Solo", replacing: true) { try model.savePairing($0) } }
                }
            } else {
                if OnDevicePairing.isSupported {
                    NavigationLink("Relier maintenant") {
                        OnDevicePairingView(name: "Solo", replacing: false) { try model.savePairing($0) }
                    }
                }
                Button("Importer GPSLocal-iPhone.plist") { importingPairing = true }
            }
        } header: { Text("2. Relier cet iPhone") } footer: {
            if !model.hasPairing {
                Text("Sert aussi au GPS. Avec iOS 27 ou plus, tout se fait sur l'iPhone. Sinon, crée le fichier une fois avec gpslocal-pair sur un Mac ou un PC.")
            }
        }
        Section {
            Link(destination: URL(string: "https://apps.apple.com/app/id6744321968")!) {
                Label("Clash Mi sur l'App Store", systemImage: "arrow.up.forward.app")
            }
            Button { copyText(Self.profileURL) } label: { Label("Copier l'adresse du profil", systemImage: "doc.on.doc") }
        } header: { Text("3. VPN") } footer: {
            Text("Dans Clash Mi, ajoute un profil avec l'adresse copiée, puis allume le VPN avant d'installer une app. Si tu as déjà LocalDevVPN, il marche aussi, en Wi‑Fi.")
        }
    }

    private var certificateStep: some View {
        Section {
            if let cert = model.defaultCertificate {
                CertificateDetails(cert: cert, isDefault: true)
            } else if let cert = model.importedCertificates.first {
                Button("Signer avec « \(cert.title) »") { model.defaultSigner = cert.id.uuidString }
            }
            Button("Importer un certificat…") { addingCertificate = true }
        } header: { Text("Certificat") } footer: {
            Text("Il faut le fichier .p12, son mot de passe et le profil .mobileprovision.")
        }
    }

    private func done(_ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
    }
}

/// L'autre façon d'installer cette app : sans VPN, ou avec le VPN.
struct OtherMethodButton: View {
    @EnvironmentObject private var model: AppModel
    let app: SideloadedApp

    var body: some View {
        let cert = model.certificate(for: app)
        let direct = model.usesDirect(cert)
        if !model.isSelf(app) {
            Button { Task { await model.install(app, direct: !direct) } } label: {
                if direct {
                    Label("Installer avec le VPN", systemImage: "network.badge.shield.half.filled")
                } else if cert == nil {
                    Label("Essayer sans VPN", systemImage: "bolt.horizontal")
                } else {
                    Label("Installer sans VPN", systemImage: "bolt.horizontal")
                }
            }
        }
    }
}

/// Mises à jour › Autres versions : installer une version précise de Solo.
struct SoloVersionsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [AppUpdate] = []
    @State private var error: String?
    @State private var chosen: AppUpdate?

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Button("Réessayer") { Task { await load() } }
            } else if versions.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            }
            ForEach(versions) { version in
                HStack {
                    Text(verbatim: "Solo \(version.version)")
                    Spacer()
                    if version.version == AppModel.currentVersion {
                        Text("Installée").foregroundStyle(.secondary)
                    } else {
                        Button("Installer") { chosen = version }.buttonStyle(.bordered).disabled(model.isBusy)
                    }
                }
            }
        }
        .navigationTitle("Autres versions")
        .task { await load() }
        .confirmationDialog("Installer Solo \(chosen?.version ?? "") ?", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
                            titleVisibility: .visible, presenting: chosen) { version in
            Button("Télécharger") {
                Task { await model.downloadUpdate(version) }
                dismiss()
            }
        } message: { _ in
            Text("Elle remplace la version actuelle. Tes apps et tes réglages sont gardés, mais une version plus ancienne n'a pas les dernières fonctions.")
        }
    }

    private func load() async {
        do {
            versions = try await model.soloVersions()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

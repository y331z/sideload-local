import SwiftUI
import PhotosUI

/// Lire un code (appareil photo ou photo) et créer un QR code. Rien n'est gardé.
struct CodesView: View {
    private enum Mode: Hashable { case read, create }
    @State private var mode = Mode.read

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .read: ReadCodeView()
                case .create: CreateCodeView()
                }
            }
            .navigationTitle("Codes QR")
            .navigationBarTitleDisplayMode(.inline)
            .homeButton()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Codes QR", selection: $mode) {
                        Text("Lire").tag(Mode.read)
                        Text("Créer").tag(Mode.create)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
            }
        }
    }
}

private struct ReadCodeView: View {
    @State private var raw: String?
    @State private var photo: PhotosPickerItem?
    @State private var nothing = false

    var body: some View {
        VStack(spacing: 0) {
            ScannerView { show($0) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            VStack(alignment: .leading, spacing: 14) {
                if let raw { CodeResult(raw: raw) } else {
                    Text("Vise un QR code ou un code-barres.").foregroundStyle(.secondary)
                }
                PhotosPicker(selection: $photo, matching: .images) { Label("Lire depuis une photo", systemImage: "photo") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(Color(.systemBackground))
        }
        .task(id: photo) {
            guard let photo else { return }
            let data = try? await photo.loadTransferable(type: Data.self)
            if let data, let text = await QRCode.read(data) { show(text) } else { nothing = true }
            self.photo = nil
        }
        .alert("Aucun code dans cette photo", isPresented: $nothing) { Button("OK", role: .cancel) {} }
    }

    private func show(_ text: String) {
        Haptics.success()
        withAnimation(.snappy) { raw = text }
    }
}

/// Contenu lu, avec les actions qui vont avec.
private struct CodeResult: View {
    let raw: String
    @Environment(\.openURL) private var openURL
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch QRPayload(raw) {
            case .link(let url):
                // L'adresse du site d'abord : c'est elle qui dit où l'on va.
                Text(url.host ?? "").font(.headline)
                Text(raw).font(.footnote).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                HStack(spacing: 20) {
                    Button { openURL(url) } label: { Label("Ouvrir", systemImage: "safari") }.buttonStyle(.borderedProminent)
                    CopyButton(text: raw)
                }
            case .wifi(let network):
                Label(network.name, systemImage: "wifi").font(.headline)
                if network.password.isEmpty {
                    Text("Réseau sans mot de passe").foregroundStyle(.secondary)
                } else {
                    Text(network.password).font(.body.monospaced()).textSelection(.enabled)
                    CopyButton(text: network.password, secret: true)
                }
            case .otp(let link):
                Label("Compte à code temporaire", systemImage: "key.fill").font(.headline)
                Button { add(link) } label: { Label("Ajouter aux codes 2FA", systemImage: "plus") }.buttonStyle(.borderedProminent)
            case .text(let text):
                Text(text).lineLimit(8).textSelection(.enabled)
                CopyButton(text: text)
            }
        }
        .alert("Codes 2FA", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func add(_ link: String) {
        do {
            try OTPStore.shared.add(OTPAccount(link: link))
            SoloModel.shared.open(.tool(.authenticator))
        } catch { message = OTPStore.explain(error) }
    }
}

private struct CreateCodeView: View {
    private enum Kind: Hashable { case text, wifi }
    @State private var kind = Kind.text
    @State private var text = ""
    @State private var network = WiFiNetwork(name: "", password: "")

    private var payload: String { kind == .text ? text : network.name.isEmpty ? "" : network.payload }

    var body: some View {
        Form {
            Section {
                Picker("Contenu", selection: $kind) {
                    Text("Texte ou lien").tag(Kind.text)
                    Text("Wi‑Fi").tag(Kind.wifi)
                }
                if kind == .text {
                    TextField("Texte ou lien", text: $text, axis: .vertical).lineLimit(1...6)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } else {
                    TextField("Nom du réseau", text: $network.name).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Mot de passe", text: $network.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("Réseau masqué", isOn: $network.hidden)
                }
            } footer: {
                if kind == .wifi { Text("Un ami vise ce code avec l'appareil photo de son téléphone pour rejoindre ton Wi‑Fi.") }
            }
            if !payload.isEmpty {
                Section {
                    if let image = QRCode.image(payload) {
                        Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                            .frame(maxWidth: 260).frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .accessibilityLabel("QR code")
                        ShareLink(item: Image(uiImage: image), preview: SharePreview("QR code", image: Image(uiImage: image))) {
                            Label("Partager", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Text("Ce texte est trop long pour un QR code.").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

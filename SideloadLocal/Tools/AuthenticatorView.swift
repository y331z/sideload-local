import SwiftUI
import Security
import LocalAuthentication
import PhotosUI

/// Comptes à code temporaire, gardés dans le trousseau de cet iPhone uniquement.
@MainActor
final class OTPStore: ObservableObject {
    static let shared = OTPStore()

    @Published private(set) var accounts: [OTPAccount] = []
    /// Le trousseau n'a pas pu être lu : on n'écrit rien par-dessus.
    @Published private(set) var unreadable = false

    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "local.solo.otp", kSecAttrAccount as String: "accounts"]

    struct SaveError: LocalizedError {
        var errorDescription: String? { String(localized: "Le trousseau de l'iPhone a refusé l'enregistrement.") }
    }

    private init() { load() }

    func load() {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(Self.query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { unreadable = false; return }
        guard status == errSecSuccess, let data = result as? Data, let list = try? JSONDecoder().decode([OTPAccount].self, from: data) else {
            unreadable = true
            return
        }
        accounts = list
        unreadable = false
    }

    func add(_ account: OTPAccount) throws {
        // Le même QR code lu deux fois ne fait pas deux comptes.
        guard !accounts.contains(where: { $0.secret == account.secret && $0.name == account.name && $0.issuer == account.issuer }) else { return }
        try save(accounts + [account])
    }

    func rename(_ account: OTPAccount, issuer: String, name: String) throws {
        try save(accounts.map { item in
            guard item.id == account.id else { return item }
            var new = item
            new.issuer = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
            new.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return new
        })
    }

    func remove(_ account: OTPAccount) throws { try save(accounts.filter { $0.id != account.id }) }

    func move(from source: IndexSet, to destination: Int) {
        var list = accounts
        list.move(fromOffsets: source, toOffset: destination)
        try? save(list)
    }

    private func save(_ list: [OTPAccount]) throws {
        guard !unreadable else { throw SaveError() }
        let data = try JSONEncoder().encode(list)
        var status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging([kSecValueData as String: data,
                                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SaveError() }
        accounts = list
    }

    static func explain(_ error: Error) -> String {
        switch error as? OTPAccount.Problem {
        case .notOTP?: return String(localized: "Ce QR code n'est pas celui d'un code temporaire.")
        case .counterBased?: return String(localized: "Ce compte utilise des codes à compteur (HOTP), que Solo ne gère pas.")
        case .badSecret?: return String(localized: "La clé secrète est incorrecte : vérifie-la, elle ne contient que des lettres et les chiffres de 2 à 7.")
        case .unsupported?: return String(localized: "Ce compte utilise un format de code que Solo ne gère pas.")
        case nil: return error.localizedDescription
        }
    }
}

struct AuthenticatorView: View {
    @StateObject private var store = OTPStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("otpLock") private var lock = true
    @State private var unlocked = false
    @State private var asking = false
    @State private var left = false
    @State private var adding = false
    @State private var shown: OTPAccount?
    @State private var removing: OTPAccount?
    @State private var error: String?

    /// Sans code sur l'iPhone, iOS ne peut rien vérifier : pas de verrou.
    private var canLock: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    private var hidden: Bool { lock && canLock && !unlocked }

    var body: some View {
        NavigationStack {
            Group {
                if hidden {
                    ContentUnavailableView {
                        Label("Codes verrouillés", systemImage: "lock.fill")
                    } actions: {
                        Button("Déverrouiller") { Task { await unlock() } }.buttonStyle(.borderedProminent)
                    }
                } else if store.unreadable {
                    ContentUnavailableView {
                        Label("Codes illisibles", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Le trousseau de l'iPhone ne répond pas. Tes comptes ne sont pas effacés.")
                    } actions: {
                        Button("Réessayer") { store.load() }
                    }
                } else if store.accounts.isEmpty {
                    ContentUnavailableView {
                        Label("Aucun compte", systemImage: "key.fill")
                    } description: {
                        Text("Dans la sécurité d'un site, active la validation en deux étapes, puis lis le QR code affiché.")
                    } actions: {
                        Button("Ajouter un compte") { adding = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    list
                }
            }
            .navigationTitle("Codes 2FA")
            .homeButton()
            .toolbar {
                if !hidden {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Toggle("Verrouiller avec Face ID ou le code", isOn: $lock)
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Options")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { adding = true } label: { Image(systemName: "plus") }.accessibilityLabel("Ajouter un compte")
                    }
                }
            }
        }
        // Rien de lisible dans le sélecteur d'apps, et nouveau déverrouillage au retour.
        .overlay { if lock, canLock, scenePhase != .active, !asking { Rectangle().fill(.regularMaterial).ignoresSafeArea() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { unlocked = false; adding = false; shown = nil; left = true }
            // Seulement au retour dans l'app : la fenêtre de Face ID change aussi la phase, et
            // l'annuler relancerait la demande sans fin.
            if phase == .active, left { left = false; Task { await enter() } }
        }
        .onChange(of: lock) { unlocked = true }
        .task { await enter() }
        .sheet(isPresented: $adding) { AddOTPView() }
        .sheet(item: $shown) { OTPDetailView(account: $0) }
        .confirmationDialog("Supprimer ce compte ?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { account in
            Button("Supprimer", role: .destructive) {
                do { try store.remove(account) } catch { self.error = error.localizedDescription }
            }
        } message: { _ in
            Text("Sans ce code, tu risques de ne plus pouvoir te connecter au site. Désactive d'abord la validation en deux étapes sur le site.")
        }
        .alert("Codes 2FA", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private var list: some View {
        List {
            Section {
                ForEach(store.accounts) { account in
                    OTPRow(account: account)
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Supprimer") { removing = account }.tint(.red)
                            Button("Détails") { shown = account }
                        }
                        .contextMenu {
                            Button { shown = account } label: { Label("Détails", systemImage: "info.circle") }
                            Button(role: .destructive) { removing = account } label: { Label("Supprimer", systemImage: "trash") }
                        }
                }
                .onMove { store.move(from: $0, to: $1) }
            } footer: {
                Text("Touche un code pour le copier. Les comptes restent sur cet iPhone : ils ne sont ni dans iCloud, ni dans la sauvegarde de Solo. Garde aussi les codes de secours de chaque site.")
            }
        }
    }

    private func enter() async {
        if hidden { await unlock() } else { unlocked = true }
    }

    private func unlock() async {
        guard !asking else { return }
        asking = true
        defer { asking = false }
        let ok = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Afficher tes codes 2FA"))
        if ok == true { unlocked = true }
    }
}

private struct OTPRow: View {
    let account: OTPAccount
    @State private var copied = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let code = account.code(at: context.date), left = account.remaining(at: context.date)
            Button {
                copyText(code, secret: true)
                copied = true
            } label: {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.issuer.isEmpty ? account.name : account.issuer).font(.headline).foregroundStyle(.primary)
                        if !account.issuer.isEmpty, !account.name.isEmpty { Text(account.name).font(.footnote).foregroundStyle(.secondary) }
                        Text(copied ? String(localized: "Copié") : grouped(code))
                            .font(.title.monospacedDigit().weight(.medium))
                            .foregroundStyle(left <= 5 ? Color.red : Color.accentColor)
                            .contentTransition(.numericText())
                    }
                    Spacer(minLength: 0)
                    Gauge(value: left, in: 0...Double(account.period)) {} currentValueLabel: { Text("\(Int(left.rounded(.up)))").monospacedDigit() }
                        .gaugeStyle(.accessoryCircularCapacity)
                        .tint(left <= 5 ? .red : .accentColor)
                        .scaleEffect(0.75)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(account.issuer) \(account.name), code \(code.map { String($0) }.joined(separator: " "))")
            .accessibilityHint("Copie le code")
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }

    private func grouped(_ code: String) -> String {
        let half = code.count / 2
        return "\(code.prefix(half)) \(code.dropFirst(half))"
    }
}

private struct AddOTPView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var issuer = ""
    @State private var name = ""
    @State private var key = ""
    @State private var photo: PhotosPickerItem?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScannerView { read($0) }
                        .frame(height: 280)
                        .listRowInsets(EdgeInsets())
                    PhotosPicker(selection: $photo, matching: .images) { Label("Lire depuis une photo", systemImage: "photo") }
                } header: { Text("QR code du site") }
                Section {
                    TextField("Site", text: $issuer).autocorrectionDisabled()
                    TextField("Identifiant", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Clé secrète", text: $key).textInputAutocapitalization(.characters).autocorrectionDisabled().font(.body.monospaced())
                    Button("Ajouter") { save { try OTPAccount(issuer: issuer, name: name, key: key) } }
                        .disabled(key.isEmpty || (issuer.isEmpty && name.isEmpty))
                } header: { Text("Ou à la main") }
            }
            .navigationTitle("Ajouter un compte")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } } }
            .task(id: photo) {
                guard let photo else { return }
                let data = try? await photo.loadTransferable(type: Data.self)
                if let data, let text = await QRCode.read(data) { read(text) } else { error = String(localized: "Aucun code dans cette photo") }
                self.photo = nil
            }
            .alert("Codes 2FA", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func read(_ text: String) { save { try OTPAccount(link: text) } }

    private func save(_ make: () throws -> OTPAccount) {
        do {
            try OTPStore.shared.add(make())
            Haptics.success()
            dismiss()
        } catch {
            Haptics.error()
            self.error = OTPStore.explain(error)
        }
    }
}

private struct OTPDetailView: View {
    let account: OTPAccount
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var issuer: String
    @State private var name: String
    @State private var showQR = false
    @State private var error: String?

    init(account: OTPAccount) {
        self.account = account
        _issuer = State(initialValue: account.issuer)
        _name = State(initialValue: account.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Site", text: $issuer)
                    TextField("Identifiant", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section {
                    if showQR, scenePhase == .active, let image = QRCode.image(account.link) {
                        Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                            .frame(maxWidth: 240).frame(maxWidth: .infinity).padding(.vertical, 8)
                            .accessibilityLabel("QR code")
                    } else {
                        Button("Afficher le QR code") { showQR = true }
                    }
                } header: { Text("Copier sur un autre appareil") } footer: {
                    Text("Lis ce code avec l'app de codes de l'autre appareil. Ne le montre à personne : il donne accès à tes codes.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Détails")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") {
                        do { try OTPStore.shared.rename(account, issuer: issuer, name: name); dismiss() } catch { self.error = error.localizedDescription }
                    }
                }
            }
        }
    }
}

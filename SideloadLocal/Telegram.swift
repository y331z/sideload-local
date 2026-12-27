import SwiftUI
import Security

// MARK: - Connexion (facultative)

/// Compte Telegram de l'utilisateur. La session reste dans le trousseau de l'iPhone.
@MainActor
final class TelegramModel: ObservableObject {
    static let shared = TelegramModel()

    enum Step: Equatable { case out, code, password(hint: String), connected(name: String) }

    struct Channel: Codable, Identifiable, Hashable {
        let key: String
        let title: String
        let broadcast: Bool
        var id: String { key }
    }

    /// Gardé dans le trousseau.
    private struct Saved: Codable {
        var apiID = 0
        var apiHash = ""
        var session = ""
        var name = ""
    }

    private struct Reply: Decodable {
        var state: String?
        var hint: String?
        var name: String?
        var session: String?
        var channels: [Channel]?
        var posts: [TelegramPost]?
        var size: Int64?
    }

    @Published private(set) var step = Step.out
    @Published private(set) var working = false
    @Published private(set) var channels: [Channel] = []
    @Published var problem: String?
    private var saved = Saved()

    private init() {
        if let data = SecretBox.read("telegram"), let old = try? JSONDecoder().decode(Saved.self, from: data) { saved = old }
        if !saved.name.isEmpty { step = .connected(name: saved.name) }
    }

    var connected: Bool { if case .connected = step { return true } else { return false } }
    /// Vrai s'il faut d'abord donner l'api_id et l'api_hash.
    var needsKeys: Bool { !sl_telegram_ready() && (saved.apiID == 0 || saved.apiHash.isEmpty) }

    func setKeys(id: Int, hash: String) {
        saved = Saved(apiID: id, apiHash: hash)
        keep()
        objectWillChange.send()
    }

    /// Efface les identifiants d'application (mal recopiés).
    func forgetKeys() async {
        _ = try? await ask(["do": "forget"])
        saved = Saved()
        SecretBox.delete("telegram")
        step = .out
        problem = nil
    }

    func requestCode(_ phone: String) async { await perform { try await self.ask(["do": "code", "phone": phone]) } }
    func signIn(_ code: String) async { await perform { try await self.ask(["do": "sign_in", "code": code]) } }
    func enter(_ password: String) async { await perform { try await self.ask(["do": "password", "password": password]) } }
    func restart() { step = .out; problem = nil }

    func signOut() async {
        working = true
        defer { working = false }
        do { _ = try await ask(["do": "sign_out"]) } catch {
            // Sans réseau, la session reste ouverte chez Telegram : il faut le dire.
            problem = String(localized: "Solo a oublié ton compte, mais Telegram n'a pas répondu : ferme aussi la session dans Telegram › Réglages › Appareils.")
            _ = try? await ask(["do": "forget"])
        }
        saved.session = ""
        saved.name = ""
        keep()
        channels = []
        step = .out
        AppModel.shared.append("Telegram : déconnecté.")
    }

    func loadChannels() async {
        guard connected, !working else { return }
        await perform { try await self.ask(["do": "channels"]) }
    }

    func posts(_ channel: String) async throws -> [TelegramPost] { try await ask(["do": "posts", "channel": channel]).posts ?? [] }

    /// Télécharge le fichier d'un message ; reprend ce qui est déjà dans `file`. S'arrête si la tâche est annulée.
    func download(_ url: URL, to file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        guard let link = TelegramLink(url), let message = link.message else { throw EngineError(message: String(localized: "Lien non reconnu.")) }
        guard connected else { throw EngineError(message: String(localized: "Connecte-toi avec Telegram pour télécharger ce fichier.")) }
        _ = try await ask(["do": "download", "channel": link.channel, "message": message, "path": file.path], progress: progress)
    }

    /// Un morceau du fichier d'un message, et sa taille totale.
    func read(_ url: URL, _ range: Range<Int>) async throws -> (Data, Int) {
        guard connected, let link = TelegramLink(url), let message = link.message else { throw EngineError(message: "Telegram") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("morceau-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let reply = try await ask(["do": "read", "channel": link.channel, "message": message, "offset": range.lowerBound, "length": range.count, "path": file.path])
        return (try Data(contentsOf: file), Int(reply.size ?? 0))
    }

    private func perform(_ work: @escaping () async throws -> Reply) async {
        guard !working else { return }
        working = true
        problem = nil
        // Sa propre tâche : SwiftUI annule celle d'un écran qui se redessine.
        let task = Task {
            do {
                let reply = try await work()
                if let list = reply.channels { channels = list }
                switch reply.state {
                case "code": step = .code
                case "password": step = .password(hint: reply.hint ?? "")
                case "connected":
                    let name = reply.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Telegram"
                    saved.name = name
                    keep()
                    step = .connected(name: name)
                    AppModel.shared.append("Telegram : connecté.")
                default: break
                }
            } catch { problem = error.localizedDescription }
            working = false
        }
        await task.value
    }

    private func ask(_ request: [String: Any], progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> Reply {
        var request = request
        request["api_id"] = saved.apiID
        request["api_hash"] = saved.apiHash
        request["session"] = saved.session
        let text = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        do {
            let reply = try JSONDecoder().decode(Reply.self, from: try await TelegramCall.run(text, progress: progress))
            if let session = reply.session, session != saved.session {
                saved.session = session
                keep()
            }
            return reply
        } catch let error as EngineError where error.message.hasPrefix("SESSION") {
            // Fermée depuis Telegram › Appareils : il faut se reconnecter.
            _ = try? await TelegramCall.run(#"{"do":"forget","api_id":1,"api_hash":"-"}"#, progress: nil)
            saved.session = ""
            saved.name = ""
            keep()
            step = .out
            throw EngineError(message: String(localized: "Telegram a fermé cette session. Reconnecte-toi."))
        }
    }

    private func keep() {
        if let data = try? JSONEncoder().encode(saved) { SecretBox.write(data, "telegram") }
    }

    #if targetEnvironment(simulator)
    /// Essai automatique : de faux identifiants doivent être refusés par Telegram lui-même.
    func probe() async {
        do {
            _ = try await TelegramCall.run(#"{"do":"code","phone":"+33600000000","api_id":1,"api_hash":"00000000000000000000000000000000"}"#, progress: nil)
            AppModel.shared.append("Essai Telegram : réponse inattendue")
        } catch { AppModel.shared.append("Essai Telegram : \(error.localizedDescription)") }
    }
    #endif
}

/// Appel bloquant du cœur, fait hors du fil principal.
private enum TelegramCall {
    private final class Box: @unchecked Sendable {
        let progress: (@Sendable (Int64, Int64) -> Void)?
        private let lock = NSLock()
        private var stopped = false
        init(_ progress: (@Sendable (Int64, Int64) -> Void)?) { self.progress = progress }
        var isStopped: Bool { lock.withLock { stopped } }
        func stop() { lock.withLock { stopped = true } }
    }

    static func run(_ request: String, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> Data {
        let box = Box(progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    var out: UnsafeMutablePointer<CChar>?
                    let error = take(sl_telegram(request, { ctx, received, total in
                        let box = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
                        box.progress?(Int64(received), Int64(total))
                        return box.isStopped ? 0 : 1
                    }, Unmanaged.passUnretained(box).toOpaque(), &out))
                    let answer = take(out)
                    withExtendedLifetime(box) {}
                    if let error {
                        continuation.resume(throwing: box.isStopped ? CancellationError() : EngineError(message: error))
                    } else {
                        continuation.resume(returning: Data((answer ?? "{}").utf8))
                    }
                }
            }
        } onCancel: { box.stop() }
    }
}

/// Petits secrets dans le trousseau : jamais dans les sauvegardes, ni sur un autre appareil.
enum SecretBox {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.sideloadlocal.secrets", kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> Data? {
        var result: CFTypeRef?
        guard SecItemCopyMatching(query(key).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func write(_ data: Data, _ key: String) {
        SecItemDelete(query(key) as CFDictionary)
        SecItemAdd(query(key).merging([kSecValueData as String: data,
                                       kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
    }

    static func delete(_ key: String) { SecItemDelete(query(key) as CFDictionary) }
}

// MARK: - Lecture d'un canal

extension LinkScanner {
    /// Avec le compte si l'utilisateur est connecté, sinon par l'aperçu public du canal.
    func readTelegram(_ channel: TelegramLink) async -> [TelegramPost] {
        let account = TelegramModel.shared
        if account.connected {
            do {
                step("Lecture du canal avec ton compte Telegram…")
                title = account.channels.first { $0.key == channel.channel }?.title
                return try await account.posts(channel.channel)
            } catch {
                problem = error.localizedDescription
                if channel.isPrivate { return [] }
            }
        } else if channel.isPrivate {
            problem = String(localized: "Ce canal est privé : connecte-toi avec Telegram dans l'onglet Sources pour le lire.")
            return []
        }
        step("Lecture du canal…")
        var posts: [TelegramPost] = []
        var page = channel.preview
        do {
            // Une vingtaine de messages par page : les 300 derniers environ.
            for _ in 0..<15 {
                let answer = try await Self.fetch(page)
                let html = String(decoding: answer.data, as: UTF8.self)
                guard answer.url.path.hasPrefix("/s/") else {
                    problem = String(localized: "Ce canal n'a pas d'aperçu public, ou n'existe pas. Connecte-toi avec Telegram pour le lire.")
                    return []
                }
                if title == nil { title = TelegramPage.title(html) }
                let new = TelegramPage.posts(html).filter { post in !posts.contains { $0.id == post.id } }
                posts += new
                guard let oldest = new.map(\.id).min(), oldest > 1, let next = URL(string: "\(channel.preview.absoluteString)?before=\(oldest)") else { break }
                page = next
            }
        } catch { if posts.isEmpty { problem = error.localizedDescription } }
        return posts
    }

    /// Fichiers .ipa du canal, prêts pour le Store.
    static func apps(_ posts: [TelegramPost], channel: TelegramLink, link: String, name: String) -> [StoreApp] {
        let byID = Dictionary(posts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return posts.filter(\.isApp).sorted { $0.id > $1.id }.map { post in
            let url = channel.post(post.id)
            let file = FileTitle.read(post.file, text: post.text)
            // La fiche est dans le message du fichier, ou dans un message voisin.
            var info = PostInfo(post.text), about = post.text
            if info.isEmpty {
                for id in [post.id - 1, post.id + 1, post.id - 2, post.id + 2] {
                    guard let near = byID[id], near.file.isEmpty, PostInfo.speaks(near.text, of: file.name) else { continue }
                    let other = PostInfo(near.text)
                    if !other.isEmpty { info = other; about = near.text; break }
                }
            }
            let version = AvailableVersion(version: info.version.isEmpty ? file.version : info.version, url: url, date: post.date > 0 ? Date(timeIntervalSince1970: post.date) : nil,
                                           notes: "", size: post.size, sourceName: name)
            let app = SourceClient.CatalogApp(bundleID: info.bundleID ?? url.absoluteString, name: info.title ?? file.name, developer: name, subtitle: "",
                                              iconURL: nil, versions: [version], about: about)
            return StoreApp(app: app, link: link, sourceName: "Telegram · \(name)", featured: false, isFile: true, tweaks: info.tweaks.isEmpty ? nil : info.tweaks)
        }
    }
}

extension AvailableVersion {
    /// Fichier posté dans un canal : pas d'adresse directe, il faut passer par Telegram.
    var telegram: TelegramLink? { TelegramLink(url).flatMap { $0.message == nil ? nil : $0 } }
}

/// Sans compte : ouvre le message dans l'app Telegram.
struct OpenInTelegramButton: View {
    @Environment(\.openURL) private var openURL
    let url: URL
    let full: Bool

    var body: some View {
        Button { openURL(url) } label: {
            if full { Label("Ouvrir dans Telegram", systemImage: "paperplane.fill") } else { Text("Telegram") }
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).fontWeight(.semibold)
    }
}

// MARK: - Écran

struct TelegramView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var telegram = TelegramModel.shared
    @ObservedObject private var store = StoreModel.shared
    @State private var apiID = ""
    @State private var apiHash = ""
    @State private var phone = "+33"
    @State private var code = ""
    @State private var password = ""
    @State private var query = ""
    @State private var leaving = false

    var body: some View {
        List {
            if let problem = telegram.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled) }
            }
            if case .connected(let name) = telegram.step { account(name) } else { signIn }
        }
        .navigationTitle("Telegram")
        .navigationBarTitleDisplayMode(.inline)
        .task { if telegram.connected, telegram.channels.isEmpty { await telegram.loadChannels() } }
        .refreshable { await telegram.loadChannels() }
    }

    @ViewBuilder private var signIn: some View {
        Section("Sans connexion") {
            Label("Colle l'adresse d'un canal public dans Sources, par exemple t.me/nomducanal.", systemImage: "link")
            Label("Pour un fichier posté dans le canal, Solo ouvre Telegram : partage-le ensuite vers Solo.", systemImage: "square.and.arrow.up")
        }
        if telegram.needsKeys { keys } else { login }
    }

    private var keys: some View {
        Section {
            Link(destination: URL(string: "https://my.telegram.org/apps")!) { Label("Ouvrir my.telegram.org", systemImage: "safari") }
            TextField("api_id (des chiffres)", text: $apiID).keyboardType(.numberPad)
            TextField("api_hash", text: $apiHash).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Continuer") {
                if let id = Int(apiID.trimmingCharacters(in: .whitespaces)) { telegram.setKeys(id: id, hash: apiHash.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            .disabled(Int(apiID.trimmingCharacters(in: .whitespaces)) == nil || apiHash.trimmingCharacters(in: .whitespaces).count != 32)
        } header: { Text("Se connecter avec Telegram") } footer: {
            Text("Une seule fois : Telegram demande une clé à chaque app. Connecte-toi sur my.telegram.org, ouvre « API development tools », mets un nom au choix, puis recopie ici api_id et api_hash.")
        }
    }

    @ViewBuilder private var login: some View {
        Section {
            switch telegram.step {
            case .code:
                TextField("Code reçu", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                action("Se connecter", disabled: code.isEmpty) { await telegram.signIn(code); code = "" }
                Button("Changer de numéro") { telegram.restart() }
            case .password(let hint):
                SecureField(hint.isEmpty ? String(localized: "Mot de passe Telegram") : String(localized: "Mot de passe Telegram (indice : \(hint))"), text: $password)
                action("Se connecter", disabled: password.isEmpty) { await telegram.enter(password); password = "" }
                Button("Recommencer") { telegram.restart() }
            default:
                TextField("Numéro de téléphone", text: $phone).keyboardType(.phonePad).textContentType(.telephoneNumber)
                action("Recevoir un code", disabled: phone.filter(\.isNumber).count < 8) { await telegram.requestCode(phone) }
            }
        } header: { Text("Se connecter avec Telegram") } footer: {
            switch telegram.step {
            case .code: Text("Le code arrive dans l'app Telegram, dans la conversation « Telegram ».")
            case .password: Text("C'est le mot de passe de la vérification en deux étapes de Telegram.")
            default: Text("Solo pourra lire tes canaux, même privés, et télécharger leurs fichiers. La session donne accès à ton compte : elle reste dans le trousseau de cet iPhone, et tu peux la fermer ici ou dans Telegram › Réglages › Appareils.")
            }
        }
        if !sl_telegram_ready(), telegram.step == .out {
            Section { Button("Changer api_id et api_hash", role: .destructive) { Task { await telegram.forgetKeys() } } }
        }
    }

    private func action(_ title: LocalizedStringKey, disabled: Bool, _ work: @escaping () async -> Void) -> some View {
        Button { Task { await work() } } label: {
            HStack { Text(title); if telegram.working { Spacer(); ProgressView() } }
        }
        .disabled(disabled || telegram.working)
    }

    @ViewBuilder private func account(_ name: String) -> some View {
        Section {
            Label(name, systemImage: "checkmark.circle.fill")
            Button("Se déconnecter", role: .destructive) { leaving = true }
                .disabled(telegram.working)
                .confirmationDialog("Se déconnecter de Telegram ?", isPresented: $leaving, titleVisibility: .visible) {
                    Button("Se déconnecter", role: .destructive) { Task { await telegram.signOut() } }
                }
        }
        let added = SourceStore.userSources
        let shown = telegram.channels.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.key.localizedStandardContains(query) }
        Section {
            if telegram.channels.isEmpty {
                if telegram.working { HStack { ProgressView(); Text("Lecture de tes canaux…").foregroundStyle(.secondary) } } else { Text("Aucun canal.").foregroundStyle(.secondary) }
            } else {
                TextField("Chercher un canal", text: $query).autocorrectionDisabled()
            }
            ForEach(shown) { channel in
                let link = TelegramLink(channel: channel.key).url
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.title).lineLimit(1)
                        Text(channel.key.hasPrefix("c/") ? String(localized: "Privé") : "@" + channel.key).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.adding != nil, store.addingLink == link.absoluteString {
                        ProgressView()
                    } else if added.contains(link.absoluteString) {
                        Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Ajouté")
                    } else {
                        Button { Task { telegram.problem = await store.add(link) } } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                            .buttonStyle(.borderless).accessibilityLabel("Ajouter").disabled(store.adding != nil)
                    }
                }
            }
        } header: { Text("Tes canaux et groupes") } footer: { Text("Touche + pour mettre les apps d'un canal dans le Store.") }
    }
}

import SwiftUI

/// Connexion en données mobiles sans Wi‑Fi. iOS n'a pas d'API pour couper les données
/// mobiles : un raccourci le fait. Il les coupe une seconde pendant que le VPN loopback tient
/// le tunnel, Solo en profite pour ouvrir la connexion développeur, puis le raccourci les
/// rallume. Idée reprise de taney/locus.
@MainActor
final class CellularConnect: ObservableObject {
    static let shared = CellularConnect()

    static let scheme = "solo"
    static let defaultShortcut = "Solo Connexion 4G"

    enum Phase: Equatable { case idle, starting, armed, working, done, failed(String) }
    @Published private(set) var phase = Phase.idle

    /// Nom du raccourci à lancer.
    var shortcutName: String {
        get {
            let name = UserDefaults.standard.string(forKey: "cellularShortcut")?.trimmingCharacters(in: .whitespaces)
            return (name?.isEmpty == false ? name! : Self.defaultShortcut)
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespaces), forKey: "cellularShortcut") }
    }

    /// Action à faire pendant la fenêtre « données coupées » : ouvrir le tunnel et fixer la position.
    private var pending: (() async -> Bool)?
    private var watchdog: Task<Void, Never>?

    var isBusy: Bool { phase == .starting || phase == .armed || phase == .working }

    /// Lance le raccourci qui coupe les données, en gardant `action` pour la fenêtre ouverte.
    func begin(_ action: @escaping () async -> Bool) {
        guard !isBusy else { return }
        pending = action
        phase = .starting
        run(input: "phase1")
        phase = .armed
        // Si le raccourci ne rappelle jamais, on abandonne proprement.
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard let self, self.isBusy else { return }
            self.pending = nil
            self.phase = .failed(String(localized: "Le raccourci n'a pas répondu. Vérifie qu'il s'appelle « \(self.shortcutName) » et qu'il finit par Ouvrir l'URL solo://connect?stage=blinked."))
        }
    }

    /// Appelé quand le raccourci revient (solo://connect?stage=…).
    func handle(_ url: URL) -> Bool {
        guard url.scheme == Self.scheme, url.host == "connect" else { return false }
        let stage = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "stage" }?.value
        switch stage {
        case "blinked":
            watchdog?.cancel()
            guard let action = pending else { return true }
            pending = nil
            phase = .working
            Task {
                let ok = await action()
                // Rallume les données dans tous les cas.
                run(input: "restore")
                phase = ok ? .done : .failed(String(localized: "La position n'a pas pu être fixée. Réessaie, VPN allumé."))
            }
        case "done":
            if phase != .working { phase = .done }
        default:
            break
        }
        return true
    }

    func reset() { watchdog?.cancel(); pending = nil; phase = .idle }

    private func run(input: String) {
        var c = URLComponents()
        c.scheme = "shortcuts"
        c.host = "run-shortcut"
        c.queryItems = [URLQueryItem(name: "name", value: shortcutName),
                        URLQueryItem(name: "input", value: "text"),
                        URLQueryItem(name: "text", value: input)]
        if let url = c.url { UIApplication.shared.open(url) }
    }
}

/// Écran qui explique comment créer le raccourci.
struct CellularSetupView: View {
    @ObservedObject private var cellular = CellularConnect.shared
    @State private var name = CellularConnect.shared.shortcutName

    var body: some View {
        List {
            Section {
                Label("Change ta position en données mobiles, sans Wi‑Fi.", systemImage: "antenna.radiowaves.left.and.right")
                Text("iOS interdit à une app de couper les données mobiles. Un raccourci le fait à sa place : il les coupe une seconde pendant que Solo ouvre le tunnel, puis les rallume. Il te faut un VPN allumé (le VPN intégré de Solo, ou Clash Mi).")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("1. Nom du raccourci") {
                TextField("Nom du raccourci", text: $name).onChange(of: name) { _, v in cellular.shortcutName = v }
                Text("Le raccourci doit porter exactement ce nom.").font(.caption).foregroundStyle(.secondary)
            }
            Section("2. Les actions du raccourci") {
                step("Crée un raccourci dans l'app Raccourcis d'Apple avec ce nom.")
                step("Ajoute une action « Si » sur l'entrée du raccourci (type Texte).")
                step("Si l'entrée est « phase1 » : Désactiver les données cellulaires, Attendre 2 secondes, Ouvrir l'URL solo://connect?stage=blinked.")
                step("Sinon : Activer les données cellulaires, Ouvrir l'URL solo://connect?stage=done.")
                Text("Si tu utilises un VPN externe (Clash Mi), ajoute aussi « Se connecter au VPN » après avoir rallumé les données.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Link(destination: URL(string: "https://github.com/\(AppModel.repository)")!) { Label("Guide détaillé", systemImage: "book") }
            }
        }
        .navigationTitle("Connexion 4G")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "checkmark.circle") }.font(.callout)
    }
}

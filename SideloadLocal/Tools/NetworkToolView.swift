import SwiftUI
import Network
import Darwin

/// Adresses IPv4 de l'iPhone.
struct NetworkAddress: Identifiable, Hashable {
    let interface: String
    let address: String
    var id: String { interface + address }

    var title: String {
        if interface == "en0" { return String(localized: "Wi‑Fi") }
        if interface.hasPrefix("pdp_ip") { return String(localized: "Données mobiles") }
        if interface.hasPrefix("bridge") { return String(localized: "Partage de connexion") }
        if isTunnel { return "LocalDevVPN" }
        if interface.hasPrefix("utun") || interface.hasPrefix("ipsec") { return "VPN" }
        return interface
    }
    /// Réseau 10.7.0.x des tunnels locaux utilisés par le Sideload et le GPS.
    var isTunnel: Bool { interface.hasPrefix("utun") && address.hasPrefix("10.7.") }

    static func all() -> [NetworkAddress] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var list: [NetworkAddress] = []
        var next = first
        while let item = next?.pointee {
            next = item.ifa_next
            guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), item.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            list.append(NetworkAddress(interface: String(cString: item.ifa_name), address: String(cString: text)))
        }
        return list
    }
}

/// Temps pour ouvrir une connexion vers un serveur (comme un ping, mais sur un port).
enum ConnectionTest {
    /// Une seule réponse, la première. Utilisé seulement depuis la file de la mesure.
    private final class Answer: @unchecked Sendable {
        private var continuation: CheckedContinuation<Double?, Never>?
        private let connection: NWConnection

        init(_ continuation: CheckedContinuation<Double?, Never>, _ connection: NWConnection) {
            self.continuation = continuation
            self.connection = connection
        }

        func give(_ value: Double?) {
            continuation?.resume(returning: value)
            continuation = nil
            connection.cancel()
        }
    }

    /// En millisecondes, ou nil si le serveur ne répond pas en 5 s.
    static func measure(host: String, port: UInt16) async -> Double? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "local.solo.ping")
        let start = DispatchTime.now()
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation, connection)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: answer.give(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                case .failed, .waiting: answer.give(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5) { answer.give(nil) }
        }
    }
}

struct NetworkToolView: View {
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var addresses: [NetworkAddress] = []
    @AppStorage("pingHost") private var host = "apple.com"
    @AppStorage("pingPort") private var port = 443
    @State private var times: [Double?] = []
    @State private var testing: Task<Void, Never>?
    private let attempts = 5

    private var good: [Double] { times.compactMap { $0 } }
    private var target: String {
        // « https://exemple.com/page » collé : on garde le nom du serveur.
        let text = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return URLComponents(string: text)?.host ?? text
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connexion") {
                    LabeledContent("État") {
                        Label(network.summary, systemImage: network.wifi ? "wifi" : network.cellular ? "antenna.radiowaves.left.and.right" : "wifi.slash")
                            .foregroundStyle(network.online ? .green : .orange)
                    }
                    LabeledContent("LocalDevVPN") {
                        Text(addresses.contains(where: \.isTunnel) ? "Connecté" : "Non détecté")
                    }
                }
                Section {
                    if addresses.isEmpty { Text("Aucune adresse").foregroundStyle(.secondary) }
                    ForEach(addresses) { item in
                        Button { copyText(item.address) } label: {
                            LabeledContent(item.title) { Text(item.address).monospacedDigit() }
                        }
                        .foregroundStyle(.primary)
                        .accessibilityHint("Copie l'adresse")
                    }
                } header: { Text("Adresses de l'iPhone") } footer: { Text("Touche une adresse pour la copier.") }
                Section {
                    TextField("Serveur", text: $host).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    LabeledContent("Port") {
                        TextField("443", value: $port, format: .number.grouping(.never)).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                    Button { test() } label: {
                        HStack {
                            Label("Tester", systemImage: "gauge.with.dots.needle.33percent")
                            if testing != nil { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(testing != nil || target.isEmpty || !(1...65_535).contains(port))
                } header: { Text("Tester un serveur") } footer: {
                    Text("Mesure le temps de connexion, 5 fois. 443 est le port des sites web.")
                }
                if !times.isEmpty { Section("Résultat") { results } }
            }
            .navigationTitle("Réseau")
            .homeButton()
            .refreshable { addresses = NetworkAddress.all() }
        }
        .task(id: "\(network.wifi)\(network.cellular)\(network.online)") { addresses = NetworkAddress.all() }
        .onDisappear { testing?.cancel() }
    }

    @ViewBuilder private var results: some View {
        if !good.isEmpty {
            LabeledContent("Moyenne", value: ms(good.reduce(0, +) / Double(good.count)))
            LabeledContent("Du plus rapide au plus lent", value: "\(ms(good.min() ?? 0)) – \(ms(good.max() ?? 0))")
        }
        if testing == nil {
            if good.isEmpty {
                Label("Ce serveur ne répond pas sur ce port.", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            } else if good.count < times.count {
                Label("\(times.count - good.count) essai(s) sans réponse", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private func ms(_ value: Double) -> String { "\(Int(value.rounded())) ms" }

    private func test() {
        times = []
        let host = target, port = UInt16(clamping: port)
        testing = Task {
            for _ in 0..<attempts where !Task.isCancelled {
                times.append(await ConnectionTest.measure(host: host, port: port))
                try? await Task.sleep(for: .milliseconds(200))
            }
            testing = nil
        }
    }
}

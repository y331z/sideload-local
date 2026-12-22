import Foundation

/// Ce que contient un code lu.
enum QRPayload: Equatable {
    case link(URL)
    case wifi(WiFiNetwork)
    case otp(String)
    case text(String)

    init(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.hasPrefix("otpauth://") {
            self = .otp(text)
        } else if let network = WiFiNetwork(text) {
            self = .wifi(network)
        } else if lower.hasPrefix("http://") || lower.hasPrefix("https://"), let url = URL(string: text), url.host != nil {
            self = .link(url)
        } else {
            self = .text(raw)
        }
    }
}

/// Réseau Wi‑Fi dans un QR code : WIFI:T:WPA;S:nom;P:mot de passe;H:true;;
struct WiFiNetwork: Equatable {
    var name: String
    var password: String
    var hidden = false

    init(name: String, password: String, hidden: Bool = false) {
        self.name = name
        self.password = password
        self.hidden = hidden
    }

    init?(_ text: String) {
        guard text.uppercased().hasPrefix("WIFI:") else { return nil }
        var fields: [String: String] = [:]
        var key: String?
        var current = "", escaped = false
        for letter in text.dropFirst(5) {
            if escaped {
                current.append(letter)
                escaped = false
            } else if letter == "\\" {
                escaped = true
            } else if letter == ":", key == nil {
                key = current.uppercased()
                current = ""
            } else if letter == ";" {
                if let key, fields[key] == nil { fields[key] = current }
                key = nil
                current = ""
            } else {
                current.append(letter)
            }
        }
        // Certains générateurs oublient le dernier « ; ».
        if let key, fields[key] == nil { fields[key] = current }
        guard let name = fields["S"], !name.isEmpty else { return nil }
        self.init(name: name, password: fields["P"] ?? "", hidden: fields["H"]?.lowercased() == "true")
    }

    var payload: String {
        let safe = { (text: String) in text.reduce(into: "") { if "\\;,:\"".contains($1) { $0.append("\\") }; $0.append($1) } }
        return "WIFI:T:\(password.isEmpty ? "nopass" : "WPA");S:\(safe(name));" + (password.isEmpty ? "" : "P:\(safe(password));") + (hidden ? "H:true;" : "") + ";"
    }
}

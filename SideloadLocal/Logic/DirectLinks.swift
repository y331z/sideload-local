import Foundation

/// Adresses et fichiers de l'installation sans VPN (lien itms-services).
enum DirectLinks {
    /// Serveur semi-local d'origine : il fabrique la fiche à partir de l'adresse.
    static let defaultServer = "https://api.palera.in/genPlist?bundleid={bundleid}&name={name}&version={version}&fetchurl={url}"

    /// Tout ce qui n'est pas une lettre, un chiffre ou -._~ est codé.
    static func encode(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: safe) ?? ""
    }

    /// Fiche qu'iOS lit avant d'installer : où trouver l'app, et laquelle c'est.
    static func manifest(bundleID: String, name: String, version: String, ipa: URL, icon: URL?) -> Data {
        var assets: [[String: Any]] = [["kind": "software-package", "url": ipa.absoluteString]]
        if let icon {
            assets.append(["kind": "display-image", "url": icon.absoluteString])
            assets.append(["kind": "full-size-image", "url": icon.absoluteString])
        }
        let metadata: [String: Any] = ["bundle-identifier": bundleID, "bundle-version": version, "kind": "software", "title": name]
        let plist: [String: Any] = ["items": [["assets": assets, "metadata": metadata] as [String: Any]]]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    /// Lien qui fait afficher « Voulez-vous installer cette app ? ».
    static func install(manifest: URL) -> URL? {
        URL(string: "itms-services://?action=download-manifest&url=" + encode(manifest.absoluteString))
    }

    /// Adresse de la fiche sur un serveur externe : {bundleid}, {name}, {version} et {url} sont remplacés.
    /// nil si le modèle n'est pas en https ou n'a pas {bundleid} et {url}.
    static func external(_ template: String, bundleID: String, name: String, version: String, ipa: URL) -> URL? {
        let text = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("https://"), text.contains("{bundleid}"), text.contains("{url}") else { return nil }
        let filled = text.replacingOccurrences(of: "{bundleid}", with: encode(bundleID))
            .replacingOccurrences(of: "{name}", with: encode(name))
            .replacingOccurrences(of: "{version}", with: encode(version))
            .replacingOccurrences(of: "{url}", with: encode(ipa.absoluteString))
        return URL(string: filled)
    }

    /// La fiche rendue par un serveur externe parle-t-elle bien de cette app, à cette adresse ?
    static func matches(_ data: Data, bundleID: String, ipa: URL) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let item = (plist["items"] as? [[String: Any]])?.first,
              let metadata = item["metadata"] as? [String: Any], let assets = item["assets"] as? [[String: Any]] else { return false }
        let package = assets.first { $0["kind"] as? String == "software-package" }
        return metadata["bundle-identifier"] as? String == bundleID && package?["url"] as? String == ipa.absoluteString
    }

    /// Certificat (premier bloc PEM) en binaire.
    static func certificate(pem: String) -> Data? {
        guard let start = pem.range(of: "-----BEGIN CERTIFICATE-----"), let end = pem.range(of: "-----END CERTIFICATE-----"),
              start.upperBound < end.lowerBound else { return nil }
        return Data(base64Encoded: String(pem[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }))
    }

    /// Profil iOS qui contient seulement ce certificat.
    static func profile(certificate: Data, id: UUID = UUID(), payload: UUID = UUID()) -> Data {
        let content: [String: Any] = [
            "PayloadType": "com.apple.security.root", "PayloadVersion": 1, "PayloadIdentifier": "local.solo.localhost.certificat",
            "PayloadUUID": payload.uuidString, "PayloadDisplayName": "Solo (cet iPhone)", "PayloadContent": certificate,
            "PayloadCertificateFileName": "solo.cer"
        ]
        let profile: [String: Any] = [
            "PayloadType": "Configuration", "PayloadVersion": 1, "PayloadIdentifier": "local.solo.localhost",
            "PayloadUUID": id.uuidString, "PayloadDisplayName": "Solo : installation sans VPN", "PayloadOrganization": "Solo",
            "PayloadDescription": "Permet à iOS d'installer les apps signées par Solo sans VPN. Ce certificat a été créé sur cet iPhone et ne vaut que pour localhost.",
            "PayloadContent": [content]
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)) ?? Data()
    }
}

import Foundation

/// Adressage du tunnel loopback intégré, calqué sur LocalDevVPN / StosVPN.
///
/// L'interface prend `10.7.1.1/32`, le pair `10.7.0.1/32` (une route /32 pour que les
/// vérifications réseau d'iOS 26.4+/27 ne prennent pas le pair pour un hôte du réseau local).
/// Porté de taney/locus (licence MIT). Partagé entre l'app et l'extension tunnel.
enum LoopbackTunnel {
    static let ifaceIP = "10.7.1.1"
    static let peerIP = "10.7.0.1"
    static let mtu = 1500

    static let ifaceKey = "TunnelIfaceIP"
    static let peerKey = "TunnelPeerIP"

    static let providerBundleID = "local.sideloadlocal.app.tunnel"
    static let description = "Solo (tunnel local)"

    static func subnetMask(_ prefix: Int) -> String {
        let clamped = min(32, max(0, prefix))
        let mask: UInt32 = clamped == 0 ? 0 : ~((1 << (32 - clamped)) - 1)
        return "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
    }

    static func isIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let n = Int(part), (0...255).contains(n) else { return false }
            return !(part.count > 1 && part.first == "0")
        }
    }
}

/// Échange l'adresse source et l'adresse destination d'un paquet IPv4, pour que ce qui est
/// envoyé au faux pair revienne sur l'interface. Aucun octet ne quitte l'iPhone.
enum LoopbackPacketRewriter {
    static let ipv4HeaderMinimum = 20
    static let afInet: Int32 = 2

    @discardableResult
    static func rewriteIPv4Packet(_ packet: inout Data, protocolFamily: Int32 = afInet) -> Bool {
        guard protocolFamily == afInet, packet.count >= ipv4HeaderMinimum else { return false }
        return packet.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress, buffer.count >= ipv4HeaderMinimum else { return false }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            // En-tête IPv4 : source à l'offset 12, destination à l'offset 16 (4 octets chacune).
            for i in 0..<4 { bytes.advanced(by: 12 + i).pointee ^= bytes[16 + i]; bytes.advanced(by: 16 + i).pointee ^= bytes[12 + i]; bytes.advanced(by: 12 + i).pointee ^= bytes[16 + i] }
            return true
        }
    }
}

import Foundation
import NetworkExtension

/// Tunnel loopback : le trafic vers le pair (10.7.0.1) est réécrit et renvoyé sur l'iPhone.
/// `excludedRoutes = [.default()]` garde tout le reste sur l'interface physique (Wi‑Fi/4G).
/// Porté de taney/locus (licence MIT).
final class PacketTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let provider = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let iface = (options?[LoopbackTunnel.ifaceKey] as? String) ?? (provider?[LoopbackTunnel.ifaceKey] as? String) ?? LoopbackTunnel.ifaceIP
        let peer = (options?[LoopbackTunnel.peerKey] as? String) ?? (provider?[LoopbackTunnel.peerKey] as? String) ?? LoopbackTunnel.peerIP
        guard LoopbackTunnel.isIPv4(iface), LoopbackTunnel.isIPv4(peer) else {
            completionHandler(NSError(domain: "Solo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Adresses du tunnel invalides."]))
            return
        }

        let ipv4 = NEIPv4Settings(addresses: [iface], subnetMasks: [LoopbackTunnel.subnetMask(32)])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: peer, subnetMask: LoopbackTunnel.subnetMask(32))]
        ipv4.excludedRoutes = [.default()]

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peer)
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: LoopbackTunnel.mtu)

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error { completionHandler(error); return }
            self?.readPackets()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    private func readPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            var modified = packets
            for index in modified.indices {
                LoopbackPacketRewriter.rewriteIPv4Packet(&modified[index], protocolFamily: protocols[index].int32Value)
            }
            self.packetFlow.writePackets(modified, withProtocols: protocols)
            self.readPackets()
        }
    }
}

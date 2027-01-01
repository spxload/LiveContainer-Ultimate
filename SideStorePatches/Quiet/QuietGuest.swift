#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
import Foundation
import Darwin
import Minimuxer
import MinimuxerCommon

// This lives only in the embedded SideStore image. Nothing from the keychain,
// the pairing file or the portal is sent back to the host.
@MainActor
@objc(LCQuietGuest) final class QuietGuest: NSObject {
    static let launched = getenv("LC_QUIET_LIVEPROCESS_V1") != nil
    private static var used = false

    private static func address(_ route: String) -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(first) }
        var wifi: String?
        var tunnel = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let entry = item.pointee
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr, let name = entry.ifa_name,
                  (entry.ifa_flags & UInt32(IFF_UP)) != 0, Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let label = String(cString:name)
            if label.hasPrefix("utun") { tunnel = true }
            if label == "en0" {
                var ip = addr.withMemoryRebound(to:sockaddr_in.self,capacity:1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
                if ip.s_addr != 0, inet_ntop(AF_INET,&ip,&buffer,socklen_t(INET_ADDRSTRLEN)) != nil {
                    wifi = String(cString:buffer)
                }
            }
        }
        guard let wifi, tunnel else { return nil }
        switch route {
        case "Wi-Fi": return wifi
        case "localhost": return "127.0.0.1"
        case "VPN": return "10.7.0.1"
        default: return nil
        }
    }

    @objc(runRoute:port:host:write:deadline:reply:)
    static func run(route: String, port: Int, host: String, write: Bool, deadline: Double,
                    reply: @escaping (String, Int, Int) -> Void) {
        let app = Bundle.Info.activeBundle
        guard launched, !used, !write || getenv("LC_QUIET_WRITE") != nil, !host.isEmpty, app.bundleIdentifier == host,
              app.bundleURL.pathExtension == "app",
              app.object(forInfoDictionaryKey:"LCQuietLabV1") as? Bool == true,
              let plugins = app.builtInPlugInsURL,
              Bundle(url:plugins.appendingPathComponent("LiveProcess.appex")) != nil,
              let number = UInt16(exactly:port), number > 0,
              let ip = address(route), let wifi = address("Wi-Fi"),
              deadline.isFinite, deadline - ProcessInfo.processInfo.systemUptime <= 25
        else { reply("inactive",0,0); return }
        used = true
        Task { @MainActor in
            let valid = {
                !Task.isCancelled && getenv("LC_QUIET_LIVEPROCESS_V1") != nil &&
                ProcessInfo.processInfo.systemUptime < deadline &&
                UIApplication.shared.isProtectedDataAvailable &&
                !UserDefaults.standard.isPairingReset && UserDefaults.standard.useLocalVPN &&
                !UserDefaults.standard.recreateDatabaseOnNextStart &&
                address("Wi-Fi") == wifi && address(route) == ip
            }
            guard valid(), let pairing = PairingFileManager.shared.fetchPairingFile(for:.rppairing),
                  let saved = Keychain.shared.deviceUDID, !saved.isEmpty,
                  let targets = try? QuietDevice.targets(), !targets.isEmpty
            else { reply("inactive",0,0); return }
            // Only this process uses the advertised port and the confirmed self-route.
            // No persistent override, remote server, em_proxy, or Bonjour retry.
            var binding = ConnectionConfigBinding(
                setTunnelIfaceIp:{ _ in }, setTunnelPeerIp:{ _ in }, setTunnelPeerSubnetMask:{ _ in },
                setTunnelPeerReachable:{ _ in }, setTunnelIfaceSubnetMask:{ _ in },
                getRemoteServerIp:{ "" }, setRemoteReachable:{ _ in },
                getOverrideTunnelPeerIp:{ ip }, setOverrideTunnelPeerReachable:{ _ in },
                getConnectionMode:{ .localVPN }, resolveServicePort:nil)
            binding.verifiedSelfRoute = true
            do {
                try await DatabaseManager.shared.start()
                guard valid() else { reply("interrupted",0,0); return }
                minimuxer.set(MinimuxerParams(backend:.idevice,remotePairingPort:number,deviceProbeTimeout:900))
                await minimuxer.core.bindConnectionConfig(binding)
                try await minimuxer.core.start(pairingFile:pairing,mountPath:ddiMountPath,preferred:.rppairing)
                await minimuxer.network.refreshEndpoint()
            } catch { reply("unavailable",0,0); return }
            guard valid(), minimuxer.core.pairingFileType == .rppairing else {
                reply("unavailable",0,0); return
            }
            let permitted = {
                valid() && Keychain.shared.deviceUDID == saved && !AppManager.shared.isActivelyManagingAnyApp
            }
            let report = await QuietRenewal.run(QuietDevice(permitted:permitted), targets:targets,
                allowInstall:write,valid:permitted,canStartInstall:{
                    permitted() && deadline - ProcessInfo.processInfo.systemUptime > 5
                })
            reply(report.outcome.rawValue,report.verifiedCount,report.requestedCount)
        }
    }
}
#endif

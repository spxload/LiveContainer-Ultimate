#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Darwin
import StikPairFFI

// Only the first self-route with an actual greeting is eligible. Do not
// use arbitrary service addresses or attempt a repair if verification fails.
enum LCProfileCheck {
    static func generation() -> UInt64 { stikpair_profile_generation() }
    static func cancel() { stikpair_cancel_profile_check() }

    static func record() -> Data? {
        for url in [LCPairingFileManager.sideStoreRemoteRPURL,
                    LCPairingFileManager.sideStorePairingURL,
                    LCPairingFileManager.sideStoreLockdownURL] {
            guard let attrs = try? url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
                  attrs.isRegularFile == true, attrs.isSymbolicLink == false,
                  let size = attrs.fileSize, (1...65536).contains(size),
                  let data = try? Data(contentsOf: url), data.count <= 65536,
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let fields = plist as? [String:Any],
                  (fields["public_key"] as? Data)?.count == 32,
                  (fields["private_key"] as? Data)?.count == 32,
                  let id = fields["identifier"] as? String, !id.isEmpty else { continue }
            return data
        }
        return nil
    }

    // Use the extensions that actually survived re-signing. Keep missing
    // embedded profiles as empty entries instead of assuming host coverage.
    static func templates(app: URL, plugins: URL?) -> [(String, Data)] {
        var urls = [app]
        if let plugins, let entries = try? FileManager.default.contentsOfDirectory(
            at: plugins, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            urls += entries.filter { $0.pathExtension == "appex" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return urls.map { url in
            let name = url == app ? "LiveContainer" : url.deletingPathExtension().lastPathComponent
            let profile = url.appendingPathComponent("embedded.mobileprovision")
            guard let attrs = try? profile.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
                  attrs.isRegularFile == true, attrs.isSymbolicLink == false,
                  let size = attrs.fileSize, (1...2097152).contains(size),
                  let bytes = try? Data(contentsOf: profile) else { return (name, Data()) }
            return (name, bytes)
        }
    }

    static func inspect(_ report: LCRPReport, own: in_addr, generation id: UInt64) -> LCRPReport.Profiles? {
        guard !Task.isCancelled, generation() == id,
              let target = report.authorizedTarget(own: own),
              let port = report.port else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        func result(_ code: Int32, _ parts: [LCRPReport.Profiles.Component]? = nil) -> LCRPReport.Profiles {
            .init(path: target.path, code: code, expiry: parts?.first?.date,
                  liveExpiry: parts?.first(where: { $0.name == "LiveProcess" })?.date,
                  ms: Int((ProcessInfo.processInfo.systemUptime-start)*1000), components: parts)
        }
        guard let data = record() else { return result(-1) }
        let entries = templates(app: Bundle.main.bundleURL, plugins: Bundle.main.builtInPlugInsURL)
        guard entries.count <= 16,
              let payload = try? PropertyListSerialization.data(fromPropertyList: entries.map { $0.1 },
                                                               format: .binary, options: 0) else { return result(-10) }
        guard !Task.isCancelled, generation() == id,
              LCRPOwnService.wifiAddress()?.s_addr == own.s_addr else { return nil }
        var dates = [StikPairProfileSummary](repeating:.init(), count:entries.count)
        let code = data.withUnsafeBytes { (record: UnsafeRawBufferPointer) in
            payload.withUnsafeBytes { (templates: UnsafeRawBufferPointer) in
                dates.withUnsafeMutableBufferPointer { out in
                    stikpair_profile_summary(UInt32(bigEndian:target.ip.s_addr), port,
                        record.bindMemory(to: UInt8.self).baseAddress, record.count,
                        templates.bindMemory(to: UInt8.self).baseAddress, templates.count,
                        out.baseAddress, out.count, id)
                }
            }
        }
        guard code >= 0 else { return result(code) }
        return result(code, zip(entries,dates).map { entry, row in
            LCRPReport.Profiles.Component(name:entry.0, seconds:row.expires, total:Int(row.total),
                                          expired:Int(row.expired), repeated:Int(row.repeated), remaining:Int(row.remaining),
                                          earliest:row.earliest,latest:row.latest,templateValid:row.template_valid != 0,
                                          exactCopies:Int(row.embedded_copy),matchingEntitlements:Int(row.matching_entitlements),
                                          commonCertificate:Int(row.common_certificate))
        })
    }
}
#endif

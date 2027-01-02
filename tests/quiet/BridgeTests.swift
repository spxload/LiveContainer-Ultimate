import Foundation
import Glibc
import StikPairFFI

enum LCPairingFileManager {
    static let base = URL(fileURLWithPath:CommandLine.arguments[1])
    static let sideStoreRemoteRPURL = base.appendingPathComponent("remote")
    static let sideStorePairingURL = base.appendingPathComponent("legacy")
    static let sideStoreLockdownURL = base.appendingPathComponent("other")
}
@main enum BridgeTests {
    static func main() throws {
        precondition(MemoryLayout<LCEMStats>.size == 32)
        precondition(lc_em_stop().failed == 1)
        print("PASS EMProxy stats through the real C ABI")
        let own = in_addr(s_addr:inet_addr("192.0.2.1"))
        let ok = LCRPReport.Attempt(path:"VPN",status:.answered,ms:1,version:19)
        let silent = LCRPReport.Attempt(path:"Wi-Fi",status:.silent,ms:2,version:nil)
        func report(_ a:[LCRPReport.Attempt]) -> LCRPReport {
            .init(discovery:"found",port:62027,attempts:a)
        }
        let id = LCProfileCheck.generation()
        precondition(LCProfileCheck.inspect(report([silent]),own:own,generation:id) == nil)
        print("PASS TCP alone never starts a profile read")
        let foreign = LCRPReport.Attempt(path:"other",status:.answered,ms:2,version:19)
        precondition(report([foreign]).authorizedTarget(own:own) == nil)
        let target = report([silent,ok]).authorizedTarget(own:own)!
        precondition(UInt32(bigEndian:target.ip.s_addr)==0x0A070001)
        print("PASS fixed self routes and byte order")
        precondition(LCProfileCheck.inspect(report([ok]),own:own,generation:id)?.code == -1)
        print("PASS missing record stops before connection")
        let fake = try PropertyListSerialization.data(fromPropertyList:["identifier":"fixture","public_key":Data(repeating:0,count:32),"private_key":Data(repeating:0,count:32)],format:.binary,options:0)
        try Data(repeating:0,count:65537).write(to:LCPairingFileManager.sideStoreRemoteRPURL)
        try fake.write(to:LCPairingFileManager.sideStorePairingURL)
        precondition(LCProfileCheck.record()==fake)
        print("PASS oversized file skipped, synthetic record parsed locally")
        LCProfileCheck.cancel()
        precondition(LCProfileCheck.generation() != id)
        precondition(LCProfileCheck.inspect(report([ok]),own:own,generation:id)==nil)
        print("PASS cancellation invalidates old generation")
        let bad=Data("bad".utf8)
        var dates=[StikPairProfileSummary](repeating:.init(expires:12,total:3,expired:1,repeated:1,remaining:1,earliest:0,latest:0,template_valid:0,embedded_copy:0,matching_entitlements:0,common_certificate:0),count:5)
        let code = bad.withUnsafeBytes { (data:UnsafeRawBufferPointer) in
            stikpair_profile_summary(0,62027,data.bindMemory(to:UInt8.self).baseAddress,data.count,data.bindMemory(to:UInt8.self).baseAddress,data.count,&dates,5,LCProfileCheck.generation())
        }
        precondition(code == -1 && dates.allSatisfy({ $0.expires == 0 && $0.total == 0 && $0.expired == 0 && $0.repeated == 0 && $0.remaining == 0 }))
        print("PASS real Swift to Rust ABI rejects invalid record")
        let app=LCPairingFileManager.base
        let plugins=app.appendingPathComponent("PlugIns")
        for name in ["LiveProcess","ShareExtension","LiveWidgetExtension","LaunchAppExtension"] {
            try FileManager.default.createDirectory(at:plugins.appendingPathComponent(name+".appex"),withIntermediateDirectories:true)
        }
        try bad.write(to:plugins.appendingPathComponent("LiveProcess.appex/embedded.mobileprovision"))
        let entries=LCProfileCheck.templates(app:app,plugins:plugins)
        precondition(entries.map{$0.0}==["LiveContainer","LaunchAppExtension","LiveProcess","LiveWidgetExtension","ShareExtension"])
        precondition(entries[2].1==bad && entries[1].1.isEmpty)
        print("PASS installed extensions in stable order with missing profiles preserved")
        var r=report([ok])
        r.profiles = .init(path:"VPN",code:-104,expiry:nil,liveExpiry:nil,ms:8000)
        let wire = try JSONEncoder().encode(r)
        let decoded = try JSONDecoder().decode(LCRPReport.self,from:wire)
        precondition(decoded.profiles?.stage=="verify" && decoded.profiles?.timedOut==true)
        print("PASS timeout keeps stage")
        let old = try JSONDecoder().decode(LCRPReport.self,from:Data(#"{"discovery":"found","port":62027,"attempts":[]}"#.utf8))
        precondition(old.profiles == nil)
        print("PASS old history without read results")
        r.profiles = .init(path:"VPN",code:0,expiry:nil,liveExpiry:nil,ms:50)
        precondition(r.profiles?.stage=="count")
        print("PASS zero count distinguished from a service failure")
    }
}

import Foundation
enum Phone {
    static var mode = ""
    static var events = [String]()
    static var ids = ["host","host.ext"]
    static var installed = ids.map {ALTProvisioningProfile($0,2)}
    static var fresh = ids.map {ALTProvisioningProfile($0,7,fresh:true)}
}
struct GuestBundle {
    enum Info { static let activeBundle=GuestBundle() }
    let bundleIdentifier = "host"
    let bundleURL = URL(fileURLWithPath:"/fixture.app")
    let builtInPlugInsURL:URL?=URL(fileURLWithPath:"/PlugIns")
    func object(forInfoDictionaryKey key:String)->Any?{key=="LCQuietLabV1" && Phone.mode != "notLab"}
    init(){}
    init?(url:URL){ if Phone.mode=="noExtension" {return nil} }
}
extension UserDefaults {
    var isPairingReset:Bool {Phone.mode=="reset"}
    var useLocalVPN:Bool {Phone.mode != "remote"}
    var recreateDatabaseOnNextStart:Bool {false}
}
struct PairingFileManager {
    static let shared=Self()
    func fetchPairingFile(for service:PairingProtocol)->String? {Phone.mode=="noRecord" ? nil : "fixture"}
}
public enum PairingProtocol:Sendable {
    case rppairing
    public var defaultPort:UInt16{49152}
}
struct MinimuxerParams {
    enum Backend{case idevice}
    let backend:Backend
    let remotePairingPort:UInt16
    let deviceProbeTimeout:Int
}
let ddiMountPath="."
extension TestManager {
    func start()async throws {Phone.events.append("database")}
}
extension Mux {
    var network:Self {self}
    func set(_ params:MinimuxerParams) {
        precondition(params.remotePairingPort==62027 && params.backend == .idevice)
    }
    func bindConnectionConfig(_ binding:ConnectionConfigBinding)async{
        precondition(binding.verifiedSelfRoute && binding.getOverrideTunnelPeerIp()=="192.0.2.13")
        precondition(binding.resolveServicePort==nil && binding.getConnectionMode() == .localVPN)
        Phone.events.append("route")
    }
    func start(pairingFile:String,mountPath:String,preferred:PairingProtocol)async throws {
        if Phone.mode=="cancel" {unsetenv("LC_QUIET_LIVEPROCESS_V1")}
        Phone.events.append("start")
    }
    func refreshEndpoint()async{}
    var pairingFileType:PairingProtocol{.rppairing}
}
@main struct TestGuest {
    @MainActor static func main() async {
        let mode=CommandLine.arguments[1]
        Phone.mode=mode
        if mode != "manual" {setenv("LC_QUIET_LIVEPROCESS_V1","1",1)}
        if mode != "noGrant" {setenv("LC_QUIET_WRITE","1",1)}
        func invoke()async->String{
            await withCheckedContinuation{done in
                QuietGuest.run(route:"Wi-Fi",port:mode=="invalidPort" ? 65536:62027,
                    host:mode=="wrongHost" ? "unrelated":"host",write:mode != "dry",
                    deadline:ProcessInfo.processInfo.systemUptime + (mode=="late" ? 3 : 18)) { name,verified,requested in
                        if name=="verified" {precondition(verified==2 && requested==2)}
                        done.resume(returning:name)
                    }
            }
        }
        let result=await invoke()
        let expected=["dry":"wouldRenew","session":"verified","late":"interrupted","cancel":"unavailable",
                      "stale":"unconfirmed","mismatch":"unavailable"][mode] ?? "inactive"
        precondition(result==expected,"expected "+expected+" but got "+result)
        let writes=Phone.events.filter{$0.hasPrefix("host")}
        if mode=="session" {precondition(writes==["host.ext","host"])}
        else if mode=="stale" {precondition(writes==["host.ext"])}
        else {precondition(writes.isEmpty)}
        if expected=="inactive" {precondition(Phone.events.isEmpty)}
        let twice=await invoke()
        precondition(twice=="inactive")
        print("PASS guest",mode)
    }
}

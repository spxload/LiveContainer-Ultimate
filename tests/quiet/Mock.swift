import Foundation
import Glibc
protocol ObservableObject {}
@propertyWrapper struct Published<T> {var wrappedValue:T}
class BGTask {
    var expirationHandler:(()->Void)?
    var completions = [Bool]()
    func setTaskCompleted(success:Bool) { completions.append(success) }
}
class BGAppRefreshTask:BGTask {}
class BGAppRefreshTaskRequest {
    let identifier:String
    var earliestBeginDate:Date?
    init(identifier:String){ self.identifier=identifier }
}
class BGTaskScheduler {
    static let shared = BGTaskScheduler()
    var handler: ((BGTask)->Void)?
    var requests = [BGAppRefreshTaskRequest]()
    func register(forTaskWithIdentifier id:String, using:DispatchQueue, launchHandler: @escaping(BGTask)->Void)->Bool {
        precondition(id=="resigned.renewalcheck")
        handler=launchHandler;return true
    }
    func submit(_ request:BGAppRefreshTaskRequest)throws {requests=[request]}
    func cancel(taskRequestWithIdentifier id:String){requests.removeAll()}
    func getPendingTaskRequests(completionHandler: @escaping([BGAppRefreshTaskRequest])->Void){completionHandler(requests)}
    func wake()->BGAppRefreshTask {
        let t=BGAppRefreshTask();requests=[];handler!(t);return t
    }
}
extension ProcessInfo { var isLowPowerModeEnabled: Bool { false } }
class UIApplication {
    enum Refresh { case available }
    let backgroundRefreshStatus = Refresh.available
     static let shared=UIApplication(); enum State {case background,active}; var applicationState=State.background; var isProtectedDataAvailable=true }
struct MockBundle {
    static let main=MockBundle()
    var builtInPlugInsURL:URL? {URL(fileURLWithPath:"/tmp")}
    init(){}
    init?(url:URL){if !Fixture.ext{return nil}}
    func object(forInfoDictionaryKey:String)->Any?{if forInfoDictionaryKey=="LCQuietLabV1"{return Fixture.lab};return ["resigned.renewalcheck"]}
}
enum Fixture {
    static var snapshot: LCNetworkSample {
        var sample = LCNetworkSample()
        sample.known = true
        sample.add("en0", 0xc0a80103)
        if network { sample.add("utun4", 0xc6120001) }
        return sample
    }
    static var viaVPN=false
    static var lab=true, success=false, hold=false;static var code:Int32=2;static var days=2
    static var ext=true, network=true, pair=true, delay=false, echo=true
    static var defaults=UserDefaults(suiteName: UUID().uuidString)!
}
struct LCPairingEvidence {
    var remote:Bool
    let classic=false,unreadable=false
    static func inspect()->Self{Self(remote:Fixture.pair)}
}
struct LCLocalDevVPNCoordinator {
    let bothPeersMatch:Bool
    struct Trace {let stage = "passed"; let peer = "10.7.0.1"}
    let udpTrace = Trace(), tcpTrace = Trace(), lockdownTrace = Trace()
    var udpOK:Bool {bothPeersMatch}
    var tcpSelfEchoOK:Bool {bothPeersMatch}
    let tcpLockdownOK=false
    static func probeLoopbackAsync() async ->Self {
        if Fixture.delay { try? await Task.sleep(nanoseconds:500_000_000) }
        return Self(bothPeersMatch:Fixture.echo)
    }
}

typealias LCLoopbackProbeResult = LCLocalDevVPNCoordinator
struct LCRPDiscovery {
    static func inspect(readProfiles: Bool = false, includeVPN: Bool = true) async -> LCRPReport {
        if !includeVPN { return .init(discovery:"found",port:62027,attempts:[.init(path:"localhost",status:.closed,ms:7,version:nil)]) }
        if Fixture.success {
            let path = Fixture.viaVPN ? "VPN" : "Wi-Fi"
            var result=LCRPReport(discovery:"found",port:62027,attempts:[.init(path:path,status:.answered,ms:30,version:26)])
            if readProfiles {
                result.profiles = .init(path:path,code:Fixture.code,expiry:nil,liveExpiry:nil,ms:40,components:
                    ["LiveContainer","LiveProcess"].map{ .init(name:$0,seconds:Int64(Date().timeIntervalSince1970)+Int64(Fixture.days*86400)) })
            }
            return result
        }
        return .init(discovery:"found",port:62027,attempts:[.init(path:"VPN",status:.silent,ms:1800,version:nil)])
    }
}
enum LCProfileCheck { static func cancel() {} }

extension String {var loc:String {self}}
@MainActor enum LCQuietIPC {
    static var calls=[Bool]()
    static var saved:((String,Int,Int)->Void)?
    static func start(_ route:String, port:Int,write:Bool,deadline:Double,completion:@escaping(String,Int,Int)->Void) {
        precondition(port==62027 && route=="Wi-Fi" && deadline>ProcessInfo.processInfo.systemUptime)
        calls.append(write)
        if Fixture.hold {saved=completion;return}
        completion(write ? "verified":"wouldRenew",write ? 2:0,2)
    }
    static func cancel() {let done=saved;saved=nil;done?("interrupted",0,0)}
}

enum LCMeasurementHost {
    static func inspect() async -> LCConditionReport.Host {
        .init(sideStore:true,appGroup:true,helper:true,bundledDDI:true,cachedFiles:3,requiredFiles:3,
              signedDebug:true,profileDebug:true,signedMemory:false,profileMemory:false,
              localUDP:true,localTCP:true,osMajor:27,osMinor:2,osPatch:1)
    }
    static func query() async -> LCConditionReport.DDI { .mounted }
}

enum EMFixture {
    static var starts = 0, stops = 0
    static var status: Int32 = 0
    struct Stats {
        var received:UInt32=4, sessions:UInt32=1, tcp:UInt32=2, udp:UInt32=0, sent:UInt32=2
        var retries:UInt32=0, rejected:UInt32=0, failed:UInt32=0
    }
}
func lc_em_start() -> Int32 { EMFixture.starts += 1; return EMFixture.status }
func lc_em_stop() -> EMFixture.Stats { EMFixture.stops += 1; return .init() }

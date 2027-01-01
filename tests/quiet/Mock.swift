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
class UIApplication { static let shared=UIApplication(); enum State {case background,active}; var applicationState=State.background; var isProtectedDataAvailable=true }
struct MockBundle {
    static let main=MockBundle()
    var builtInPlugInsURL:URL? {URL(fileURLWithPath:"/tmp")}
    init(){}
    init?(url:URL){if !Fixture.ext{return nil}}
    func object(forInfoDictionaryKey:String)->Any?{if forInfoDictionaryKey=="LCQuietLabV1"{return Fixture.lab};return ["resigned.renewalcheck"]}
}
enum Fixture {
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
    struct Trace {let peer = "10.7.0.1"}
    let udpTrace = Trace(), tcpTrace = Trace()
    var udpOK:Bool {bothPeersMatch}
    var tcpSelfEchoOK:Bool {bothPeersMatch}
    let tcpLockdownOK=false
    static func probeLoopbackAsync() async ->Self {
        if Fixture.delay { try? await Task.sleep(nanoseconds:500_000_000) }
        return Self(bothPeersMatch:Fixture.echo)
    }
}

struct LCRPDiscovery {
    static func inspect(readProfiles: Bool = false) async -> LCRPReport {
        if Fixture.success {
            var result=LCRPReport(discovery:"found",port:62027,attempts:[.init(path:"Wi-Fi",status:.answered,ms:30,version:26)])
            if readProfiles {
                result.profiles = .init(path:"Wi-Fi",code:Fixture.code,expiry:nil,liveExpiry:nil,ms:40,components:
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

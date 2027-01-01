// Stand-in only for Apple's Bonjour callbacks. No network operations.
protocol NetServiceBrowserDelegate: AnyObject {
    func netServiceBrowser(_ b:NetServiceBrowser,didNotSearch e:[String:NSNumber])
    func netServiceBrowser(_ b:NetServiceBrowser,didFind service:NetService,moreComing:Bool)
}
protocol NetServiceDelegate: AnyObject {
    func netServiceDidResolveAddress(_ service:NetService)
}
class NetServiceBrowser {
    weak var delegate:NetServiceBrowserDelegate?
    static var mode = ""
    func stop(){}
    func searchForServices(ofType:String,inDomain:String) {
        precondition(ofType=="_remotepairing._tcp." && inDomain=="local.")
        switch Self.mode {
        case "denied": delegate?.netServiceBrowser(self,didNotSearch:[:])
        case "wait":break
        default:
            for (ip,port) in [("192.0.2.8",55555),("192.0.2.1",0),("192.0.2.1",62027)] {
                delegate?.netServiceBrowser(self,didFind:NetService(ip,port),moreComing:false)
            }
        }
    }
}
class NetService {
    weak var delegate:NetServiceDelegate?
    var addresses:[Data]?
    let port:Int
    init(_ ip:String,_ port:Int) {
        self.port=port
        var entry=sockaddr_in()
        entry.sin_family=sa_family_t(AF_INET)
        entry.sin_addr=in_addr(s_addr:inet_addr(ip))
        addresses=withUnsafeBytes(of:entry){[Data($0)]}
    }
    func stop(){}
    func resolve(withTimeout:TimeInterval){delegate?.netServiceDidResolveAddress(self)}
}
enum MockOwn {
    static func wifiAddress()->in_addr?{in_addr(s_addr:inet_addr("192.0.2.1"))}
    static func run(own:in_addr,port:UInt16,includeVPN:Bool)->LCRPReport{.init(discovery:"found",port:port,attempts:[])}
}
@main enum BrowserTests {
    @MainActor static func main() async {
        let one = await LCRPDiscovery.inspect()
        precondition(one.port==62027)
        print("PASS ignore foreign service and invalid port")
        NetServiceBrowser.mode="denied"
        let blocked=await LCRPDiscovery.inspect()
        precondition(blocked.port==nil && blocked.discovery=="browse")
        print("PASS failed local discovery")
        NetServiceBrowser.mode="wait"
        let task=Task { await LCRPDiscovery.inspect() }
        try? await Task.sleep(nanoseconds:20_000_000)
        let two=await LCRPDiscovery.inspect()
        precondition(two.discovery=="busy")
        task.cancel()
        let cancelled=await task.value
        precondition(cancelled.port==nil)
        print("PASS simultaneous checks and cancellation")
        let expired=await LCRPDiscovery.inspect()
        precondition(expired.discovery=="missing")
        print("PASS discovery timeout without fallback")
    }
}
enum LCProfileCheck {
    static func generation() -> UInt64 { 0 }
    static func cancel() {}
    static func inspect(_ report:LCRPReport,own:in_addr,generation:UInt64)->LCRPReport.Profiles?{ nil }
}

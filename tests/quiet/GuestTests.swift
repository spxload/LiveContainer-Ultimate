import Foundation
@main enum GuestTests {
    static func main() {
        typealias Request=LCQuietPolicy.TrialRequest
        func inspect(_ path:String="VPN",_ names:[String]=["LiveContainer","LiveProcess"],
                     _ time:Double=8,_ port:UInt16=62027,_ days:Int=2) -> Request? {
            let read=LCRPReport.Profiles(path:path,code:2,expiry:nil,liveExpiry:nil,ms:22,
              components:names.map{ .init(name:$0,seconds:Int64(days*86400)) })
            let rp=LCRPReport(discovery:"found",port:port,attempts:[.init(path:"VPN",status:.answered,ms:1,version:26)],profiles:read)
            return Request.make(rp,write:true,started:0,now:time,date:Date(timeIntervalSince1970:0))
        }
        let job=inspect()!
        precondition(inspect("Wi-Fi")==nil && inspect("external")==nil)
        precondition(inspect("VPN",["LiveContainer"])==nil)
        precondition(inspect("VPN",["LiveContainer","LiveProcess","LiveProcess"])==nil)
        precondition(inspect("VPN",["LiveContainer","LiveProcess"],17)==nil)
        precondition(inspect("VPN",["LiveContainer","LiveProcess"],8,0)==nil)
        precondition(job.receipt("verified",0,0)=="unconfirmed" && job.receipt("verified",2,2)=="verified")
        precondition(job.receipt("verified",1,2)=="unconfirmed" && job.receipt("install",1,2)=="partial")
        precondition(job.receipt("verified",3,3)=="unconfirmed" && job.receipt("unexpected",0,2)=="unconfirmed")
        precondition(inspect("VPN",["LiveContainer","LiveProcess"],9,62027,6)?.receipt("verified",1,1)=="unconfirmed")
        print("PASS host route and receipt validation")
    }
}

import Foundation
struct Cert { var data:Data?=Data([1]); var expiryDate=Date.distantFuture }
struct ALTProvisioningProfile {
    var uuid=UUID()
    var bundleIdentifier:String
    var teamIdentifier="T"
    var isFreeProvisioningProfile=true
    var deviceIDs=["phone"]
    var creationDate:Date
    var expirationDate:Date
    var certificates=[Cert()]
    var entitlements:[String:any Sendable]
    var data:Data
    init(_ name:String, _ days:Int, fresh:Bool=false) {
        bundleIdentifier=name
        creationDate=base.addingTimeInterval(fresh ? -10 : -40000)
        expirationDate=base.addingTimeInterval(TimeInterval(days*86400))
        entitlements=["application-identifier":"T."+name,"com.apple.developer.team-identifier":"T","group":["abc"]]
        data=Data(uuid.uuidString.utf8)
    }
    init(data:Data)throws{self.init("fake",2)}
}
let base=Date(timeIntervalSince1970:1800000000)

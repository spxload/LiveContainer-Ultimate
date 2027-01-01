import Foundation
typealias Profile=ALTProvisioningProfile
typealias Renew=QuietRenewal
@MainActor final class Device:Renew.Access {
    var installed=[Profile("host",2),Profile("host.ext",1)]
    var offered=[Profile("host",7,fresh:true),Profile("host.ext",7,fresh:true)]
    var calls=[String](), active=true, reads=0, dials=0, portal=0
    let mode:String
    init(_ name:String){mode=name}
    func device()async throws->String{
        dials+=1
        if mode=="offline"{throw Renew.Failure.device}
        if mode=="changedPhone" && dials>1 {return "other"}
        return "phone"
    }
    func profiles()async throws->[Profile]{
        reads+=1
        if mode=="readfail" && reads>2 {throw Renew.Failure.device}
        if mode=="race" && reads==2 {installed[0].uuid=UUID()}
        if mode=="identical" {return installed + installed}
        return installed
    }
    func fetch(team:String,identifiers:[String])async throws->[Profile]{
        portal+=1
        if mode=="signedOut"{throw Renew.Failure.noSession}
        if mode=="cancel"{active=false}
        if mode=="portalError"{throw Renew.Failure.app}
        return offered.filter{identifiers.contains($0.bundleIdentifier)}
    }
    func install(_ p:Profile)async throws{
        calls.append(p.bundleIdentifier)
        if mode=="installError" || (mode=="partial" && calls.count==2) {throw Renew.Failure.app}
        if mode=="lost" {return}
        if mode=="ambiguous" {installed.append(p);return}
        installed[installed.firstIndex{$0.bundleIdentifier==p.bundleIdentifier}!]=p
        if mode=="tampered"{installed[1].data=Data([9])}
        if mode=="afterWriteCancel"{active=false}
        if mode=="responseLost"{throw Renew.Failure.device}
    }
}
@main struct Checks {
    @MainActor static func main()async {
        let cases:[(String,Renew.Outcome,Int,Int)] = [
            ("success",.verified,2,2),("inactive",.inactive,0,0),("dry",.wouldRenew,0,0),
            ("insufficientTime",.interrupted,0,0),("timeAfterExtension",.interrupted,1,1),
            ("expiryWhileWaiting",.expired,0,0),
            ("offline",.unavailable,0,0),("noProfile",.missing,0,0),("duplicate",.unconfirmed,1,0),
            ("identical",.verified,2,2),("oldCopies",.verified,2,2),("expiredOnly",.expired,0,0),
            ("manyLive",.ambiguous,0,0),("sameExpiryLive",.ambiguous,0,0),("sameUUIDBadData",.incompatible,0,0),
            ("expired",.expired,0,0),("new",.tooEarly,0,0),("boundary",.verified,1,1),
            ("cancel",.interrupted,0,0),("signedOut",.noSession,0,0),("portalError",.portal,0,0),
            ("wrongTeam",.incompatible,0,0),("wrongDevice",.incompatible,0,0),
            ("wrongCert",.incompatible,0,0),("expiredCert",.incompatible,0,0),
            ("entitlements",.incompatible,0,0),("sameID",.incompatible,0,0),
            ("sameExpiry",.incompatible,0,0),("oldProfile",.incompatible,0,0),
            ("missingCandidate",.incompatible,0,0),("changedPhone",.changed,0,0),("race",.changed,0,0),
            ("installError",.install,1,0),("partial",.install,2,1),("lost",.unconfirmed,1,0),
            ("readfail",.unconfirmed,1,0),("responseLost",.verified,2,2),("tampered",.unconfirmed,1,0),
            ("afterWriteCancel",.unconfirmed,1,0),("ambiguous",.unconfirmed,1,0),("shared",.verified,1,1)]
        for (name,expected,calls,verified) in cases {
            let d=Device(name)
            var targets=d.installed.map{Renew.Target(embedded:$0,signer:Data([1]),signerExpiry:.distantFuture)}
            switch name {
            case "inactive": d.active=false
            case "noProfile":d.installed.removeLast()
            case "duplicate":d.installed.append(d.installed[1])
            case "oldCopies":d.installed += [Profile("host",-2),Profile("host.ext",0)]
            case "expiredOnly":d.installed = [Profile("host",-1),Profile("host",0),Profile("host.ext",1)]
            case "manyLive":d.installed += [Profile("host",6)]
            case "sameExpiryLive":d.installed += [Profile("host",2)]
            case "sameUUIDBadData":
                var extra=d.installed[0];extra.data=Data([8]);d.installed.append(extra)
            case "expired":d.installed[0].expirationDate=base
            case "new","boundary":d.installed=[Profile("host",6),Profile("host.ext",name=="new" ? 5:4)]
            case "wrongTeam":d.offered[1].teamIdentifier="X"
            case "wrongDevice":d.offered[0].deviceIDs=["another"]
            case "wrongCert":d.offered[0].certificates=[]
            case "expiredCert":targets[0] = .init(embedded:d.installed[0],signer:Data([1]),signerExpiry:base)
            case "entitlements":d.offered[0].entitlements["group"]=["foreign"]
            case "sameID":d.offered[0].uuid=d.installed[0].uuid
            case "sameExpiry":d.offered[0].expirationDate=d.installed[0].expirationDate
            case "oldProfile":d.offered[0].creationDate=d.installed[0].creationDate
            case "missingCandidate":d.offered.removeFirst()
            case "shared":targets[1]=targets[0];d.installed.removeLast()
            default:break
            }
            var checkpoints=[Renew.Report]()
            let result=await Renew.run(d,targets:targets,allowInstall:name != "dry",valid:{d.active},
                now:{ name=="expiryWhileWaiting" && d.dials>=3 ? base.addingTimeInterval(86400) : base },
                canStartInstall:{name != "insufficientTime" && (name != "timeAfterExtension" || d.calls.isEmpty)},
                checkpoint:{checkpoints.append($0)})
            if name=="timeAfterExtension" {precondition(checkpoints.last?.verifiedCount==1 && checkpoints.last?.requestedCount==2)}
            if name=="afterWriteCancel" {precondition(checkpoints.last?.outcome == .unconfirmed)}
            precondition(result.outcome==expected && result.verifiedCount==verified && d.calls.count==calls, "failed "+name+" "+result.outcome.rawValue)
            if calls==2{precondition(d.calls==["host.ext","host"])}
            if ["dry","inactive","new","noProfile","offline","expired","manyLive","sameExpiryLive","sameUUIDBadData","expiredOnly"].contains(name){precondition(d.portal==0)}
            print("PASS",name)
        }
    }
}

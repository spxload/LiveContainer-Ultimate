import Foundation
typealias Policy = LCQuietPolicy
@main enum Test {
    static func main() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(10)
        func r(_ h: Double, _ id: String = "new", team: String = "Test", ok: Bool = true) -> Policy.Receipt {
            .init(profileID: id, team: team, validUntil: start.addingTimeInterval(h*3600), compatible: ok)
        }
        func snapshot(_ host: Policy.Receipt, _ ext: Policy.Receipt? = nil) -> Policy.Snapshot {
            var items = ["host":host]
            items["live"] = ext
            return .init(host: "host", required: ["host","live"], installed: items)
        }
        let old = snapshot(r(60,"old"),r(48,"old2"))
        let renewed = snapshot(r(168),r(168))
        func decision(_ snapshot: Policy.Snapshot, ui: Bool = false, vpn: Bool = false) -> Policy.Decision {
            Policy.decide(snapshot, now:start, needsUI:ui, changesVPN:vpn)
        }
        func ok(_ snapshot: Policy.Snapshot) -> Bool { Policy.verified(old,snapshot,started:start,now:now) }
        var n = 0
        func check(_ result: Bool, _ name: String) {
            precondition(result,name)
            n += 1
            print("PASS", name)
        }
        check(decision(old) == .due,"due")
        check(decision(snapshot(r(120),r(96))) == .due,"extension reaches 96-hour threshold")
        check(decision(snapshot(r(0),r(100))) == .expired,"expired host")
        check(decision(renewed) == .tooEarly,"do not refresh every launch")
        check(decision(old,ui:true) == .wouldRequireUI,"interactive sign-in")
        check(decision(old,vpn:true) == .wouldRequireUI,"VPN switch")
        check(decision(snapshot(r(10))) == .missingEvidence,"missing LiveProcess profile")
        check(!ok(old),"unchanged dates")
        check(!ok(snapshot(r(168),r(48))),"extension unchanged")
        check(!ok(snapshot(r(168,"old"),r(168))),"stale identifier")
        check(!ok(snapshot(r(168),r(168,team:"Other"))),"mixed teams")
        check(!ok(snapshot(r(168,team:"Other"),r(168,team:"Other"))),"unexpected team")
        check(!ok(snapshot(r(168),r(168,ok:false))),"missing entitlement")
        check(!ok(snapshot(r(168))),"partial readback")
        check(!ok(snapshot(r(168),r(40))),"regression")
        check(ok(renewed),"verified host and extension")
        check(!Policy.verified(old,renewed,started:now,now:start),"clock reversal")
        var plan = Policy.Plan()
        check(plan.due(start),"first attempt")
        for hours in [1,3,6,6] {
            plan.record("noEcho", at:start, elapsed:31)
            check(plan.next == start.addingTimeInterval(Double(hours*3600)),"backoff \(hours) h")
        }
        let pending = plan.next
        for _ in 0..<100 { plan.recordActivation() }
        check(plan.next == pending && plan.activeCount == 100,"foreground never delays background work")
        check(!plan.due(now),"suppress early retry")
        check(plan.due(start.addingTimeInterval(-100000)),"recover from clock changes")
        for _ in 0..<15 { plan.record("echo",at:start,elapsed:2) }
        check(plan.misses == 0 && plan.history.count == 12,"bounded history")
        let restored = try JSONDecoder().decode(Policy.Plan.self,from:JSONEncoder().encode(plan))
        check(restored.activeCount == 100 && restored.backgroundCount == 19,"cold launch state")
        print(n,"Swift checks passed")
    }
}

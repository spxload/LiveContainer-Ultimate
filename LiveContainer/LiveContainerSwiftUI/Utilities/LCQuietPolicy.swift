import Foundation

// A receipt is evidence from the installed profile service, never from
// embedded.mobileprovision, a cached database, or the Shortcuts completion.
struct LCQuietPolicy {
    struct Receipt: Equatable {
        let profileID: String
        let team: String
        let validUntil: Date
        let compatible: Bool // device, signer, bundle identifier and entitlements checked
    }
    struct Snapshot {
        let host: String
        let required: Set<String> // includes required extensions even if they share a profile
        let installed: [String: Receipt]
        var earliest: Date? {
            guard !host.isEmpty, required.contains(host),
                  let app = installed[host], !app.team.isEmpty else { return nil }
            var date = app.validUntil
            for id in required {
                guard !id.isEmpty, let record = installed[id], record.team == app.team,
                      !record.profileID.isEmpty, record.compatible else { return nil }
                date = min(date, record.validUntil)
            }
            return date
        }
    }
    enum Decision: Equatable {
        case missingEvidence, expired, tooEarly, wouldRequireUI, due
    }
    static let window: TimeInterval = 96 * 3600

    static func decide(_ current: Snapshot, now: Date, needsUI: Bool, changesVPN: Bool) -> Decision {
        guard !needsUI && !changesVPN else { return .wouldRequireUI }
        guard let expiry = current.earliest else { return .missingEvidence }
        guard expiry > now else { return .expired }
        return expiry.timeIntervalSince(now) > window ? .tooEarly : .due
    }

    // Only components due at the start must get a new profile. None may regress.
    static func verified(_ before: Snapshot, _ after: Snapshot, started: Date, now: Date) -> Bool {
        guard started <= now, before.host == after.host, before.required == after.required,
              decide(before, now: started, needsUI: false, changesVPN: false) == .due,
              let expiry = after.earliest, expiry > now else { return false }
        for id in before.required {
            guard let old = before.installed[id], let new = after.installed[id],
                  old.team == new.team, new.validUntil >= old.validUntil else { return false }
            if old.validUntil.timeIntervalSince(started) <= window {
                guard new.profileID != old.profileID, new.validUntil > old.validUntil else { return false }
            }
        }
        return true
    }

    // Used by the host's read-only scheduling trial. No authentication or UI.
    struct Plan: Codable {
        var next: Date?
        var misses = 0
        var last: Date?
        var history: [Entry] = []
        struct Entry: Codable {
            let date: Date
            let state: String
            let ms: Int
            let transport: String?
            let rp: LCRPReport?
        }
        var backgroundCount = 0
        var activeCount = 0
        func due(_ now: Date) -> Bool {
            guard let next else { return true }
            return now >= next || next.timeIntervalSince(now) > 6 * 3600
        }
        mutating func recordActivation() {
            activeCount += 1
        }

        mutating func record(_ result: String, at now: Date, elapsed: Int, transport: String? = nil, rp: LCRPReport? = nil) {
            backgroundCount += 1
            last = now
            history.insert(Entry(date: now, state: result, ms: max(0, elapsed), transport: transport, rp: rp), at: 0)
            history = Array(history.prefix(12))
            misses = result == "echo" ? 0 : min(3, misses + 1)
            let delay: TimeInterval = misses == 1 ? 3600 : (misses == 2 ? 10800 : 21600)
            next = now.addingTimeInterval(delay)
        }
    }
}

extension LCQuietPolicy {
    struct TrialRequest {
        let route: String
        let port: Int
        let write: Bool
        let deadline: Double
        let maxCount: Int

        static func make(_ rp: LCRPReport?, write: Bool, started: Double, now: Double,
                         date: Date) -> TrialRequest? {
            guard now >= started, now - started < 16,
                  let rp, rp.discovery == "found", let port = rp.port, port > 0,
                  let read = rp.profiles, read.code > 0, let parts = read.components,
                  (2...64).contains(parts.count), parts.first?.name == "LiveContainer",
                  parts.contains(where:{ $0.name == "LiveProcess" }),
                  Set(parts.map(\.name)).count == parts.count,
                  parts.allSatisfy({ $0.seconds == -1 || ($0.date ?? .distantPast) > date }),
                  ["Wi-Fi","localhost","VPN"].contains(read.path),
                  rp.attempts.contains(where:{ $0.path == read.path && $0.status == .answered && ($0.version ?? 0) > 0 })
            else { return nil }
            // Multiple distinct candidates permit only a read-only diagnosis.
            let unique = parts.allSatisfy { $0.seconds > 0 && ($0.remaining ?? 1) == 1 }
            let due = parts.contains { ($0.date ?? .distantFuture).timeIntervalSince(date) <= window }
            return TrialRequest(route:read.path,port:Int(port),write:write && unique && due,
                                deadline:started+24,maxCount:parts.count)
        }

        func receipt(_ name: String, _ verified: Int, _ requested: Int) -> String {
            let allowed = ["inactive","busy","unavailable","missing","expired","tooEarly","wouldRenew",
                           "ambiguous","noSession","portal","incompatible","changed","install","unconfirmed",
                           "verified","interrupted","unsupported","noGroup"]
            guard allowed.contains(name), (0...maxCount).contains(requested),
                  (0...requested).contains(verified), write || verified == 0 else { return "unconfirmed" }
            if name == "verified" {
                return write && verified > 0 && requested == verified ? name : "unconfirmed"
            }
            return verified > 0 ? "partial" : name
        }
    }
}

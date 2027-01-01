import Foundation
import SideSign

// A single pass operates on the current signed app and its own extensions.
// No profile is generated locally and a portal response alone is not success.
@MainActor
enum QuietRenewal {
    struct Target {
        let embedded: ALTProvisioningProfile
        let signer: Data
        let signerExpiry: Date

        func accepts(_ profile: ALTProvisioningProfile, device: String, now: Date) -> Bool {
            let identifier = embedded.bundleIdentifier
            guard !identifier.isEmpty, !identifier.contains("*"), !device.isEmpty,
                  profile.bundleIdentifier == identifier, profile.teamIdentifier == embedded.teamIdentifier,
                  !embedded.teamIdentifier.isEmpty, embedded.isFreeProvisioningProfile, profile.isFreeProvisioningProfile,
                  profile.deviceIDs.contains(device), profile.creationDate <= now, now < profile.expirationDate,
                  !signer.isEmpty, signerExpiry > now,
                  profile.certificates.contains(where: { $0.data == signer }),
                  let appID = embedded.entitlements["application-identifier"] as? String,
                  appID.hasSuffix("." + identifier),
                  embedded.entitlements["com.apple.developer.team-identifier"] as? String == embedded.teamIdentifier
            else { return false }
            // Conservative. Defer if the portal changed capabilities or groups.
            return (profile.entitlements as NSDictionary).isEqual(embedded.entitlements as NSDictionary)
        }
    }

    // Never infer the profile chosen by iOS from ordering or the latest expiry.
    // Only byte-identical copies can be collapsed. Never delete any records.
    private static func resolve(_ records: [ALTProvisioningProfile], key: String, team: String,
                                now: Date) -> (ALTProvisioningProfile?, Outcome) {
        var byID = [UUID: ALTProvisioningProfile]()
        for record in records where record.teamIdentifier == team && record.bundleIdentifier == key {
            if let old = byID[record.uuid] {
                guard old.data == record.data, old.expirationDate == record.expirationDate else {
                    return (nil,.incompatible)
                }
            } else {
                byID[record.uuid] = record
            }
        }
        let remaining = byID.values.filter { $0.expirationDate > now }
        guard remaining.count == 1 else {
            return (nil, byID.isEmpty ? .missing : remaining.isEmpty ? .expired : .ambiguous)
        }
        return (remaining.first,.inactive)
    }

    enum Outcome: String {
        case inactive, busy, unavailable, missing, ambiguous, expired, tooEarly, wouldRenew, noSession
        case portal, incompatible, changed, install, unconfirmed, verified, interrupted
    }
    struct Report {
        let outcome: Outcome
        let verifiedCount: Int
        let requestedCount: Int
    }
    @MainActor protocol Access {
        func device() async throws -> String
        func profiles() async throws -> [ALTProvisioningProfile]
        func fetch(team: String, identifiers: [String]) async throws -> [ALTProvisioningProfile]
        func install(_ profile: ALTProvisioningProfile) async throws
    }

    static func run(_ access: Access, targets: [Target], allowInstall: Bool,
                    valid: () -> Bool, now: () -> Date = Date.init,
                    canStartInstall: () -> Bool = { true },
                    checkpoint: (Report) -> Void = { _ in }) async -> Report {
        var verified = 0
        var requested = 0
        func result(_ state: Outcome) -> Report {
            .init(outcome: state, verifiedCount: verified, requestedCount: requested)
        }
        func active() -> Bool { !Task.isCancelled && valid() }
        guard active(), let host = targets.first else { return result(.inactive) }
        let team = host.embedded.teamIdentifier
        guard targets.allSatisfy({ $0.embedded.teamIdentifier == team }) else { return result(.incompatible) }
        var unique = [String:Target]()
        for item in targets {
            let key = item.embedded.bundleIdentifier
            if let other = unique[key], other.signer != item.signer ||
                !(item.embedded.entitlements as NSDictionary).isEqual(other.embedded.entitlements as NSDictionary) {
                return result(.incompatible)
            }
            unique[key] = item
        }
        let device: String
        let initial: [ALTProvisioningProfile]
        do {
            device = try await access.device()
            guard !device.isEmpty, active() else { return result(.interrupted) }
            initial = try await access.profiles()
        } catch { return result(.unavailable) }
        let start = now()
        var before = [String:ALTProvisioningProfile]()
        for (key, target) in unique {
            let (candidate, reason) = resolve(initial, key:key, team:team, now:start)
            guard let current = candidate else { return result(reason) }
            guard target.accepts(current, device:device, now:start) else { return result(.incompatible) }
            before[key] = current
        }
        let hostID = host.embedded.bundleIdentifier
        let due = before.filter { $0.value.expirationDate.timeIntervalSince(start) <= 96 * 3600 }
        // Main app last. Do not rewrite it if an extension fails.
        let order = due.keys.filter { $0 != hostID }.sorted() + (due[hostID] == nil ? [] : [hostID])
        requested = order.count
        checkpoint(result(.interrupted))
        guard active() else { return result(.interrupted) }
        guard !order.isEmpty else { return result(.tooEarly) }
        guard allowInstall else { return result(.wouldRenew) }
        let proposals: [ALTProvisioningProfile]
        do { proposals = try await access.fetch(team:team, identifiers:order) }
        catch Failure.noSession { return result(.noSession) }
        catch { return result(.portal) }
        guard active() else { return result(.interrupted) }
        guard proposals.count == order.count, Set(proposals.map(\.uuid)).count == order.count else {
            return result(.incompatible)
        }
        var accepted = [String:ALTProvisioningProfile]()
        for profile in proposals {
            let key = profile.bundleIdentifier
            guard accepted[key] == nil, let old = due[key], let item = unique[key],
                  !initial.contains(where: { $0.uuid == profile.uuid }),
                  profile.creationDate > old.creationDate, profile.expirationDate > old.expirationDate,
                  profile.expirationDate <= item.signerExpiry,
                  item.accepts(profile, device:device, now:now()) else { return result(.incompatible) }
            accepted[key] = profile
        }
        func confirm(_ profiles: [ALTProvisioningProfile], expected: [String:ALTProvisioningProfile]) -> Bool {
            for (key, expectedProfile) in expected {
                let (candidate, _) = resolve(profiles, key:key, team:team, now:now())
                guard let actual = candidate, actual.uuid == expectedProfile.uuid,
                      actual.expirationDate == expectedProfile.expirationDate, actual.data == expectedProfile.data,
                      unique[key]?.accepts(actual,device:device,now:now()) == true else { return false }
            }
            return true
        }
        do {
            guard try await access.device() == device, active(),
                  confirm(try await access.profiles(), expected:before) else { return result(.changed) }
        } catch { return result(.unavailable) }
        for key in order {
            guard active(), let next = accepted[key] else { return result(.interrupted) }
            do {
                guard try await access.device() == device, active() else { return result(.changed) }
            } catch { return result(.unavailable) }
            guard let prior = before[key], prior.expirationDate > now(), next.expirationDate > now() else {
                return result(.expired)
            }
            guard canStartInstall() else { return result(.interrupted) }
            checkpoint(result(.unconfirmed))
            var threw = false
            do { try await access.install(next) } catch { threw = true }
            // A lost response can mean iOS installed the profile. Never retry blindly.
            guard active() else { return result(.unconfirmed) }
            before[key] = next
            do {
                guard confirm(try await access.profiles(), expected:before) else {
                    return result(threw ? .install : .unconfirmed)
                }
            } catch { return result(.unconfirmed) }
            verified += 1
            checkpoint(result(.interrupted))
        }
        return result(.verified)
    }

    enum Failure: Error { case noSession, device, app }
}

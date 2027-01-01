#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import SideSign
import Minimuxer
import UIKit

@MainActor
struct QuietDevice: QuietRenewal.Access {
    typealias Failure = QuietRenewal.Failure
    let permitted: () -> Bool

    static func targets() throws -> [QuietRenewal.Target] {
        let host = Bundle.Info.activeBundle
        guard let name = host.bundleIdentifier else { throw Failure.app }
        var bundles = [host]
        if let directory = host.builtInPlugInsURL, FileManager.default.fileExists(atPath:directory.path) {
            for url in try FileManager.default.contentsOfDirectory(at:directory, includingPropertiesForKeys:nil)
                where url.pathExtension == "appex" {
                guard let plugin = Bundle(url:url), plugin.bundleIdentifier?.hasPrefix(name + ".") == true else {
                    throw Failure.app
                }
                bundles.append(plugin)
            }
        }
        return try bundles.map { bundle in
            guard let executable = bundle.executableURL,
                  let signing = CertificateManager.shared.getSigningCertificate(at:executable),
                  let der = signing.data else { throw Failure.app }
            let url = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
            let embedded = try ALTProvisioningProfile(data:Data(contentsOf:url))
            guard embedded.bundleIdentifier == bundle.bundleIdentifier ||
                    (bundle !== host && embedded.bundleIdentifier == name) else { throw Failure.app }
            return .init(embedded:embedded, signer:der, signerExpiry:signing.expiryDate)
        }
    }

    func device() async throws -> String {
        guard permitted(), await minimuxer.core.getConnectionMode() == .localVPN,
              case .success(true) = await minimuxer.core.isReady(withNetworkCheck:true, withDDIMountCheck:false),
              let expected = Keychain.shared.deviceUDID, !expected.isEmpty else { throw Failure.device }
        let live = try await minimuxer.core.fetchUDID()
        guard live == expected else { throw Failure.device }
        return live
    }

    func profiles() async throws -> [ALTProvisioningProfile] {
        guard permitted() else { throw Failure.device }
        let records = try await minimuxer.core.readInstalledProfiles()
        return try records.map { try ALTProvisioningProfile(data:$0) }
    }

    func fetch(team expected: String, identifiers: [String]) async throws -> [ALTProvisioningProfile] {
        guard permitted(), AuthManager.shared.hasStoredXcodeToken,
              let team = try? await AuthManager.shared.getAuthenticatedTeam(), team.identifier == expected
        else { throw Failure.noSession }
        let portal = DeveloperPortalProxy.shared
        let registered = try await portal.fetchAppIDs(team:team)
        let apps = try identifiers.map { key -> ALTAppID in
            let matches = registered.filter { $0.bundleIdentifier == key }
            guard matches.count == 1, let app = matches.first else { throw Failure.app }
            return app
        }
        var result = [ALTProvisioningProfile]()
        for app in apps {
            guard permitted(), !Task.isCancelled else { throw CancellationError() }
            let response = try await portal.downloadProvisioningProfile(for:app,
                deviceType:DeveloperPortalProxy.currentDeviceType, team:team)
            result.append(try ALTProvisioningProfile(data:response.data))
        }
        return result
    }

    func install(_ profile: ALTProvisioningProfile) async throws {
        guard permitted(), !Task.isCancelled else { throw Failure.device }
        try await minimuxer.core.installProvisioningProfile(profile:profile.data)
    }
}

@MainActor
enum QuietBackground {
    static let enabledKey = "lab.quiet.enabled"
    static let writeKey = "lab.quiet.install"
    static let resultKey = "lab.quiet.last"
    static let retryKey = "lab.quiet.next"
    static var enabled: Bool { UserDefaults.standard.bool(forKey:enabledKey) }
    private static var worker: Task<Void,Never>?
    private static var timeout: Task<Void,Never>?
    private static var completion: ((UIBackgroundFetchResult) -> Void)?
    private static var token: UUID?
    private static var progress = QuietRenewal.Report(outcome:.interrupted,verifiedCount:0,requestedCount:0)

    static func configure() {
        UIApplication.shared.setMinimumBackgroundFetchInterval(enabled ? 3600 : UIApplication.backgroundFetchIntervalNever)
        if !enabled {
            UserDefaults.standard.set(false,forKey:writeKey)
            if let token { finish(token,progress) }
        }
    }

    static func begin(_ callback: @escaping (UIBackgroundFetchResult) -> Void) {
        let defaults = UserDefaults.standard
        let remaining = defaults.double(forKey:retryKey) - Date().timeIntervalSince1970
        guard worker == nil, enabled, defaults.isBackgroundRefreshEnabled,
              !(remaining > 0 && remaining <= 21600) else { callback(.noData); return }
        let write = defaults.bool(forKey:writeKey)
        let id = UUID()
        token = id
        progress = .init(outcome:.interrupted,verifiedCount:0,requestedCount:0)
        let start = ProcessInfo.processInfo.systemUptime
        completion = callback
        timeout = Task { @MainActor in
            do { try await Task.sleep(nanoseconds:22_000_000_000) } catch { return }
            finish(id,progress)
        }
        worker = Task { @MainActor in
            // Keep the lock until even a cancelled in-flight FFI call has returned.
            defer { worker = nil }
            let valid = {
                !Task.isCancelled && token == id && enabled && defaults.isBackgroundRefreshEnabled &&
                (!write || defaults.bool(forKey:writeKey)) &&
                UIApplication.shared.applicationState == .background &&
                UIApplication.shared.isProtectedDataAvailable &&
                !AppManager.shared.isActivelyManagingAnyApp
            }
            // Cold starts load the persistent store and pairing asynchronously.
            for _ in 0..<20 {
                if !valid() || (DatabaseManager.shared.isStarted && minimuxer.core.isPairingFileLoaded) { break }
                try? await Task.sleep(nanoseconds:200_000_000)
            }
            guard valid(), DatabaseManager.shared.isStarted, let targets = try? QuietDevice.targets() else {
                finish(id,.init(outcome:.inactive,verifiedCount:0,requestedCount:0))
                return
            }
            // Reserve the final five seconds for readback. Never start another
            // install as the background deadline approaches.
            let mayProceed = { valid() && ProcessInfo.processInfo.systemUptime - start < 17 }
            let report = await QuietRenewal.run(QuietDevice(permitted:valid), targets:targets,
                                               allowInstall:write,valid:valid,
                                               canStartInstall:mayProceed,checkpoint:{ snapshot in
                if token == id { progress = snapshot }
            })
            finish(id,report)
        }
    }

    private static func finish(_ id: UUID, _ report: QuietRenewal.Report) {
        guard token == id else { return }
        token = nil
        timeout?.cancel()
        timeout = nil
        worker?.cancel()
        let done = completion
        completion = nil
        let date = Date()
        let defaults = UserDefaults.standard
        let delay: TimeInterval = [.tooEarly,.verified].contains(report.outcome) ? 21600 : 3600
        defaults.set(date.timeIntervalSince1970 + delay,forKey:retryKey)
        let summary = report.outcome.rawValue + " · " + String(report.verifiedCount) + "/" + String(report.requestedCount)
        defaults.set(date.formatted(date:.abbreviated,time:.shortened) + " · " + summary,forKey:resultKey)
        switch report.outcome {
        case .verified: done?(.newData)
        case .wouldRenew, .tooEarly, .inactive, .busy: done?(.noData)
        default: done?(.failed)
        }
    }
}
#endif

#if os(iOS) && !targetEnvironment(macCatalyst)
import BackgroundTasks
import StikPairFFI
import UIKit
import Darwin
import SwiftUI

// This trial measures scheduling, transport and optional profile read access. Never launch a VPN,
// an intent, a sign-in flow or the interactive SideStore fallback from here.
@MainActor
private final class LCEMRun {
    private var active = false
    private var report = LCConditionReport.EM()
    init() {
        switch lc_em_start() {
        case 0: active = true
        case 1: report.state = .busy
        default: report.state = .failed
        }
    }
    @discardableResult func finish() -> LCConditionReport.EM {
        guard active else { return report }
        active = false
        let s = lc_em_stop()
        report.received = s.received
        report.sessions = s.sessions
        report.tcp = s.tcp
        report.udp = s.udp
        report.sent = s.sent
        report.rejected = s.rejected
        report.retries = s.retries
        report.failed = s.failed
        if s.failed > 0 { report.state = .failed }
        else if s.sent > 0 { report.state = .sent }
        else if s.sessions > 0 { report.state = .handshake }
        else if s.received > 0 { report.state = .noHandshake }
        else { report.state = .noTraffic }
        return report
    }
}

@MainActor
final class LCQuietTrial: ObservableObject {
    static let shared = LCQuietTrial()
    private let emKey = "LCQuietEMProxy.v1"
    @Published private(set) var emEnabled = false
    private var backgroundEM: LCEMRun?
    func setEM(_ value: Bool) {
        emEnabled = value
        defaults.set(value, forKey: emKey)
        if !value { backgroundEM?.finish() }
    }

    // Only start for the duration of a check. A busy port belongs to
    // someone else and must never be stopped by this caller.
    private func responder(_ network: LCNetworkSample) -> LCEMRun? {
        guard emEnabled, !network.tunnels.isEmpty else { return nil }
        return LCEMRun()
    }

    static func quickProbe() async -> LCLoopbackProbeResult {
        let run = shared.responder(interfaces())
        defer { run?.finish() }
        return await LCLocalDevVPNCoordinator.probeLoopbackAsync()
    }

    private let enabledKey = "LCQuietTrialEnabled.v1"
    private let readKey = "LCQuietReadProfiles.v1"
    @Published private(set) var readProfiles = false
    private let guestKey = "LCQuietGuest.v1"
    private let writeKey = "LCQuietInstall.v1"
    @Published private(set) var guestEnabled = false
    @Published private(set) var allowWrite = false
    var supportsGuest: Bool { Bundle.main.object(forInfoDictionaryKey:"LCQuietLabV1") as? Bool == true }
    private let planKey = "LCQuietTrialPlan.v1"
    private let defaults = UserDefaults.standard
    @Published private(set) var enabled = false
    @Published private(set) var plan = LCQuietPolicy.Plan()
    @Published private(set) var scheduler = "quiet.inactive"
    private var identifier: String?
    private var running: Task<Void, Never>?
    private var token: UUID?
    private var currentTask: BGAppRefreshTask?
    private var startTime: TimeInterval = 0

    @Published private(set) var checking = false
    @Published private(set) var measurements = LCConditionLog()
    private let measurementKey = "LCQuietConditions.v1"
    private var backgroundSample: LCConditionReport?
    private var initialNetwork = LCNetworkSample()

    private init() {
        if let data = defaults.data(forKey: measurementKey),
           let log = try? JSONDecoder().decode(LCConditionLog.self, from:data), log.schema == 1 {
            measurements = log
        }
        emEnabled = defaults.bool(forKey: emKey)
        readProfiles = defaults.bool(forKey: readKey)
        enabled = defaults.bool(forKey: enabledKey)
        guestEnabled = enabled && readProfiles && defaults.bool(forKey:guestKey) && supportsGuest
        allowWrite = guestEnabled && defaults.bool(forKey:writeKey)
        if let data = defaults.data(forKey: planKey),
           let saved = try? JSONDecoder().decode(LCQuietPolicy.Plan.self, from: data) {
            plan = saved
        }
    }

    func register() {
        guard identifier == nil else { return }
        // SideStore may have rewritten the task identifier during signing.
        guard let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String],
              let id = ids.first(where: { $0.hasSuffix(".renewalcheck") }) else {
            scheduler = "quiet.missing"
            return
        }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in LCQuietTrial.shared.start(refresh) }
        }
        guard registered else { scheduler = "quiet.missing"; return }
        identifier = id
        // Leave existing requests in place on launch. A cold background start
        // must not move a due request into the future before delivery.
        if enabled { scheduler = "quiet.registered" }
    }

    func setGuest(_ value: Bool) {
        guestEnabled = value && enabled && readProfiles && supportsGuest
        defaults.set(guestEnabled,forKey:guestKey)
        if !guestEnabled { setWrite(false) }
    }

    func setWrite(_ value: Bool) {
        allowWrite = value && guestEnabled
        defaults.set(allowWrite,forKey:writeKey)
        if !allowWrite { LCQuietIPC.cancel() }
    }

    func setReadProfiles(_ value: Bool) {
        readProfiles = value
        defaults.set(value, forKey: readKey)
        if !value { setGuest(false); LCProfileCheck.cancel() }
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        defaults.set(value, forKey: enabledKey)
        if value {
            ensureScheduled()
        } else {
            setGuest(false)
            if let id = identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
            if let token { finish(token, "stopped") }
            scheduler = "quiet.inactive"
        }
    }

    private func schedule() {
        guard enabled, let identifier else { return }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        let now = Date()
        let earliest = now.addingTimeInterval(60)
        request.earliestBeginDate = plan.due(now) ? earliest : max(plan.next ?? earliest, earliest)
        do {
            try BGTaskScheduler.shared.submit(request)
            scheduler = "quiet.scheduled"
        } catch {
            scheduler = "quiet.unavailable"
        }
    }

    func activated() {
        if guestEnabled, let token { finish(token,"stopped") }
        guard enabled, token == nil else { return }
        plan.recordActivation()
        save()
        ensureScheduled()
    }

    private func ensureScheduled() {
        guard let identifier else { scheduler = "quiet.missing"; return }
        // Do not replace an already due request on cold launch.
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            let exists = requests.contains { $0.identifier == identifier }
            Task { @MainActor in
                guard self.enabled, self.token == nil else { return }
                if exists { self.scheduler = "quiet.scheduled" }
                else { self.schedule() }
            }
        }
    }

    private func start(_ task: BGAppRefreshTask) {
        guard enabled, token == nil, !checking, plan.due(Date()) else {
            task.setTaskCompleted(success: true)
            if enabled { schedule() }
            return
        }
        let guestOptIn = guestEnabled
        let writeOptIn = allowWrite
        let id = UUID()
        token = id
        currentTask = task
        startTime = ProcessInfo.processInfo.systemUptime
        initialNetwork = Self.interfaces()
        backgroundSample = sample(.background, .unspecified, initialNetwork)
        task.expirationHandler = {
            Task { @MainActor in LCQuietTrial.shared.finish(id, "expired") }
        }
        guard UIApplication.shared.isProtectedDataAvailable else {
            finish(id, "locked")
            return
        }
        guard let plugins = Bundle.main.builtInPlugInsURL,
              Bundle(url: plugins.appendingPathComponent("LiveProcess.appex")) != nil else {
            finish(id, "noExtension")
            return
        }
        running = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let evidence = await Task.detached(priority: .utility) {
                LCPairingEvidence.inspect()
            }.value
            guard !Task.isCancelled, self.token == id else { return }
            self.backgroundSample?.pairing(evidence)
            guard evidence.remote || evidence.classic else {
                self.finish(id, evidence.unreadable ? "unreadable" : "noPair")
                return
            }
            guard Self.hasWiFiAndTunnel() else { self.finish(id, "network"); return }
            self.backgroundEM = self.responder(self.initialNetwork)
            let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
            guard !Task.isCancelled, self.token == id else { return }
            self.backgroundSample?.transport(probe)
            let result = probe.bothPeersMatch ? "echo" :
                (probe.udpOK || probe.tcpSelfEchoOK || probe.tcpLockdownOK ? "partial" : "noEcho")
            let udp = probe.udpOK && probe.udpTrace.peer == "10.7.0.1"
            let tcp = probe.tcpSelfEchoOK && probe.tcpTrace.peer == "10.7.0.1"
            let checks = [("UDP", udp), ("TCP", tcp), ("QueryType", probe.tcpLockdownOK)]
            let summary = checks.map { $0.0 + ($0.1 ? " ✓" : " −") }.joined(separator: "  ")
            var rp: LCRPReport?
            if evidence.remote, Self.hasWiFiAndTunnel(), Self.interfaces().changed(from:self.initialNetwork) == false {
                rp = await LCRPDiscovery.inspect(readProfiles: self.readProfiles)
            }
            guard !Task.isCancelled, self.token == id else { return }
            var detail = summary
            var receipt: String?
            if guestOptIn && self.enabled && self.guestEnabled && self.readProfiles {
                var status = "blocked"
                if let job = LCQuietPolicy.TrialRequest.make(rp, write:writeOptIn && self.allowWrite,
                      started:self.startTime,now:ProcessInfo.processInfo.systemUptime,date:Date()),
                   UIApplication.shared.applicationState == .background,
                   UIApplication.shared.isProtectedDataAvailable, Self.hasWiFiAndTunnel(),
                   Self.interfaces().changed(from:self.initialNetwork) == false {
                    status = await withCheckedContinuation { continuation in
                        LCQuietIPC.start(job.route,port:job.port,write:job.write,deadline:job.deadline) { state,n,total in
                            continuation.resume(returning:job.receipt(state,n,total))
                        }
                    }
                }
                guard !Task.isCancelled, self.token == id else { return }
                receipt = status
                detail += "\nSideStore · " + ("guest." + status).loc
            }
            self.finish(id, result, transport: detail, rp: rp, guest: receipt)
        }
    }

    static func inspectManually() async -> LCRPReport {
        guard shared.token == nil, !shared.checking else { return .skipped("busy") }
        guard hasWiFiAndTunnel() else { return .skipped("changed") }
        shared.checking = true
        let em = shared.responder(interfaces())
        defer { em?.finish(); shared.checking = false }
        return await LCRPDiscovery.inspect(readProfiles: shared.readProfiles)
    }

    private static func hasWiFiAndTunnel() -> Bool { interfaces().ready }

    private static func interfaces() -> LCNetworkSample {
        var snapshot = LCNetworkSample()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return snapshot }
        defer { freeifaddrs(first) }
        snapshot.known = true
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let iface = item.pointee
            cursor = iface.ifa_next
            guard let addr = iface.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET,
                  (iface.ifa_flags & UInt32(IFF_UP)) != 0, let name = iface.ifa_name else { continue }
            let ip = addr.withMemoryRebound(to:sockaddr_in.self, capacity:1) { $0.pointee.sin_addr.s_addr }
            snapshot.add(String(cString:name), UInt32(bigEndian:ip))
        }
        return snapshot
    }

    func clearMeasurements() {
        measurements = LCConditionLog()
        defaults.removeObject(forKey:measurementKey)
    }

    private func append(_ sample: LCConditionReport) {
        measurements.append(sample)
        if let data = try? JSONEncoder().encode(measurements) {
            defaults.set(data, forKey:measurementKey)
        }
    }

    private func sample(_ trigger: LCConditionReport.Trigger, _ label: LCCondition,
                        _ network: LCNetworkSample) -> LCConditionReport {
        var report = LCConditionReport(trigger, label, network:network, read:readProfiles,
                                       guest:guestEnabled, renewal:allowWrite)
        report.protectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
        report.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        report.backgroundRefreshAvailable = UIApplication.shared.backgroundRefreshStatus == .available
        report.liveProcessPresent = Bundle.main.builtInPlugInsURL.flatMap {
            Bundle(url:$0.appendingPathComponent("LiveProcess.appex"))
        } != nil
        report.backgroundEnabled = enabled
        report.labIncluded = supportsGuest
        report.schedulerRegistered = identifier != nil
        report.previousBackgroundRuns = plan.backgroundCount
        report.minutesSinceWake = plan.last.map { Int(Date().timeIntervalSince($0)/60) }
        report.nextRequestedInMinutes = plan.next.map { Int($0.timeIntervalSinceNow/60) }
        return report
    }

    // Never invoke the guest, change VPN, or schedule work from this path.
    func measure(_ label: LCCondition, returned: Bool = false) async -> Bool {
        guard token == nil, !checking, !Task.isCancelled else { return false }
        checking = true
        defer { checking = false }
        let start = ProcessInfo.processInfo.systemUptime
        let network = Self.interfaces()
        var entry = sample(returned ? .returned : .manual, label, network)
        var rp: LCRPReport?
        var em: LCEMRun?
        defer { em?.finish() }
        var result = "locked"
        if entry.protectedDataAvailable == true {
            let evidence = await Task.detached(priority:.utility) { LCPairingEvidence.inspect() }.value
            guard !Task.isCancelled else { return false }
            entry.pairing(evidence)
            entry.fullScan = true
            em = responder(network)
            entry.host = await LCMeasurementHost.inspect()
            guard !Task.isCancelled else { return false }
            result = "network"
            if !network.tunnels.isEmpty, Self.interfaces().changed(from:network) == false {
                let tick = ProcessInfo.processInfo.systemUptime
                let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
                guard !Task.isCancelled else { return false }
                entry.transport(probe)
                entry.probeMs = Int((ProcessInfo.processInfo.systemUptime-tick)*1000)
            }
            if network.wifi, Self.interfaces().changed(from:network) == false {
                let tick = ProcessInfo.processInfo.systemUptime
                rp = await LCRPDiscovery.inspect(readProfiles:entry.readEnabled && readProfiles && evidence.remote,
                                                  includeVPN:network.ready)
                guard !Task.isCancelled else { return false }
                entry.pairingMs = Int((ProcessInfo.processInfo.systemUptime-tick)*1000)
                result = "completed"
            }
            // The DDI status helper uses the loopback transport. Never prepare,
            // download, mount or start JIT as part of a measurement.
            if !entry.readEnabled || !readProfiles { entry.ddi = .disabled }
            else if !evidence.remote { entry.ddi = .noFile }
            else if entry.host?.helper != true { entry.ddi = .noHelper }
            else if !network.ready || rp?.attempts.contains(where:{ $0.path == "VPN" && $0.status == .answered }) != true {
                entry.ddi = .noRoute
            } else if Self.interfaces().changed(from:network) != false ||
                      UIApplication.shared.applicationState != .active || !UIApplication.shared.isProtectedDataAvailable {
                entry.ddi = .interrupted
            } else {
                let tick = ProcessInfo.processInfo.systemUptime
                entry.ddi = await LCMeasurementHost.query()
                entry.ddiMs = Int((ProcessInfo.processInfo.systemUptime-tick)*1000)
            }
        }
        guard !Task.isCancelled else { return false }
        entry.networkChanged = Self.interfaces().changed(from:network)
        if entry.networkChanged == true || rp?.discovery == "changed" { result = "changed" }
        entry.emProxy = em?.finish()
        entry.finish(result, ms:Int((ProcessInfo.processInfo.systemUptime-start)*1000), rp:rp, guest:nil)
        append(entry)
        return true
    }

    private func save() {
        if let data = try? JSONEncoder().encode(plan) { defaults.set(data, forKey: planKey) }
    }

    private func finish(_ id: UUID, _ result: String, transport: String? = nil, rp: LCRPReport? = nil, guest: String? = nil) {
        guard token == id else { return }
        let task = currentTask
        token = nil
        currentTask = nil
        running?.cancel()
        LCQuietIPC.cancel()
        backgroundSample?.emProxy = backgroundEM?.finish()
        backgroundEM = nil
        running = nil
        task?.expirationHandler = nil
        let ms = Int((ProcessInfo.processInfo.systemUptime - startTime) * 1000)
        if var entry = backgroundSample, enabled {
            entry.networkChanged = Self.interfaces().changed(from:initialNetwork)
            entry.finish(result, ms:ms, rp:rp, guest:guest)
            append(entry)
        }
        backgroundSample = nil
        initialNetwork = LCNetworkSample()
        if enabled {
            plan.record(result, at: Date(), elapsed: ms, transport: transport, rp: rp)
            save()
            schedule()
        }
        task?.setTaskCompleted(success: result != "expired" && result != "stopped")
    }
}

private extension LCConditionReport {
    mutating func pairing(_ evidence: LCPairingEvidence) {
        remoteRecord = evidence.remote
        classicRecord = evidence.classic
        unreadableRecord = evidence.unreadable
    }
    mutating func transport(_ result: LCLoopbackProbeResult) {
        udp = Echo(result.udpOK, result.udpTrace.peer, result.udpTrace.stage)
        tcp = Echo(result.tcpSelfEchoOK, result.tcpTrace.peer, result.tcpTrace.stage)
        lockdownQuery = result.tcpLockdownOK
        lockdownStage = Echo(result.tcpLockdownOK, "", result.lockdownTrace.stage).stage
    }
}
#endif

#if os(iOS) && !targetEnvironment(macCatalyst)
@MainActor
private enum LCMeasurementHost {
    static func inspect() async -> LCConditionReport.Host {
        let state = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe:false)
        let groupID: String? = LCSharedUtils.appGroupID()
        let group = groupID.flatMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:$0)
        }
        let control = await Task.detached(priority:.utility) { () -> (Bool?,Bool?) in
            let test = NSExtension.localEchoControl() as? [String:Any]
            return (test?["udp"] as? Bool, test?["tcp"] as? Bool)
        }.value
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return .init(sideStore:UserDefaults.sideStoreExist(), appGroup:group != nil,
                     helper:state.helperAvailable, bundledDDI:state.ddiBundledAvailable,
                     cachedFiles:state.ddiCachedFilesCount, requiredFiles:state.ddiRequiredFilesCount,
                     signedDebug:state.signedGetTaskAllow, profileDebug:state.profileGetTaskAllow,
                     signedMemory:state.signedIncreasedMemory, profileMemory:state.profileIncreasedMemory,
                     localUDP:control.0, localTCP:control.1,
                     osMajor:os.majorVersion, osMinor:os.minorVersion, osPatch:os.patchVersion)
    }

    static func query() async -> LCConditionReport.DDI {
        let path = LCPath.docPath.path
        return await Task.detached(priority:.utility) { () -> LCConditionReport.DDI in
            let result = NSExtension.runStikJITUtilityOperation("checkDDI", docPath:path, timeout:5.0) as? [String:Any]
            if result?["success"] as? Bool == true {
                guard let mounted = result?["ddiMounted"] as? Bool else { return .deviceOK }
                return mounted ? .mounted : .unmounted
            }
            if result?["pairingSource"] as? String == "none" { return .noFile }
            let reason = ((result?["reason"] as? String) ?? (result?["error"] as? String) ?? "").lowercased()
            if reason.contains("timeout") || reason.contains("timed out") { return .timeout }
            return reason.contains("pairing") ? .pairError : .deviceFailed
        }.value
    }
}

@MainActor
struct LCQuietSection: View {
    @ObservedObject private var trial = LCQuietTrial.shared
    @State private var manual: LCRPReport?
    @State private var checking = false

    @ViewBuilder private func rows(_ report: LCRPReport) -> some View {
        if let port = report.port {
            Text("RemotePairing · " + String(port)).font(.caption.bold())
            ForEach(report.attempts, id: \.path) { attempt in
                let version = attempt.version.map { " v" + String($0) } ?? ""
                Text(attempt.path + " · " + ("rp." + attempt.status.rawValue).loc + version)
                    .font(.caption)
                Text(String(attempt.ms) + " ms").font(.caption2).foregroundColor(.secondary)
            }
            if let read = report.profiles {
                let status = read.code >= 0 ? "profileCheck.count".localizeWithFormat(Int(read.code)) :
                    ("profileCheck." + read.stage).loc
                Text(read.path + " · " + status + " · " + String(read.ms) + " ms").font(.caption)
                if read.timedOut { Text("profileCheck.timeout".loc).font(.caption) }
                if let parts = read.components {
                    ForEach(parts, id: \.name) { part in
                        let expired = (part.total ?? 0) > 0 && part.remaining == 0
                        let missing = part.seconds == -1 ? "profileCheck.multiple".loc :
                            (expired ? "profileCheck.allExpired".loc : "profileCheck.unknown".loc)
                        Text(part.name + " · " + (part.date?.formatted(date: .abbreviated, time: .shortened) ?? missing)).font(.caption)
                        if let total = part.total, let old = part.expired, let repeats = part.repeated,
                           let remaining = part.remaining, total > 1 {
                            Text("profileCheck.detail".localizeWithFormat(total,old,repeats,remaining))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                } else if read.code >= 0 {
                    Text("profileCheck.latest".loc).font(.caption)
                    Text("LiveContainer · " + (read.expiry?.formatted(date: .abbreviated, time: .shortened) ?? "profileCheck.unknown".loc)).font(.caption)
                    Text("LiveProcess · " + (read.liveExpiry?.formatted(date: .abbreviated, time: .shortened) ?? "profileCheck.unknown".loc)).font(.caption)
                }
            }
        } else {
            Text(("rp." + report.discovery).loc).font(.caption)
        }
    }

    var body: some View {
        Section {
            Button("rp.test".loc) {
                checking = true
                manual = nil
                Task { @MainActor in
                    manual = await LCQuietTrial.inspectManually()
                    checking = false
                }
            }
            .disabled(checking || trial.checking)
            if checking { ProgressView() }
            if let report = manual { rows(report) }
            Toggle("quiet.toggle".loc, isOn: Binding(
                get: { trial.enabled }, set: { trial.setEnabled($0) }
            ))
            if trial.enabled {
                if trial.supportsGuest && trial.readProfiles {
                    Toggle("guest.toggle".loc,isOn:Binding(get:{ trial.guestEnabled },set:{ trial.setGuest($0) }))
                    if trial.guestEnabled {
                        Toggle("guest.write".loc,isOn:Binding(get:{ trial.allowWrite },set:{ trial.setWrite($0) }))
                        Text("guest.note".loc).font(.caption)
                    }
                }
                Text(trial.scheduler.loc).font(.caption)
                Text("quiet.count".localizeWithFormat(trial.plan.backgroundCount, trial.plan.activeCount))
                    .font(.caption)
                ForEach(trial.plan.history, id: \.date) { item in
                    VStack(alignment: .leading) {
                        Text(("quiet." + item.state).loc)
                        if let transport = item.transport {
                            Text(transport).font(.caption.monospaced())
                        }
                        if let report = item.rp { rows(report) }
                        Text(item.date.formatted(date: .abbreviated, time: .standard) + " · " + String(item.ms) + " ms")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("quiet.title".loc)
        } footer: {
            Text("quiet.note".loc)
        }
    }
}
#endif

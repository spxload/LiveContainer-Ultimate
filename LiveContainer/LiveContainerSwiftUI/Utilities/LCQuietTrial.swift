#if os(iOS) && !targetEnvironment(macCatalyst)
import BackgroundTasks
import UIKit
import Darwin
import SwiftUI

// This trial measures scheduling, transport and optional profile read access. Never launch a VPN,
// an intent, a sign-in flow or the interactive SideStore fallback from here.
@MainActor
final class LCQuietTrial: ObservableObject {
    static let shared = LCQuietTrial()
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

    private init() {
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
        guard enabled, token == nil, plan.due(Date()) else {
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
            guard evidence.remote || evidence.classic else {
                self.finish(id, evidence.unreadable ? "unreadable" : "noPair")
                return
            }
            guard Self.hasWiFiAndTunnel() else { self.finish(id, "network"); return }
            let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
            guard !Task.isCancelled, self.token == id else { return }
            let result = probe.bothPeersMatch ? "echo" :
                (probe.udpOK || probe.tcpSelfEchoOK || probe.tcpLockdownOK ? "partial" : "noEcho")
            let udp = probe.udpOK && probe.udpTrace.peer == "10.7.0.1"
            let tcp = probe.tcpSelfEchoOK && probe.tcpTrace.peer == "10.7.0.1"
            let checks = [("UDP", udp), ("TCP", tcp), ("QueryType", probe.tcpLockdownOK)]
            let summary = checks.map { $0.0 + ($0.1 ? " ✓" : " −") }.joined(separator: "  ")
            var rp: LCRPReport?
            if evidence.remote, Self.hasWiFiAndTunnel() {
                rp = await LCRPDiscovery.inspect(readProfiles: self.readProfiles)
            }
            guard !Task.isCancelled, self.token == id else { return }
            var detail = summary
            if guestOptIn && self.enabled && self.guestEnabled && self.readProfiles {
                var status = "blocked"
                if let job = LCQuietPolicy.TrialRequest.make(rp, write:writeOptIn && self.allowWrite,
                      started:self.startTime,now:ProcessInfo.processInfo.systemUptime,date:Date()),
                   UIApplication.shared.applicationState == .background,
                   UIApplication.shared.isProtectedDataAvailable, Self.hasWiFiAndTunnel() {
                    status = await withCheckedContinuation { continuation in
                        LCQuietIPC.start(job.route,port:job.port,write:job.write,deadline:job.deadline) { state,n,total in
                            continuation.resume(returning:job.receipt(state,n,total))
                        }
                    }
                }
                guard !Task.isCancelled, self.token == id else { return }
                detail += "\nSideStore · " + ("guest." + status).loc
            }
            self.finish(id, result, transport: detail, rp: rp)
        }
    }

    static func inspectManually() async -> LCRPReport {
        guard shared.token == nil else { return .skipped("busy") }
        guard hasWiFiAndTunnel() else { return .skipped("changed") }
        return await LCRPDiscovery.inspect(readProfiles: shared.readProfiles)
    }

    private static func hasWiFiAndTunnel() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(first) }
        var wifi = false, vpn = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let iface = item.pointee
            cursor = iface.ifa_next
            guard let addr = iface.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET,
                  (iface.ifa_flags & UInt32(IFF_UP)) != 0, let name = iface.ifa_name else { continue }
            let label = String(cString: name)
            if label == "en0" { wifi = true }
            if label.hasPrefix("utun") { vpn = true }
        }
        return wifi && vpn
    }

    private func save() {
        if let data = try? JSONEncoder().encode(plan) { defaults.set(data, forKey: planKey) }
    }

    private func finish(_ id: UUID, _ result: String, transport: String? = nil, rp: LCRPReport? = nil) {
        guard token == id else { return }
        let task = currentTask
        token = nil
        currentTask = nil
        running?.cancel()
        LCQuietIPC.cancel()
        running = nil
        task?.expirationHandler = nil
        let ms = Int((ProcessInfo.processInfo.systemUptime - startTime) * 1000)
        if enabled {
            plan.record(result, at: Date(), elapsed: ms, transport: transport, rp: rp)
            save()
            schedule()
        }
        task?.setTaskCompleted(success: result != "expired" && result != "stopped")
    }
}
#endif

#if os(iOS) && !targetEnvironment(macCatalyst)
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
                        let missing = part.seconds == -1 ? "profileCheck.multiple".loc : "profileCheck.unknown".loc
                        Text(part.name + " · " + (part.date?.formatted(date: .abbreviated, time: .shortened) ?? missing)).font(.caption)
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
            Toggle("profileCheck.toggle".loc, isOn: Binding(
                get: { trial.readProfiles }, set: { trial.setReadProfiles($0) }
            ))
            if trial.readProfiles { Text("profileCheck.note".loc).font(.caption) }
            Button("rp.test".loc) {
                checking = true
                manual = nil
                Task { @MainActor in
                    manual = await LCQuietTrial.inspectManually()
                    checking = false
                }
            }
            .disabled(checking)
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

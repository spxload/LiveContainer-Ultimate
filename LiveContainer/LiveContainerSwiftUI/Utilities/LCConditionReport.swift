import Foundation

// No socket addresses, SSIDs, bundle IDs, profile contents or free-form log
// strings in persisted samples. Only the settings chosen by the user are labels.
enum LCCondition: String, Codable, CaseIterable {
    case unspecified, stash, speedDual, clashMi, wireGuard, localDevVPN, noVPN, stashWG, stashMasque, stashTail, stashLink, stashChain, shadowrocket
}

struct LCNetworkSample: Equatable {
    enum Range: String, Codable { case loopbackRange, benchmarkRange, other }
    var known = false
    var wifi = false
    var cellular = false
    var tunnels = [Range]()
    // Memory only. Compare the Wi-Fi and tunnel endpoints at test boundaries.
    private var endpoints = Set<String>()
    mutating func add(_ name: String, _ ip: UInt32) {
        guard ip != 0 else { return }
        if name.hasPrefix("pdp_ip") { cellular = true; return }
        guard name == "en0" || name.hasPrefix("utun") else { return }
        guard endpoints.insert(name + "/" + String(ip)).inserted else { return }
        if name == "en0" { wifi = true; return }
        switch ip {
        case 0x0a070000...0x0a0701ff: tunnels.append(.loopbackRange)
        case 0xc6120000...0xc613ffff: tunnels.append(.benchmarkRange)
        default: tunnels.append(.other)
        }
        tunnels.sort { $0.rawValue < $1.rawValue }
    }
    var ready: Bool { known && wifi && !tunnels.isEmpty }
    func changed(from start: Self) -> Bool? {
        known && start.known ? endpoints != start.endpoints : nil
    }
}

struct LCConditionReport: Codable {
    enum Trigger: String, Codable { case manual, returned, background }
    enum Peer: String, Codable { case expected, different, unknown }
    struct Echo: Codable {
        let matchedData: Bool
        let peer: Peer
        let stage: String
        init(_ ok: Bool, _ address: String, _ phase: String) {
            matchedData = ok
            peer = address.isEmpty ? .unknown : address == "10.7.0.1" ? .expected : .different
            stage = ["socket","connect","send","return","mismatch","incomplete","query","invalid","passed"]
                .contains(phase) ? phase : "unknown"
        }
    }
    struct Part: Codable {
        let component: String
        let multiple: Bool
        let hoursLeft: Int?
        let total, expired, repeated, remaining: Int?
        let templateValid: Bool?
        let earliestHours, latestHours, exactCopies, matchingEntitlements, commonCertificate: Int?
        init(_ entry: LCRPReport.Profiles.Component, at date: Date) {
            let known = ["LiveContainer","LaunchAppExtension","LiveProcess","LiveWidgetExtension","ShareExtension"]
            component = known.contains(entry.name) ? entry.name : "extension"
            multiple = entry.seconds == -1
            hoursLeft = entry.date.map { Int(floor($0.timeIntervalSince(date)/3600)) }
            total = entry.total
            expired = entry.expired
            repeated = entry.repeated
            remaining = entry.remaining
            templateValid = entry.templateValid
            exactCopies = entry.exactCopies
            matchingEntitlements = entry.matchingEntitlements
            commonCertificate = entry.commonCertificate
            func hours(_ seconds: Int64?) -> Int? {
                guard let seconds, seconds > 0 else { return nil }
                return Int(floor((Double(seconds) - date.timeIntervalSince1970) / 3600))
            }
            earliestHours = hours(entry.earliest)
            latestHours = hours(entry.latest)
        }
    }
    struct Read: Codable {
        let path: String
        let code: Int32
        let stage: String
        let timedOut: Bool
        let ms: Int
        let components: [Part]?
    }
    let date: Date
    let trigger: Trigger
    let condition: LCCondition
    let interfacesKnown, wifiIPv4, cellularIPv4: Bool
    let tunnelIPv4: [LCNetworkSample.Range]
    let readEnabled, guestEnabled, renewalEnabled: Bool
    var protectedDataAvailable, lowPower, backgroundRefreshAvailable, liveProcessPresent: Bool?
    struct Host: Codable {
        let sideStore, appGroup, helper, bundledDDI: Bool
        let cachedFiles, requiredFiles: Int
        let signedDebug, profileDebug, signedMemory, profileMemory: Bool
        let localUDP, localTCP: Bool?
        let osMajor, osMinor, osPatch: Int
    }
    enum DDI: String, Codable {
        case mounted, unmounted, deviceOK, noFile, timeout, pairError, deviceFailed
        case noRoute, disabled, noHelper, interrupted
    }
    struct EM: Codable {
        enum State: String, Codable { case busy, failed, noTraffic, noHandshake, handshake, sent }
        var state: State = .noTraffic
        var received: UInt32 = 0, sessions: UInt32 = 0, retries: UInt32 = 0
        var tcp: UInt32 = 0, udp: UInt32 = 0, sent: UInt32 = 0
        var rejected: UInt32 = 0, failed: UInt32 = 0
    }
    var emProxy: EM?
    var host: Host?
    var ddi: DDI?
    var probeMs, pairingMs, ddiMs: Int?
    var backgroundEnabled, labIncluded, schedulerRegistered: Bool?
    var previousBackgroundRuns, minutesSinceWake, nextRequestedInMinutes: Int?
    var networkChanged: Bool?
    var lockdownStage: String?
    var fullScan: Bool?
    var profileResult: String {
        if let read { return read.stage }
        if readEnabled == false { return "disabled" }
        if remoteRecord != true { return "record" }
        if !wifiIPv4 { return "noWiFi" }
        if discovery != "found" { return "noService" }
        if !attempts.contains(where:{ $0.status == .answered }) { return "noAnswer" }
        return "interrupted"
    }
    var remoteRecord, classicRecord, unreadableRecord: Bool?
    var udp, tcp: Echo?
    var lockdownQuery: Bool?
    var elapsedMs = 0
    var outcome = "pending"
    var sideStore: String?
    var profileStage: String?
    var discovery: String?
    var advertisedPort: UInt16?
    var attempts = [LCRPReport.Attempt]()
    var read: Read?

    init(_ trigger: Trigger, _ label: LCCondition, network: LCNetworkSample,
         read: Bool, guest: Bool, renewal: Bool, at date: Date = Date()) {
        self.date = date
        self.trigger = trigger
        condition = trigger == .manual ? label : .unspecified
        interfacesKnown = network.known
        wifiIPv4 = network.wifi
        cellularIPv4 = network.cellular
        tunnelIPv4 = network.tunnels
        readEnabled = read
        guestEnabled = guest
        renewalEnabled = renewal
    }

    mutating func finish(_ result: String, ms: Int, rp: LCRPReport?, guest: String?) {
        defer { profileStage = profileResult }
        let results = ["echo","partial","noEcho","expired","locked","noExtension","unreadable",
                       "noPair","network","stopped","changed","completed"]
        outcome = results.contains(result) ? result : "unknown"
        elapsedMs = max(0, ms)
        let receipts = ["blocked","inactive","busy","unavailable","missing","expired","tooEarly","wouldRenew",
                        "ambiguous","noSession","portal","incompatible","changed","install","unconfirmed",
                        "verified","partial","interrupted","unsupported","noGroup"]
        if let guest, receipts.contains(guest) { sideStore = guest }
        guard let rp else { return }
        discovery = ["found","changed","busy","missing","browse"].contains(rp.discovery) ? rp.discovery : "unknown"
        advertisedPort = rp.port
        let paths = ["Wi-Fi","localhost","VPN"]
        attempts = Array(rp.attempts.filter { paths.contains($0.path) }.prefix(3))
        guard readEnabled, let r = rp.profiles, paths.contains(r.path) else { return }
        read = Read(path:r.path, code:r.code, stage:r.stage, timedOut:r.timedOut, ms:r.ms,
                    components:r.components?.prefix(16).map { Part($0, at:date) })
    }
}

struct LCConditionLog: Codable {
    let schema: Int
    private(set) var samples: [LCConditionReport]
    init() { schema = 1; samples = [] }
    mutating func append(_ report: LCConditionReport) {
        samples.insert(report, at:0)
        samples = Array(samples.prefix(24))
    }
    func export() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct LCConditionDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let value = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:data)
    }
}

private extension LCCondition {
    var title: String {
        switch self {
        case .unspecified: return "measure.unknown".loc
        case .stash: return "Stash"
        case .stashWG: return "Stash · WireGuard"
        case .stashMasque: return "Stash · MASQUE"
        case .stashTail: return "Stash · Tailscale"
        case .stashLink: return "StashLink"
        case .stashChain: return "Stash · " + "measure.chain".loc
        case .shadowrocket: return "Shadowrocket"
        case .speedDual: return "Stash · Speed Dual"
        case .clashMi: return "Clash Mi"
        case .wireGuard: return "WireGuard"
        case .localDevVPN: return "LocalDevVPN"
        case .noVPN: return "measure.none".loc
        }
    }
}

@MainActor
struct LCConditionSection: View {
    @ObservedObject private var trial = LCQuietTrial.shared
    @State private var label = LCCondition.unspecified
    @State private var job: Task<Void,Never>?
    @State private var status = ""
    @State private var watchUntil: Date?
    @State private var wentToBackground = false
    @State private var document: LCConditionDocument?
    @State private var exporting = false
    @State private var clearing = false

    private func run(returned: Bool = false) {
        guard job == nil, !exporting else { return }
        status = ""
        let condition = label
        job = Task { @MainActor in
            let recorded = await trial.measure(condition, returned:returned)
            if !recorded && !Task.isCancelled { status = "rp.busy".loc }
            job = nil
        }
    }

    private func symbol(_ echo: LCConditionReport.Echo?) -> String {
        guard let echo else { return "—" }
        guard echo.matchedData else { return "×" }
        return echo.peer == .expected ? "✓" : "?"
    }

    private func mark(_ flag: Bool?) -> String {
        guard let flag else { return "—" }
        return flag ? "✓" : "×"
    }

    private func stage(_ echo: LCConditionReport.Echo) -> String {
        if echo.matchedData { return (echo.peer == .expected ? "measure.returnedOK" : "measure.otherPeer").loc }
        let known = ["socket","connect","send","return","mismatch","incomplete","query","invalid"]
        return known.contains(echo.stage) ? ("diag." + echo.stage).loc : "measure.unknown".loc
    }

    @ViewBuilder private func details(_ item: LCConditionReport) -> some View {
        if let host = item.host {
            Text("localhost · UDP " + mark(host.localUDP) + "   TCP " + mark(host.localTCP))
            Text("SideStore " + mark(host.sideStore) + "   LiveProcess " + mark(item.liveProcessPresent))
            Text("measure.group".loc + " " + mark(host.appGroup))
            Text("DDI · " + "measure.cache".localizeWithFormat(host.cachedFiles,host.requiredFiles))
        }
        Text("Wi-Fi " + mark(item.wifiIPv4) + "   TUN IPv4 " + mark(!item.tunnelIPv4.isEmpty))
        Text("RemotePairing " + mark(item.remoteRecord) + "   Classic Lockdown " + mark(item.classicRecord))
        if let udp = item.udp { Text("UDP · " + stage(udp)) }
        if let tcp = item.tcp { Text("TCP · " + stage(tcp)) }
        if let ddi = item.ddi { Text("StikJIT · " + ("diag." + ddi.rawValue).loc) }
        Text("measure.backgroundState".loc + " " + mark(item.backgroundRefreshAvailable))
        Text("measure.backgroundCount".localizeWithFormat(item.previousBackgroundRuns ?? 0))
    }

    @ViewBuilder private func counts(_ part: LCConditionReport.Part) -> some View {
        if let total = part.total, let old = part.expired, let copies = part.repeated, let left = part.remaining {
            Text(part.component + " · " + "profileCheck.detail".localizeWithFormat(total,old,copies,left))
            if part.templateValid == false { Text("measure.template".loc) }
            if let exact = part.exactCopies, let rights = part.matchingEntitlements, let cert = part.commonCertificate, left > 0 {
                Text("measure.matches".localizeWithFormat(exact,rights,cert))
                if let first = part.earliestHours, let last = part.latestHours {
                    Text("measure.range".localizeWithFormat(first,last))
                }
            }
        }
    }

    @ViewBuilder private func emRows(_ em: LCConditionReport.EM) -> some View {
        Text("EMProxy · " + ("em." + em.state.rawValue).loc)
        if em.state != .busy {
            Text("em.count".localizeWithFormat(Int(em.received), Int(em.sessions), Int(em.retries)))
            Text("em.packets".localizeWithFormat(Int(em.tcp), Int(em.udp), Int(em.sent)))
            if em.failed > 0 || em.rejected > 0 {
                Text("em.errors".localizeWithFormat(Int(em.rejected), Int(em.failed)))
            }
        }
    }

    private func summary(_ item: LCConditionReport) -> some View {
        let title = item.trigger == .manual ? item.condition.title : ("measure." + item.trigger.rawValue).loc
        return VStack(alignment:.leading, spacing:4) {
            Text(title + " · " + item.date.formatted(date:.abbreviated,time:.standard)).bold()
            if item.networkChanged == true || item.outcome == "changed" {
                Text("rp.changed".loc).foregroundColor(.orange)
            } else if item.outcome != "completed" {
                Text(("quiet." + item.outcome).loc)
            }
            if let em = item.emProxy { emRows(em) }
            DisclosureGroup("measure.details".loc) { details(item) }
            if let lockdown = item.lockdownQuery {
                Text("UDP " + symbol(item.udp) + "   TCP " + symbol(item.tcp) + "   QueryType " + (lockdown ? "✓" : "×"))
            }
            if let discovery = item.discovery, discovery != "found" { Text(("rp." + discovery).loc) }
            ForEach(item.attempts, id: \.path) { a in
                let version = a.version.map { " v" + String($0) } ?? ""
                let message = ("rp." + a.status.rawValue).loc + version
                Text(a.path + " · " + message + " · " + String(a.ms) + " ms")
            }
            if let read = item.read {
                let note = read.code >= 0 ? "profileCheck.count".localizeWithFormat(Int(read.code)) :
                    ("profileCheck." + read.stage).loc
                Text(read.path + " · " + note + " · " + String(read.ms) + " ms")
                ForEach(Array((read.components ?? []).enumerated()), id: \.offset) { _, part in
                    counts(part).foregroundColor(.secondary)
                }
            } else if item.fullScan == true {
                Text(("measure.skip." + item.profileResult).loc)
            }
            if let receipt = item.sideStore { Text("SideStore · " + ("guest." + receipt).loc) }
        }.font(.caption)
    }

    var body: some View {
        Section {
            Picker("measure.label".loc, selection:$label) {
                ForEach(LCCondition.allCases, id: \.self) { Text($0.title).tag($0) }
            }.disabled(job != nil)
            Toggle("em.toggle".loc, isOn:Binding(get:{trial.emEnabled},set:{trial.setEM($0)}))
                .disabled(trial.checking || job != nil)
            if trial.emEnabled { Text("em.help".loc).font(.caption).foregroundColor(.secondary) }
            Toggle("profileCheck.toggle".loc, isOn:Binding(get:{trial.readProfiles},set:{ trial.setReadProfiles($0) }))
            Button("measure.run".loc) { run() }.disabled(trial.checking || job != nil)
            if job != nil { ProgressView() }
            Toggle("measure.watch".loc, isOn:Binding(
                get:{ (watchUntil ?? .distantPast) > Date() },
                set:{ watchUntil = $0 ? Date().addingTimeInterval(900) : nil }
            ))
            if !status.isEmpty { Text(status).font(.caption) }
            if let latest = trial.measurements.samples.first {
                summary(latest)
                if trial.measurements.samples.count > 1 {
                    DisclosureGroup("measure.history".loc) {
                        ForEach(Array(trial.measurements.samples.dropFirst()), id: \.date) { summary($0) }
                    }
                }
                Button("measure.copy".loc) {
                    guard let data = try? trial.measurements.export(),
                          let text = String(data:data, encoding:.utf8) else { status = "measure.error".loc; return }
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:text]],
                        options:[.localOnly:true, .expirationDate:Date().addingTimeInterval(600)])
                    status = "measure.copied".loc
                }.disabled(job != nil)
                Button("measure.file".loc) {
                    guard let data = try? trial.measurements.export() else { status = "measure.error".loc; return }
                    watchUntil = nil
                    document = LCConditionDocument(data)
                    exporting = true
                }.disabled(job != nil)
                Button("measure.clear".loc, role:.destructive) { clearing = true }.disabled(job != nil)
            }
        } header: {
            Text("measure.title".loc)
        } footer: {
            Text("measure.note".loc)
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in
            wentToBackground = true
            job?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) { _ in
            guard wentToBackground else { return }
            wentToBackground = false
            guard let until = watchUntil else { return }
            if until > Date() { run(returned:true) } else { watchUntil = nil }
        }
        .onDisappear { job?.cancel(); watchUntil = nil }
        .fileExporter(isPresented:$exporting, document:document, contentType:.json,
                      defaultFilename:"LiveContainer-checks.json") { result in
            document = nil
            if case .failure = result { status = "measure.error".loc }
        }
        .confirmationDialog("measure.clear".loc, isPresented:$clearing) {
            Button("measure.clear".loc, role:.destructive) {
                watchUntil = nil
                trial.clearMeasurements()
                status = ""
            }
        }
    }
}
#endif

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Initial plain RemotePairing greeting only. Wire format as in idevice
// 7bd551c, remote_pairing/{mod,socket}.rs. No credentials, trust or pairing.
struct LCRPReport: Codable {
    enum Status: String, Codable {
        case answered, unavailable, denied, connectTimeout, silent, closed, invalid, cancelled
    }
    struct Attempt: Codable {
        let path: String
        let status: Status
        let ms: Int
        let version: Int?
    }
    let discovery: String
    let port: UInt16?
    let attempts: [Attempt]
    struct Profiles: Codable {
        let path: String
        let code: Int32
        let expiry: Date?
        let liveExpiry: Date?
        let ms: Int
        struct Component: Codable {
            let name: String
            let seconds: Int64
            // Older history entries have no counters.
            var total: Int? = nil
            var expired: Int? = nil
            var repeated: Int? = nil
            var remaining: Int? = nil
            var earliest: Int64? = nil
            var latest: Int64? = nil
            var templateValid: Bool? = nil
            var exactCopies, matchingEntitlements, commonCertificate: Int?
            var date: Date? { seconds > 0 ? Date(timeIntervalSince1970: Double(seconds)) : nil }
        }
        var components: [Component]? = nil
        var timedOut: Bool { (-108 ... -101).contains(code) }
        var stage: String {
            let stages = ["record","tcp","hello","verify","tunnel","rsd","service","copy","timeout","internal","cancel"]
            guard code < 0 else { return "count" }
            let index = -Int(code) - (timedOut ? 101 : 1)
            return stages.indices.contains(index) ? stages[index] : "internal"
        }
    }
    var profiles: Profiles? = nil
    func authorizedTarget(own: in_addr) -> (path:String, ip:in_addr)? {
        guard discovery == "found", let port, port > 0,
              let a = attempts.first(where: { $0.status == .answered && $0.version != nil }) else { return nil }
        switch a.path {
        case "Wi-Fi": return (a.path,own)
        case "localhost": return (a.path,in_addr(s_addr:inet_addr("127.0.0.1")))
        case "VPN": return (a.path,in_addr(s_addr:inet_addr("10.7.0.1")))
        default: return nil
        }
    }
    static func skipped(_ reason: String) -> Self {
        Self(discovery: reason, port: nil, attempts: [])
    }
}

enum LCRPGreeting {
    typealias Status = LCRPReport.Status
    static let magic = Array("RPPairing".utf8)
    static let request: [UInt8] = {
        let json = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
        let bytes = Array(json.utf8)
        return magic + [UInt8(bytes.count >> 8), UInt8(bytes.count & 255)] + bytes
    }()

    static func version(_ body: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String:Any],
              root["originatedBy"] as? String == "device" else { return nil }
        var node = root
        for key in ["message","plain","_0","response","_1","handshake","_0"] {
            guard let next = node[key] as? [String:Any] else { return nil }
            node = next
        }
        guard let number = node["wireProtocolVersion"] as? NSNumber,
              String(cString:number.objCType) != "c",
              let value = Int(number.stringValue), (1...65535).contains(value) else { return nil }
        return value
    }

    private static func wait(_ fd: Int32, _ events: Int32, _ deadline: TimeInterval) -> Bool {
        while !Task.isCancelled {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            var p = pollfd(fd: fd, events: Int16(events), revents: 0)
            let result = poll(&p, 1, Int32(min(80, max(1, remaining * 1000))))
            if result > 0 { return true }
            if result < 0 && errno != EINTR { break }
        }
        return false
    }

    static func exchange(_ fd: Int32, deadline: TimeInterval) -> (Status, Int?) {
        #if canImport(Darwin)
        var one: Int32 = 1
        guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size)) == 0
        else { return (.unavailable,nil) }
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var sent = 0
        while sent < request.count {
            guard wait(fd, Int32(POLLOUT), deadline) else { return (Task.isCancelled ? .cancelled : .silent,nil) }
            let n = request.withUnsafeBytes { b in
                send(fd,b.baseAddress!.advanced(by:sent),b.count-sent,flags)
            }
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { return (.closed,nil) }
            sent += n
        }
        var data = Data()
        var needed = magic.count + 2
        var header = true
        while true {
            guard wait(fd, Int32(POLLIN), deadline) else { return (Task.isCancelled ? .cancelled : .silent,nil) }
            var buf = [UInt8](repeating:0,count:min(2048,needed-data.count))
            let count = buf.withUnsafeMutableBytes { recv(fd,$0.baseAddress!,$0.count,0) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return (.closed,nil) }
            data.append(contentsOf:buf.prefix(count))
            if data.count < needed { continue }
            if header {
                guard data.starts(with:magic) else { return (.invalid,nil) }
                needed = Int(data[magic.count]) * 256 + Int(data[magic.count+1])
                guard needed > 0 else { return (.invalid,nil) }
                data = Data()
                header = false
            } else {
                guard let v = version(data) else { return (.invalid,nil) }
                return (.answered,v)
            }
        }
    }

    // Only called with this iPhone's local Wi-Fi address, localhost or the
    // configured diagnostic loopback address, on its own advertised port.
    fileprivate static func check(_ ip: in_addr, port: UInt16) -> (Status, Int?) {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return (.unavailable,nil) }
        defer { close(fd) }
        let old = fcntl(fd, F_GETFL, 0)
        guard old >= 0, fcntl(fd, F_SETFL, old | O_NONBLOCK) == 0 else { return (.unavailable,nil) }
        var a = sockaddr_in()
        #if canImport(Darwin)
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr = ip
        a.sin_port = port.bigEndian
        let result = withUnsafePointer(to:&a) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) {
                connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        func failure(_ code:Int32) -> (Status,Int?) {
            (code == EPERM || code == EACCES ? .denied : .unavailable,nil)
        }
        if result < 0 {
            let code = errno
            guard code == EINPROGRESS else { return failure(code) }
            guard wait(fd, Int32(POLLOUT), ProcessInfo.processInfo.systemUptime+1.2)
            else { return (Task.isCancelled ? .cancelled : .connectTimeout,nil) }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd,SOL_SOCKET,SO_ERROR,&error,&length) == 0 else { return (.unavailable,nil) }
            guard error == 0 else { return failure(error) }
        }
        return exchange(fd, deadline:ProcessInfo.processInfo.systemUptime+1.8)
    }
}

enum LCRPOwnService {
    static func wifiAddress() -> in_addr? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let iface = item.pointee
            cursor = iface.ifa_next
            guard let p = iface.ifa_addr, Int32(p.pointee.sa_family) == AF_INET,
                  (iface.ifa_flags & UInt32(IFF_UP)) != 0,
                  String(cString:iface.ifa_name) == "en0" else { continue }
            return p.withMemoryRebound(to:sockaddr_in.self,capacity:1) { $0.pointee.sin_addr }
        }
        return nil
    }

    static func matches(_ addresses: [Data], own: in_addr) -> Bool {
        guard own.s_addr != 0 else { return false }
        return addresses.contains { data in
            var candidate = sockaddr_in()
            let count = MemoryLayout<sockaddr_in>.size
            guard data.count >= count else { return false }
            _ = withUnsafeMutableBytes(of:&candidate) { data.copyBytes(to:$0) }
            return Int32(candidate.sin_family) == AF_INET && candidate.sin_addr.s_addr == own.s_addr
        }
    }

    static func run(own: in_addr, port: UInt16, includeVPN: Bool = true) -> LCRPReport {
        var attempts: [LCRPReport.Attempt] = []
        for (label,ip) in [("Wi-Fi",own),("localhost",in_addr(s_addr:inet_addr("127.0.0.1"))),
                            ("VPN",in_addr(s_addr:inet_addr("10.7.0.1")))] {
            if label == "VPN" && !includeVPN { continue }
            guard !Task.isCancelled, wifiAddress()?.s_addr == own.s_addr else {
                return .skipped("changed")
            }
            let t = ProcessInfo.processInfo.systemUptime
            let (status,version) = LCRPGreeting.check(ip, port:port)
            let ms = Int((ProcessInfo.processInfo.systemUptime-t)*1000)
            attempts.append(.init(path:label,status:status,ms:ms,version:version))
        }
        return .init(discovery:"found",port:port,attempts:attempts)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
// NetService is scheduled on the main run loop. Never use a discovered
// address as a target. Only a match with our own en0 supplies the port.
@MainActor
final class LCRPDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var continuation: CheckedContinuation<UInt16?, Never>?
    private var timer: Task<Void,Never>?
    private var failed = false
    private let own: in_addr
    private static var busy = false
    private init(_ address: in_addr) { own = address; super.init() }

    static func inspect(readProfiles: Bool = false, includeVPN: Bool = true) async -> LCRPReport {
        guard !busy else { return .skipped("busy") }
        guard let address = LCRPOwnService.wifiAddress() else { return .skipped("changed") }
        busy = true
        defer { busy = false }
        let generation = readProfiles ? LCProfileCheck.generation() : nil
        let search = LCRPDiscovery(address)
        let port = await withTaskCancellationHandler(operation: {
            await search.resolve()
        }, onCancel: {
            Task { @MainActor in search.finish(nil) }
        })
        guard !Task.isCancelled, let port else { return .skipped(search.failed ? "browse" : "missing") }
        let work = Task.detached(priority:.utility) {
            var report = LCRPOwnService.run(own:address,port:port,includeVPN:includeVPN)
            if let generation {
                report.profiles = LCProfileCheck.inspect(report, own:address, generation:generation)
            }
            return report
        }
        return await withTaskCancellationHandler(operation:{ await work.value },onCancel:{
            work.cancel()
            if generation != nil { LCProfileCheck.cancel() }
        })
    }

    private func resolve() async -> UInt16? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { c in
            continuation = c
            timer = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 2_700_000_000) } catch { return }
                self?.finish(nil)
            }
            browser.delegate = self
            browser.searchForServices(ofType:"_remotepairing._tcp.",inDomain:"local.")
        }
    }

    private func finish(_ port: UInt16?) {
        guard let c = continuation else { return }
        continuation = nil
        timer?.cancel()
        browser.delegate = nil
        browser.stop()
        for service in services { service.delegate = nil; service.stop() }
        services.removeAll()
        c.resume(returning:port)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String:NSNumber]) {
        failed = true
        finish(nil)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard continuation != nil, services.count < 24 else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout:2)
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let port = UInt16(exactly:sender.port), port > 0,
              LCRPOwnService.matches(sender.addresses ?? [],own:own) else { return }
        finish(port)
    }
}
#endif

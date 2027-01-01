import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main enum RPTests {
    static func frame(_ body:String,magic:String="RPPairing") -> [UInt8] {
        let bytes=Array(body.utf8)
        return Array(magic.utf8) + [UInt8(bytes.count >> 8),UInt8(bytes.count & 255)] + bytes
    }
    static let response = #"{"message":{"plain":{"_0":{"response":{"_1":{"handshake":{"_0":{"wireProtocolVersion":26,"deviceOptions":{}}}}}}}},"originatedBy":"device","sequenceNumber":0}"#
    static func test(_ label:String,_ data:[UInt8], _ expected:LCRPReport.Status, keepOpen:Bool=false, split:Bool=false) {
        var pair:[Int32]=[-1,-1]
        #if canImport(Darwin)
        let kind=SOCK_STREAM
        #else
        let kind=Int32(SOCK_STREAM.rawValue)
        #endif
        precondition(socketpair(AF_UNIX,kind,0,&pair)==0,"socketpair not available")
        let local=pair[0],peer=pair[1]
        defer {close(local);close(peer)}
        let group=DispatchGroup()
        DispatchQueue.global().async(group:group) {
            var buffer=[UInt8](repeating:0,count:LCRPGreeting.request.count)
            let total=buffer.count
            let received=buffer.withUnsafeMutableBytes {recv(peer,$0.baseAddress!,total,Int32(MSG_WAITALL))}
            precondition(received==total && buffer==LCRPGreeting.request)
            if split {
                for byte in data {
                    var byte=byte
                    precondition(send(peer,&byte,1,0)==1)
                    usleep(150)
                }
            } else if !data.isEmpty {
                let written=data.withUnsafeBytes {send(peer,$0.baseAddress!,$0.count,0)}
                precondition(written==data.count)
            }
            if !keepOpen { _ = shutdown(peer,Int32(SHUT_WR)) }
        }
        let result=LCRPGreeting.exchange(local,deadline:ProcessInfo.processInfo.systemUptime+(keepOpen ? 0.12 : 1))
        precondition(result.0==expected,"\(label): \(result.0)")
        if expected == .answered { precondition(result.1==26) }
        group.wait()
        print("PASS",label)
    }
    static func main() throws {
        let wire=LCRPGreeting.request
        precondition(wire.starts(with:"RPPairing".utf8) && Int(wire[9])*256+Int(wire[10])==wire.count-11)
        let object=try JSONSerialization.jsonObject(with:Data(wire.dropFirst(11))) as! [String:Any]
        precondition(object["originatedBy"] as? String=="host" && object["sequenceNumber"] as? Int==0)
        var node=object
        for k in ["message","plain","_0","request","_0","handshake","_0"] {node=node[k] as! [String:Any]}
        precondition(node["wireProtocolVersion"] as? Int==19)
        precondition((node["hostOptions"] as? [String:Bool]) == ["attemptPairVerify":true])
        print("PASS outgoing greeting")
        test("device response",frame(response),.answered)
        test("one byte at a time",frame(response),.answered,split:true)
        test("TCP accepted, no answer",[],.silent,keepOpen:true)
        test("peer closes",[],.closed)
        test("partial header",Array(frame(response).prefix(7)),.closed)
        test("truncated payload",Array(frame(response).dropLast()),.closed)
        test("payload stalls",Array(frame(response).dropLast()),.silent,keepOpen:true)
        test("echo of our request",wire,.invalid)
        test("other service",frame(response,magic:"not-an-rp"),.invalid)
        test("zero length",frame(""),.invalid)
        test("malformed JSON",frame("{"),.invalid)
        test("unrelated response",frame("{}"),.invalid)
        test("missing version",frame(response.replacingOccurrences(of:"wireProtocolVersion",with:"other")),.invalid)
        test("boolean version",frame(response.replacingOccurrences(of:"26",with:"true")),.invalid)
        test("negative version",frame(response.replacingOccurrences(of:"26",with:"-1")),.invalid)
        let own=in_addr(s_addr:inet_addr("192.0.2.1"))
        var entry=sockaddr_in()
        entry.sin_family=sa_family_t(AF_INET)
        entry.sin_addr=own
        let match=withUnsafeBytes(of:entry){Data($0)}
        entry.sin_addr=in_addr(s_addr:inet_addr("192.0.2.2"))
        let other=withUnsafeBytes(of:entry){Data($0)}
        precondition(!LCRPOwnService.matches([other,Data()],own:own))
        precondition(LCRPOwnService.matches([other,match],own:own))
        print("PASS exclude other devices and accept only local IPv4")
    }
}

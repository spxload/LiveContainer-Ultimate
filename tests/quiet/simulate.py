"""Linux. Keep real guest logic, adapter, engine and patched connection binding."""
import sys,subprocess,tempfile
from pathlib import Path
d=Path(__file__).parent
src=Path(sys.argv[1])
q=src/'SideStore/Core'
def file(name):
 return (q/name).read_text()
def subst(s,a,b):
 assert s.count(a)==1,a
 return s.replace(a,b)
guest=file("QuietGuest.swift")
guest=guest[guest.index('@MainActor'):guest.rindex('#endif')].replace('@objc(LCQuietGuest) ','').replace('@objc(runRoute:port:host:write:deadline:reply:)','')
guest=guest.replace('Bundle.Info','GuestBundle.Info').replace('Bundle(url:', 'GuestBundle(url:')
guest=guest[:guest.index('        var addresses:')]+'''        guard route=="Wi-Fi" else { return nil }
        return "192.0.2.13"
    }
'''+guest[guest.index('    static func run('):]
api=(src/'Dependencies/minimuxer/Sources/MinimuxerApi.swift').read_text()
api=api[api.index('public enum DeviceConnectionMode'):api.index('public struct ConnectionConfigBinding')]+api[api.index('public struct ConnectionConfigBinding'):].split('\n}',1)[0]+'\n}'
device=file("QuietDevice.swift")
device=device[device.index('@MainActor'):device.index('    static func targets()')]+'''    static func targets() throws -> [QuietRenewal.Target] {
        Phone.installed.map{ QuietRenewal.Target(embedded:$0,signer:Data([1]),signerExpiry:.distantFuture) }
    }
'''+device[device.index('    func device()'):device.rindex('#endif')]
core=file("QuietRenewal.swift").replace('import SideSign','')
adapter=(d/'AdapterStandins.swift').read_text().split('@main struct AdapterTests')[0]
adapter=subst(adapter,'throws->[ALTAppID]{[]}', 'throws->[ALTAppID]{Phone.ids.map{ALTAppID(bundleIdentifier:$0)}}')
adapter=subst(adapter,'throw QuietRenewal.Failure.app','return Phone.fresh.first{$0.bundleIdentifier==key.bundleIdentifier}!')
adapter=subst(adapter,'throws->[Data]{[]}', 'throws->[Data]{Phone.installed.map{$0.data}}')
adapter=subst(adapter,'throws->String{"phone"}','throws->String{Phone.mode=="mismatch" ? "foreign":"phone"}')
adapter=subst(adapter,'fatalError("unexpected write")','''let profile=Phone.fresh.first{$0.data==profile}!
        Phone.events.append(profile.bundleIdentifier)
        if Phone.mode != "stale" {Phone.installed[Phone.ids.firstIndex(of:profile.bundleIdentifier)!]=profile}''')
models=(d/'Standins.swift').read_text().replace('self.init("fake",2)','self=(Phone.installed+Phone.fresh).first{$0.data==data}!')
models=subst(models,'Date(timeIntervalSince1970:1800000000)','Date()')
with tempfile.TemporaryDirectory() as t:
 p=Path(t)/'fixture.swift'
 p.write_text('import Foundation\n'+'\n'.join([models,adapter,api,device,core,guest,(d/'GuestSimulation.swift').read_text()]))
 binary=p.with_suffix('')
 subprocess.run(['swiftc','-swift-version','5','-parse-as-library',str(p),'-o',str(binary)],check=True)
 for mode in 'session dry stale noExtension wrongHost manual notLab late cancel noRecord noGrant invalidPort reset remote mismatch'.split():
    subprocess.run([binary,mode],check=True)

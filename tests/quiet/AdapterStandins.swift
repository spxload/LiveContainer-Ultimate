import Foundation
extension Bundle {
    enum Info {static var activeBundle:Bundle{Bundle.main}}
}
enum UIBackgroundFetchResult {case failed,noData,newData}
struct UIApplication {
    static var shared=Self()
    enum State {case background,active}
    var applicationState:State = .background
    var isProtectedDataAvailable=true
    static let backgroundFetchIntervalNever:TimeInterval=Double.greatestFiniteMagnitude
    func setMinimumBackgroundFetchInterval(_ x:TimeInterval){}
}
extension UserDefaults {
    var isBackgroundRefreshEnabled:Bool {true}
}
struct TestManager {
    static var shared=Self()
    func getSigningCertificate(at:URL)->Cert?{Cert()}
    var hasStoredXcodeToken=true
    var isActivelyManagingAnyApp=false
    var isStarted=true
    var deviceUDID:String?="phone"
    func getAuthenticatedTeam()async throws -> Team {Team()}
}
typealias DatabaseManager=TestManager
typealias AppManager=TestManager
typealias Keychain=TestManager
typealias AuthManager=TestManager
typealias CertificateManager=TestManager
struct Team {let identifier="T"}
struct ALTAppID {let bundleIdentifier:String}
struct DeveloperPortalProxy {
    static let shared=Self()
    static let currentDeviceType="phone"
    func fetchAppIDs(team:Team)async throws->[ALTAppID]{[]}
    func downloadProvisioningProfile(for key:ALTAppID,deviceType:String,team:Team)async throws->ALTProvisioningProfile {throw QuietRenewal.Failure.app}
}
struct Mux {
    enum Mode {case localVPN, remoteServer}
    var core:Self{self}
    var isPairingFileLoaded=true
    var mode:Mode = .localVPN
    func getConnectionMode()async-> Mode{mode}
    func isReady(withNetworkCheck:Bool,withDDIMountCheck:Bool)async ->Result<Bool,Error>{.success(true)}
    func fetchUDID()async throws->String{"phone"}
    func readInstalledProfiles()async throws->[Data]{[]}
    func installProvisioningProfile(profile:Data)async throws{fatalError("unexpected write")}
}
var minimuxer=Mux()
@main struct AdapterTests {
    @MainActor static func main()async throws {
        let store=UserDefaults.standard
        store.removeObject(forKey:QuietBackground.retryKey)
        store.set(false,forKey:QuietBackground.enabledKey)
        var count=0
        QuietBackground.begin { _ in count+=1 }
        precondition(count==1)
        print("PASS disabled completion")
        store.set(true,forKey:QuietBackground.enabledKey)
        QuietBackground.begin { _ in count+=1 }
        QuietBackground.begin { _ in count+=1 }
        precondition(count==2)
        try await Task.sleep(nanoseconds:120_000_000)
        precondition(count==3)
        print("PASS duplicate background requests finish once each")
        let input=QuietDevice(permitted:{true})
        let device=try await input.device()
        precondition(device=="phone")
        minimuxer.mode = .remoteServer
        do { _=try await input.device();fatalError() }catch{}
        print("PASS remote connection blocked")
        minimuxer.mode = .localVPN
        Keychain.shared.deviceUDID="different"
        do {_=try await input.device();fatalError()}catch{}
        print("PASS wrong device blocked")
        store.set(false,forKey:QuietBackground.enabledKey)
        store.set(true,forKey:QuietBackground.writeKey)
        QuietBackground.configure()
        precondition(!store.bool(forKey:QuietBackground.writeKey))
        print("PASS disabling also clears install opt-in")
    }
}

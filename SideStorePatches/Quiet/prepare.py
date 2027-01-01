"""Apply once to an isolated build copy after the upstream Ultimate patches."""
from pathlib import Path
import sys, shutil

root = Path(sys.argv[1]).resolve()
here = Path(__file__).resolve().parent
mux = root/'Dependencies/minimuxer'
def edit(file, old, new):
    s = file.read_text()
    if s.count(old) != 1:
        raise ValueError(f'Unexpected source in {file.name}: {old[:54]}')
    file.write_text(s.replace(old,new))

gateway = mux/'DeviceGateway/DeviceGatewayAPI.swift'
api = mux/'Sources/MinimuxerApi.swift'
signature = '    func installProvisioningProfile(profile: Data) async throws'
for source in [gateway,api]:
    edit(source,signature,'    func readInstalledProfiles() async throws -> [Data]\n'+signature)
ext = 'public extension DeviceGatewayAPI {'
edit(gateway, ext, ext+'''
    func readInstalledProfiles() async throws -> [Data] {
        throw DeviceGatewayError(.unsupportedOperation)
    }
''')
edit(mux/'Sources/MinimuxerImpl.swift', signature, '''    func readInstalledProfiles() async throws -> [Data] {
        try await self.gateway.readInstalledProfiles()
    }

'''+signature)
start = '    private func syncDumpProfiles(docsPath: String) throws -> String {'
edit(mux/'DeviceGateway/idevice/IdeviceGateway.swift',start,'''    // Read back through the same authenticated service. Never export profiles to Documents.
    public func readInstalledProfiles() async throws -> [Data] {
        try await withFFIDispatch {
            try self.verifyInitialized()
            return try self.performWithEitherService(
                connectRP: misagent_connect_rsd, connectLockdown: misagent_connect,
                cleanup: misagent_client_free, serviceName: "misagent"
            ) { client -> [Data] in
                var pointers: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
                var lengths: UnsafeMutablePointer<Int>?
                var count = 0
                if let error = misagent_copy_all(client, &pointers, &lengths, &count) {
                    idevice_error_free(error)
                    throw IdeviceGatewayError(.serviceError, reason:"Readback failed")
                }
                defer {
                    if let pointers, let lengths { misagent_free_profiles(pointers, lengths, count) }
                }
                if count == 0 { return [] }
                guard (1...1024).contains(count), let pointers, let lengths else {
                    throw IdeviceGatewayError(.serviceError, reason:"Invalid profile list")
                }
                var total = 0
                return try (0..<count).map { index in
                    let size = lengths[index]
                    guard let bytes = pointers[index], (1...2097152).contains(size),
                          total + size <= 16777216 else {
                        throw IdeviceGatewayError(.serviceError, reason:"Invalid profile record")
                    }
                    total += size
                    return Data(bytes:bytes,count:size)
                }
            }
        }
    }

'''+start)
app = root/'AltStore/AppDelegate.swift'
edit(app, '        self.prepareForBackgroundFetch()', '''        #if os(iOS) && !targetEnvironment(macCatalyst)
        if QuietBackground.enabled {
            QuietBackground.configure()
        } else {
            self.prepareForBackgroundFetch()
        }
        #else
        self.prepareForBackgroundFetch()
        #endif''')
anchor = 'performFetchWithCompletionHandler backgroundFetchCompletionHandler: @escaping (UIBackgroundFetchResult) -> Void)\n    {'
edit(app,anchor,anchor+'''
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if QuietBackground.enabled && UserDefaults.standard.isBackgroundRefreshEnabled {
            QuietBackground.begin(backgroundFetchCompletionHandler)
            return
        }
        #endif''')
edit(app, '                if isFirstLaunch\n', '                if isFirstLaunch && !AuthManager.shared.hasStoredXcodeToken && !AuthManager.shared.isAuthenticated\n')
edit(root/'SideStore/AppBootManager.swift','        async let jitCheck: Void = {','''        async let jitCheck: Void = {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if await MainActor.run(body: { QuietBackground.enabled && UIApplication.shared.applicationState == .background }) {
                return
            }
            #endif''')
view = root/'SideStore/Views/Settings/Diagnostics/ExperimentalFeaturesView.swift'
edit(view,'    var body: some View {','''    #if os(iOS) && !targetEnvironment(macCatalyst)
    @AppStorage("lab.quiet.enabled") private var quietEnabled = false
    @AppStorage("lab.quiet.install") private var quietWrite = false
    @AppStorage("lab.quiet.last") private var quietLast = ""
    #endif

    var body: some View {''')
anchor = '                // Section 1: STANDALONE FEATURES'
edit(view,anchor,'''                #if os(iOS) && !targetEnvironment(macCatalyst)
                VStack(alignment:.leading,spacing:8) {
                    let ru = Locale.preferredLanguages.first?.hasPrefix("ru") == true
                    toggleRow(title:ru ? "Тихая проверка профилей" : "Quiet profile checks", isOn:$quietEnabled)
                        .onChange(of:quietEnabled) { _ in QuietBackground.configure() }
                    if quietEnabled {
                        Text(ru ? "При включённом фоновом обновлении проверяет только это приложение и его расширения вместо обновления всех приложений. Расписание выбирает iOS." : "When background refresh is enabled, check only this app and its extensions instead of refreshing all apps. iOS chooses the schedule.")
                            .font(.caption).foregroundColor(.secondary)
                        toggleRow(title:ru ? "Разрешить замену профилей за 4 дня до окончания" : "Allow profile replacement within 4 days of expiry", isOn:$quietWrite)
                        if !quietLast.isEmpty { Text(quietLast).font(.caption.monospaced()) }
                    }
                }
                .padding(.horizontal,16)
                .background(Color.settingsRowBackground).cornerRadius(14)
                #endif
'''+anchor)
for file in here.glob('*.swift'):
    shutil.copy2(file,root/'SideStore/Core'/file.name)

# A dedicated extension launch must not enter the ordinary first-launch,
# reminder, JIT, pairing prompt, migration, or automatic retry pipeline.
anchor='        // navigation bar buttons spacing is too much (so hack it to use minimal spacing)'
edit(app,anchor,'''        #if os(iOS) && !targetEnvironment(macCatalyst)
        if QuietGuest.launched {
            UserDefaults.registerDefaults()
            SideSignConfigManager.shared.applyConfigToDeveloperPortal()
            SecureValueTransformer.register()
            return true
        }
        #endif
'''+anchor)
for signature in ['applicationDidEnterBackground(_ application: UIApplication)',
                  'applicationWillEnterForeground(_ application: UIApplication)',
                  'applicationDidBecomeActive(_ application: UIApplication)']:
    start='    func '+signature+'\n    {'
    edit(app,start,start+'''
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if QuietGuest.launched { return }
        #endif''')

# Scope route selection to the dedicated guest binding. Binding precedes
# pairing load, so wait for RP instead of probing a default port on startup.
edit(api,'    public let getOverrideTunnelPeerIp: @Sendable () -> String',
     '    public var verifiedSelfRoute = false\n    public let getOverrideTunnelPeerIp: @Sendable () -> String')
manager=mux/'Sources/Services/DeviceConnectionManager.swift'
anchor='        // pick all candidate peer ips'
edit(manager,anchor,'''        if connectionConfigCache?.verifiedSelfRoute == true {
            // A real TUN must still exist. Availability of its gateway is
            // unrelated to a verified local path on en0 or localhost.
            return (Self.resolveCandidateTunnels(from: interfaces).first, nil, false)
        }
'''+anchor)
edit(manager,'                isOverridePeerIpReachable = await tcpProbe(overridePeerIp)','''                if connectionConfigCache?.verifiedSelfRoute == true && gateway.pairingFileType != .rppairing {
                    isOverridePeerIpReachable = false
                } else {
                    isOverridePeerIpReachable = await tcpProbe(overridePeerIp)
                }''')
scene=root/'AltStore/SceneDelegate.swift'
for signature in ['scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions)',
                  'sceneWillEnterForeground(_ scene: UIScene)', 'sceneDidBecomeActive(_ scene: UIScene)',
                  'sceneDidEnterBackground(_ scene: UIScene)', 'scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>)']:
    anchor='    func '+signature+'\n    {'
    edit(scene,anchor,anchor+'''
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if QuietGuest.launched { return }
        #endif''')

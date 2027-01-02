@main enum ConditionTests {
    @MainActor static func main() async throws {
        let trial = LCQuietTrial.shared
        trial.register()
        trial.setEnabled(true)
        trial.setReadProfiles(true)
        trial.setGuest(true)
        trial.setWrite(true)
        Fixture.success = true
        let ran = await trial.measure(.clashMi)
        let control = trial.measurements.samples[0]
        precondition(ran && control.read?.code == 2 && control.condition == .clashMi)
        precondition(control.host?.localUDP == true && control.host?.localTCP == true)
        precondition(control.ddi == .noRoute && control.profileStage == "count")
        precondition(control.udp?.peer == .expected && control.networkChanged == false)
        precondition(LCQuietIPC.calls.isEmpty && trial.plan.history.isEmpty)
        precondition(!trial.emEnabled && control.emProxy == nil && EMFixture.starts == 0)
        trial.setEM(true)
        Fixture.success = false
        let silent = await trial.measure(.speedDual)
        let failure = trial.measurements.samples[0]
        precondition(failure.emProxy?.state == .sent && failure.emProxy?.tcp == 2)
        precondition(EMFixture.starts == 1 && EMFixture.stops == 1)
        precondition(silent && failure.read == nil && failure.attempts.first?.status == .silent)
        print("PASS separate echo, greeting and profile outcomes, no renewal during manual checks")
        Fixture.network = false
        _ = await trial.measure(.noVPN)
        precondition(trial.measurements.samples.first?.attempts.map(\.path) == ["localhost"])
        precondition(trial.measurements.samples.first?.udp == nil)
        precondition(EMFixture.starts == 1)
        Fixture.network = true
        EMFixture.status = 1
        Fixture.delay = true
        let scan = Task { @MainActor in await trial.measure(.stash, returned:true) }
        try await Task.sleep(nanoseconds:30_000_000)
        let overlapping = await trial.measure(.clashMi)
        let short = await LCQuietTrial.inspectManually()
        precondition(!overlapping && short.discovery == "busy")
        Fixture.network = false
        let done = await scan.value
        let changed = trial.measurements.samples[0]
        precondition(done && changed.networkChanged == true && changed.condition == .unspecified)
        precondition(changed.attempts.isEmpty)
        precondition(changed.emProxy?.state == .busy && EMFixture.stops == 1)
        EMFixture.status = 0
        print("PASS no VPN, changed network, no guessed VPN name, no overlapping checks")
        Fixture.network = true
        let stopped = Task { @MainActor in await trial.measure(.stash) }
        try await Task.sleep(nanoseconds:30_000_000)
        stopped.cancel()
        let cancelled = await stopped.value
        precondition(EMFixture.starts == 3 && EMFixture.stops == 2)
        print("PASS opt-in, busy port, no tunnel, cleanup on cancellation")
        precondition(!cancelled && trial.measurements.samples.count == 4 && !trial.checking)
        Fixture.delay = false
        Fixture.success = true
        trial.setReadProfiles(false)
        _ = await trial.measure(.wireGuard)
        precondition(trial.measurements.samples.first?.read == nil)
        precondition(LCQuietIPC.calls.isEmpty)
        trial.setReadProfiles(true)
        trial.setGuest(true)
        let wake = BGTaskScheduler.shared.wake()
        try await Task.sleep(nanoseconds:80_000_000)
        let bg = trial.measurements.samples[0]
        precondition(wake.completions == [true] && bg.trigger == .background)
        precondition(bg.sideStore == "wouldRenew" && bg.condition == .unspecified)
        let restored = try JSONDecoder().decode(LCConditionLog.self,from:Fixture.defaults.data(forKey:"LCQuietConditions.v1")!)
        precondition(restored.samples.count == 6)
        UIApplication.shared.applicationState = .active
        Fixture.viaVPN = true
        _ = await trial.measure(.stashChain)
        let vpn = trial.measurements.samples[0]
        precondition(vpn.ddi == .mounted && vpn.read?.path == "VPN" && vpn.ddiMs != nil)
        trial.setReadProfiles(false)
        _ = await trial.measure(.stashChain)
        precondition(trial.measurements.samples.first?.ddi == .disabled)
        precondition(trial.measurements.samples.first?.profileStage == "disabled")
        print("PASS DDI query gated on VPN answer, application state and read consent")
        trial.clearMeasurements()
        precondition(trial.measurements.samples.isEmpty && Fixture.defaults.data(forKey:"LCQuietConditions.v1") == nil)
        print("PASS cancellation, read opt-out, background receipt, persistence, clearing")

        var snapshot = LCNetworkSample()
        snapshot.known = true
        snapshot.add("en0",0xc0a80135)
        snapshot.add("utun4",0xc6130001)
        snapshot.add("utun5",0x0a07000a)
        precondition(snapshot.ready && snapshot.tunnels == [.benchmarkRange,.loopbackRange])
        var entry = LCConditionReport(.manual,.speedDual,network:snapshot,read:true,guest:false,renewal:false)
        entry.tcp = .init(true,"192.168.1.53","secret")
        var rp = LCRPReport(discovery:"secret",port:62027,attempts:[.init(path:"secret",status:.silent,ms:1,version:nil)])
        rp.profiles = .init(path:"VPN",code:19,expiry:nil,liveExpiry:nil,ms:344,
                            components:[.init(name:"secret",seconds:-1,total:4,expired:1,repeated:1,remaining:2)])
        entry.finish("secret",ms:2,rp:rp,guest:"secret")
        var log = LCConditionLog()
        for _ in 0..<25 { log.append(entry) }
        let bytes = try log.export()
        let text = String(decoding:bytes, as:UTF8.self)
        for privateValue in ["secret","192.168.1.53","utun","en0","3232235829"] {
            precondition(!text.contains(privateValue))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(LCConditionLog.self,from:bytes)
        precondition(report.samples.count == 24 && report.samples[0].read?.components?[0].remaining == 2)
        precondition(report.samples[0].tcp?.peer == .different && report.samples[0].attempts.isEmpty)
        print("PASS capped JSON, redaction, peer mismatch and ambiguous profile counts")
    }
}

@main enum WakeTests {
    @MainActor static func main() async {
        let test=LCQuietTrial.shared, os=BGTaskScheduler.shared
        func wait() async {try? await Task.sleep(nanoseconds:40_000_000)}
        test.register()
        test.activated()
        precondition(os.requests.isEmpty && !test.enabled)
        test.setEnabled(true)
        await wait()
        let first=os.requests.first!
        test.activated()
        await wait()
        precondition(os.requests.first === first)
        print("PASS opt-in, rewritten identifier and no schedule drift")
        let mode=CommandLine.arguments[1]
        Fixture.ext=mode != "noExtension"
        Fixture.network=mode != "network"
        Fixture.pair=mode != "noPair"
        Fixture.delay=["expired","stopped","duplicate"].contains(mode)
        Fixture.echo=mode != "noEcho"
        UIApplication.shared.isProtectedDataAvailable=mode != "locked"
        test.setEM(true)
        let t=os.wake()
        await wait()
        if mode=="expired" { t.expirationHandler?() }
        if mode=="stopped" { test.setEnabled(false) }
        if mode=="duplicate" {
            let extra=os.wake()
            await wait()
            precondition(extra.completions==[true])
            try? await Task.sleep(nanoseconds:550_000_000)
        }
        await wait()
        if mode=="stopped" {
            precondition(os.requests.isEmpty && test.plan.history.isEmpty && t.completions == [false])
        } else {
            precondition(os.requests.count==1 && t.completions == [mode != "expired"])
            precondition(test.plan.backgroundCount==1)
            precondition(test.plan.history.first?.state == (mode=="duplicate" ? "echo":mode))
        }
        let runs = ["locked","noExtension","noPair","network"].contains(mode) ? 0 : 1
        precondition(EMFixture.starts == runs && EMFixture.stops == runs)
        if mode == "echo" {
            precondition(test.measurements.samples.first?.emProxy?.sessions == 1)
            precondition(test.plan.history.first?.rp?.attempts.first?.status == .silent)
            let copy = try! JSONDecoder().decode(LCQuietPolicy.Plan.self,from:JSONEncoder().encode(test.plan))
            precondition(copy.history.first?.rp?.port == 62027)
            print("PASS echo success and RP timeout stored independently")
        }
        print("PASS mock wake:",mode)
    }
}

@main enum GuestWake {
    @MainActor static func main() async {
        let mode=CommandLine.arguments[1]
        Fixture.lab=mode != "noLab"
        Fixture.success=mode != "silent"
        Fixture.days=mode=="early" ? 6 : mode=="expiredDate" ? -1 : 2
        Fixture.code=mode=="noService" ? -108 : 2
        Fixture.hold=["interrupt","revoke"].contains(mode)
        if mode=="foreground" {UIApplication.shared.applicationState = .active}
        let trial=LCQuietTrial.shared
        trial.register()
        trial.setEnabled(true)
        trial.setReadProfiles(mode != "noRead")
        trial.setGuest(mode != "noGuest")
        trial.setWrite(mode != "noWrite")
        let task=BGTaskScheduler.shared.wake()
        try? await Task.sleep(nanoseconds:60_000_000)
        if mode=="interrupt" { task.expirationHandler?() }
        if mode=="revoke" { trial.setReadProfiles(false);precondition(!trial.allowWrite && !trial.guestEnabled) }
        try? await Task.sleep(nanoseconds:50_000_000)
        let expected:[Bool] = ["session","interrupt","revoke"].contains(mode) ? [true] :
            ["noWrite","early"].contains(mode) ? [false] : []
        precondition(LCQuietIPC.calls==expected && task.completions.count==1 && LCQuietIPC.saved==nil,mode)
        if mode=="session" {precondition(trial.plan.history.first?.transport?.contains("guest.verified")==true)}
        trial.setEnabled(false)
        precondition(!trial.allowWrite && !trial.guestEnabled)
        print("PASS integrated",mode)
    }
}

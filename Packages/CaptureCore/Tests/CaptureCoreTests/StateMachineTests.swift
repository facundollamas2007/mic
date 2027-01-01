import Testing

@testable import CaptureCore

@Suite struct StateMachineTests {
  private func recording() -> CaptureStateMachine {
    var machine = CaptureStateMachine()
    _ = machine.handle(.start)
    _ = machine.handle(.engineStarted)
    _ = machine.handle(.inputReceived)
    return machine
  }

  @Test func onlyRealAudioCountsAsRecording() {
    var machine = CaptureStateMachine()
    #expect(machine.handle(.start) == [.armSilenceNotice, .startEngine])
    #expect(machine.handle(.engineStarted) == [])
    #expect(machine.phase == .starting)
    _ = machine.handle(.inputReceived)
    #expect(machine.phase == .recording)
  }

  @Test func callInterruptsAndRecordingResumes() {
    var machine = recording()
    let effects = machine.handle(.interruptionBegan)
    #expect(effects == [.openGap(.interruption), .stopEngine, .scheduleRetry(seconds: 60)])
    #expect(machine.handle(.inputReceived) == [], "late buffers are not a recovery")
    #expect(machine.phase == .recovering(.interruption))
    #expect(machine.handle(.interruptionEnded) == [.cancelRetry, .startEngine])
    _ = machine.handle(.engineStarted)
    #expect(machine.handle(.inputReceived) == [.cancelRetry, .closeGap])
    #expect(machine.phase == .recording)
  }

  @Test func recoversWhenTheEndOfTheInterruptionNeverArrives() {
    var machine = recording()
    _ = machine.handle(.interruptionBegan)
    #expect(machine.handle(.retryDue) == [.cancelRetry, .startEngine])
    #expect(machine.handle(.engineFailed) == [.openGap(.interruption), .scheduleRetry(seconds: 2)])
    #expect(
      machine.handle(.engineFailed) == [.openGap(.interruption), .scheduleRetry(seconds: 5)], "a call never alerts")
    #expect(machine.handle(.becameActive) == [.cancelRetry, .startEngine])
  }

  @Test func deadInputIsRepairedOnceThenBacksOffAndAlertsOnce() {
    var machine = recording()
    #expect(machine.handle(.inputLost(.silentInput)) == [.openGap(.silentInput), .stopEngine, .startEngine])
    var delays: [Double] = []
    var alerts = 0
    for _ in 0..<7 {
      _ = machine.handle(.engineStarted)
      for effect in machine.handle(.inputLost(.silentInput)) {
        if case .scheduleRetry(let seconds) = effect { delays.append(seconds) }
        if case .alert = effect { alerts += 1 }
      }
    }
    #expect(delays == [2, 5, 15, 30, 60, 60, 60])
    #expect(alerts == 1)
  }

  @Test func aReportFromBeforeTheMicrophoneCameBackIsIgnored() {
    // Recording was lost for nine hours because this closed a microphone that had just resumed in the background.
    var machine = recording()
    _ = machine.handle(.interruptionBegan)
    _ = machine.handle(.interruptionEnded)
    _ = machine.handle(.engineStarted)
    #expect(machine.handle(.inputStalled(engineAge: 0.1, canReopen: false)) == [])
    #expect(machine.handle(.inputReceived) == [.cancelRetry, .closeGap])
  }

  @Test func inTheBackgroundASilentMicrophoneIsNotClosedAtOnce() {
    var machine = recording()
    let stalled = CaptureEvent.inputStalled(engineAge: 60, canReopen: false)
    #expect(machine.handle(stalled) == [.openGap(.stalledInput), .nudgeEngine, .scheduleRetry(seconds: 10)])
    #expect(machine.handle(stalled) == [])
    var recovered = machine
    #expect(recovered.handle(.inputReceived) == [.cancelRetry, .closeGap])
    #expect(recovered.phase == .recording)
    // As a last resort, and at once if the app is opened.
    #expect(machine.handle(.retryDue) == [.cancelRetry, .stopEngine, .startEngine])
    #expect(machine.handle(.engineFailed) == [.openGap(.stalledInput), .scheduleRetry(seconds: 2)])
  }

  @Test func onScreenASilentMicrophoneIsReopened() {
    var machine = recording()
    #expect(
      machine.handle(.inputStalled(engineAge: 60, canReopen: true))
        == [.openGap(.stalledInput), .stopEngine, .startEngine])
  }

  @Test func pauseIsNeverUndoneAutomatically() {
    var machine = recording()
    #expect(machine.handle(.pause) == [.cancelRetry, .stopEngine, .closeGap, .disarmSilenceNotice])
    for event: CaptureEvent in [
      .interruptionEnded, .becameActive, .retryDue, .configurationChanged, .mediaServicesReset, .inputReceived,
      .inputLost(.stalledInput), .engineFailed, .interruptionBegan, .inputStalled(engineAge: 60, canReopen: false),
    ] {
      #expect(machine.handle(event) == [])
      #expect(machine.phase == .paused)
    }
    #expect(machine.handle(.engineStarted) == [.stopEngine], "a start that finishes late is cancelled")
    #expect(machine.handle(.start) == [.armSilenceNotice, .startEngine])
  }

  @Test func routeChangeRestartsWithoutReportingLoss() {
    var machine = recording()
    #expect(machine.handle(.configurationChanged) == [.restartEngine])
    #expect(machine.phase == .recording)
    _ = machine.handle(.engineStarted)
    #expect(machine.handle(.inputLost(.stalledInput)) == [.openGap(.stalledInput), .stopEngine, .startEngine])
  }

  @Test func routeChangeThatCannotRestartOpensAGap() {
    var machine = recording()
    _ = machine.handle(.configurationChanged)
    #expect(machine.handle(.engineFailed) == [.openGap(.engineFailure), .scheduleRetry(seconds: 2)])
  }
}

@Suite struct SignalMonitorTests {
  @Test func reportsOnlyChanges() {
    var monitor = SignalMonitor(now: 0)
    #expect(monitor.received(seconds: 0.1, isDigitalSilence: false, now: 0.1) == .healthy)
    #expect(monitor.received(seconds: 0.1, isDigitalSilence: false, now: 0.2) == nil)
  }

  @Test func exactZerosAreADeadMicrophone() {
    var monitor = SignalMonitor(now: 0)
    #expect(monitor.received(seconds: 1.5, isDigitalSilence: true, now: 1.5) == nil)
    #expect(monitor.received(seconds: 1.5, isDigitalSilence: true, now: 3) == .lost(.silentInput))
    #expect(monitor.received(seconds: 0.1, isDigitalSilence: false, now: 3.1) == .healthy)
  }

  @Test func missingBuffersAreAStall() {
    var monitor = SignalMonitor(now: 0)
    _ = monitor.received(seconds: 0.1, isDigitalSilence: false, now: 1)
    #expect(monitor.tick(now: 3.9) == nil)
    #expect(monitor.tick(now: 4) == .lost(.stalledInput))
    #expect(monitor.tick(now: 5) == nil)
  }
}

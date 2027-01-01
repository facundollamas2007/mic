import AVFAudio
import CallKit
import CaptureCore
import OSLog
import Observation
import UIKit

/// Runs the recorder: feeds events to `CaptureStateMachine` and carries out the effects it returns.
@MainActor
@Observable
final class CaptureController {
  static let shared = CaptureController()

  private(set) var phase: CapturePhase = .stopped
  private(set) var today: CaptureReport?
  private(set) var problem: String?
  private(set) var noticesAllowed = true

  static let audioRetention: TimeInterval = 7 * 86_400
  private static let journalRetention: TimeInterval = 30 * 86_400
  private static let checkInterval: Duration = .seconds(3)
  private static let heartbeatInterval: TimeInterval = 60
  private static let cleanupInterval: TimeInterval = 3600

  @ObservationIgnored private var machine = CaptureStateMachine()
  @ObservationIgnored private let microphone = MicrophoneEngine()
  @ObservationIgnored private let notices = CaptureNotices()
  @ObservationIgnored private var storage: Storage?
  @ObservationIgnored private var hasLaunched = false
  @ObservationIgnored private var verification: Task<Void, Never>?
  @ObservationIgnored private var extraTime = UIBackgroundTaskIdentifier.invalid
  @ObservationIgnored private var engineStartedAt: TimeInterval = 0
  @ObservationIgnored private var lastPower = ProcessPower.current()
  @ObservationIgnored private var consumer: Task<Void, Never>?
  @ObservationIgnored private var journalWrites: Task<Void, Never>?
  @ObservationIgnored private var retry: Task<Void, Never>?
  @ObservationIgnored private var checks: Task<Void, Never>?
  @ObservationIgnored private var sessionObservers: [NotificationCenter.ObservationToken] = []
  @ObservationIgnored private let log = Logger(subsystem: "com.facundollamas.mic", category: "capture")

  private struct Storage {
    let store: SegmentStore
    let journal: CaptureJournal
    let pipeline: CapturePipeline
  }

  var store: SegmentStore? { storage?.store }

  private init() {
    UIDevice.current.isBatteryMonitoringEnabled = true
    observeSystem()
  }

  // MARK: - Commands

  /// Opens the storage and resumes recording if the previous run ended without being asked to.
  func launch() async {
    guard !hasLaunched, let storage = openStorage() else { return }
    hasLaunched = true
    do {
      if try await storage.journal.recoverFromTermination() { await start() }
    } catch { fail("No se pudo actualizar el registro de la grabación.", error) }
    await deleteExpired()
    await refresh()
  }

  private func makePipeline(for store: SegmentStore) -> CapturePipeline {
    do { return CapturePipeline(store: store, detector: try SileroVoiceDetector()) } catch {
      log.error("Voice detector unavailable, keeping all audio: \((error as NSError).code)")
      return CapturePipeline(store: store, detector: nil)
    }
  }

  private func openStorage() -> Storage? {
    if let storage { return storage }
    do {
      let folder = URL.applicationSupportDirectory.appending(path: "Capture")
      let store = try SegmentStore(directory: folder, wrapper: MasterKeyWrapper(master: try KeyVault.masterKey()))
      let journal = try CaptureJournal(url: folder.appending(path: "journal.jsonl"))
      storage = Storage(store: store, journal: journal, pipeline: makePipeline(for: store))
    } catch { fail("No se pudo abrir el almacenamiento de grabaciones.", error) }
    return storage
  }

  func start() async {
    await launch()
    guard storage != nil else { return }
    guard await AVAudioApplication.requestRecordPermission() else {
      problem = "La aplicación no tiene permiso para usar el micrófono. Habilítelo en Ajustes."
      return
    }
    noticesAllowed = await notices.requestPermission()
    problem = nil
    if !phase.isWanted { record(JournalEntry(date: .now, kind: .started)) }
    send(.start)
  }

  /// Whether recording should be running but is not, and only the foreground can fix it. A pause is respected.
  func needsForeground() async -> Bool {
    // During a call nothing can record, so coming to the front would only get in the way.
    guard !CXCallObserver().calls.contains(where: { !$0.hasEnded }) else { return false }
    if case .recovering = phase { return true }
    guard !phase.isWanted, !hasLaunched, let storage = openStorage() else { return false }
    return await storage.journal.isSessionOpen
  }

  /// Returns once the pause is on disk, so it holds even if the app is closed right after.
  func pause() async {
    guard let storage = openStorage() else { return }
    if phase.isWanted {
      send(.pause)
      record(heartbeatAfterConsumerEnds: .paused)
      await journalWrites?.value
    } else {
      do { try await storage.journal.pauseAfterTermination(at: .now) } catch {
        fail("No se pudo actualizar el registro de la grabación.", error)
      }
      notices.disarmSilenceNotice()
    }
  }

  /// What the microphone hears right now. Read only while someone is looking, so it costs nothing otherwise.
  func liveListening() async -> LiveListening { await storage?.pipeline.live ?? LiveListening() }

  /// Goes through every way of opening the microphone, a minute each, without stopping the recording. The journal
  /// notes when each one starts, to match them with a power trace taken meanwhile from Xcode.
  func comparePower(_ setups: [AudioSetup]) async {
    for setup in setups + [.queue] {
      microphone.setup = setup
      startEngine { try $0.start() }
      try? await Task.sleep(for: .seconds(60))
    }
  }

  func becameActive() async {
    send(.becameActive)
    await deleteExpired()
    await refresh()
  }

  /// Updates the numbers of the day shown on screen.
  func refresh() async {
    guard let storage else { return }
    if phase == .recording { await heartbeat() }
    await journalWrites?.value
    today = await storage.journal.report(from: Calendar.current.startOfDay(for: .now), to: .now)
  }

  // MARK: - State machine

  private func send(_ event: CaptureEvent) {
    let effects = machine.handle(event)
    phase = machine.phase
    for effect in effects { perform(effect) }
  }

  private func perform(_ effect: CaptureEffect) {
    switch effect {
    case .startEngine: startEngine { try $0.start() }
    case .restartEngine: startEngine { try $0.restart() }
    case .nudgeEngine: note("no audio, kept the microphone open, status \(microphone.nudge())")
    case .stopEngine: phase.isWanted ? microphone.stop() : microphone.release()
    case .scheduleRetry(let seconds):
      retry?.cancel()
      retry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(seconds))
        guard !Task.isCancelled else { return }
        self?.send(.retryDue)
      }
    case .cancelRetry: retry?.cancel()
    case .openGap(let reason):
      record(JournalEntry(date: .now, kind: .gapOpened, reason: reason))
      askForTime()
      if reason == .interruption { armSilenceNotice(after: CaptureNotices.interruptionDelay) }
    case .closeGap:
      record(JournalEntry(date: .now, kind: .gapClosed))
      giveBackTime()
    case .alert(let reason):
      record(JournalEntry(date: .now, kind: .alertShown, reason: reason))
      Task { await notices.showAlert(reason.explanation) }
    case .armSilenceNotice:
      armSilenceNotice(after: CaptureNotices.usualDelay)
      startChecks()
    case .disarmSilenceNotice:
      checks?.cancel()
      notices.disarmSilenceNotice()
    }
  }

  private func startEngine(_ open: (MicrophoneEngine) throws -> AsyncStream<CapturedBuffer>) {
    guard let pipeline = storage?.pipeline else { return send(.engineFailed) }
    let buffers: AsyncStream<CapturedBuffer>
    do { buffers = try open(microphone) } catch {
      let failure = error as NSError
      note("start failed: \(failure.domain) \(failure.code)")
      return send(.engineFailed)
    }
    let previous = consumer
    consumer = Task { [weak self] in
      // The previous run must finish writing first, or segments would interleave.
      await previous?.value
      await pipeline.prepare()
      do {
        for await buffer in buffers {
          let verdict = try await pipeline.consume(buffer.audio, capturedAt: buffer.capturedAt)
          if let verdict { self?.apply(verdict) }
        }
        try await pipeline.finish()
      } catch { self?.storageFailed(error) }
    }
    record(JournalEntry(date: .now, kind: .routeChanged, detail: microphone.routeDescription))
    engineStartedAt = ProcessInfo.processInfo.systemUptime
    send(.engineStarted)
  }

  /// Without audio running, iOS suspends the app within seconds and no retry would ever happen.
  private func askForTime() {
    guard extraTime == .invalid else { return }
    extraTime = UIApplication.shared.beginBackgroundTask(withName: "Resume recording") { [weak self] in
      self?.note("iOS ran out of patience")
      self?.giveBackTime()
    }
  }

  private func giveBackTime() {
    guard extraTime != .invalid else { return }
    UIApplication.shared.endBackgroundTask(extraTime)
    extraTime = .invalid
  }

  /// A route change can silence the microphone without an error, and iOS then suspends the app before the usual
  /// checks notice. Stay awake until audio is known to be arriving.
  private func verifyInput() {
    askForTime()
    verification?.cancel()
    verification = Task { [weak self] in
      for _ in 0..<4 {
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, let self, let pipeline = self.storage?.pipeline else { return }
        if let verdict = await pipeline.tick() { self.apply(verdict) }
      }
      if self?.phase == .recording { self?.giveBackTime() }
    }
  }

  private func note(_ text: String) {
    let isInFront = UIApplication.shared.applicationState == .active
    record(JournalEntry(date: .now, kind: .system, detail: "\(text) (\(isInFront ? "front" : "background"))"))
  }

  private func apply(_ verdict: SignalMonitor.Verdict) {
    switch verdict {
    case .healthy: send(.inputReceived)
    case .lost(.stalledInput):
      let age = ProcessInfo.processInfo.systemUptime - engineStartedAt
      send(.inputStalled(engineAge: age, canReopen: UIApplication.shared.applicationState == .active))
    case .lost(let reason): send(.inputLost(reason))
    }
  }

  private func storageFailed(_ error: any Error) {
    fail("No se pudo guardar el audio. Compruebe el espacio disponible en el teléfono.", error)
    send(.inputLost(.engineFailure))
  }

  private func fail(_ message: String, _ error: any Error) {
    problem = message
    log.error("\(String(describing: type(of: error)), privacy: .public) \((error as NSError).code)")
  }

  // MARK: - Health

  private func startChecks() {
    checks?.cancel()
    checks = Task { [weak self] in
      var lastHeartbeat = Date.now
      var lastCleanup = Date.now
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.checkInterval, tolerance: .seconds(1))
        guard !Task.isCancelled, let self, let pipeline = self.storage?.pipeline else { return }
        if let verdict = await pipeline.tick() { self.apply(verdict) }
        guard Date.now.timeIntervalSince(lastHeartbeat) >= Self.heartbeatInterval else { continue }
        lastHeartbeat = .now
        await self.heartbeat()
        if self.phase == .recording { self.armSilenceNotice(after: CaptureNotices.usualDelay) }
        if Date.now.timeIntervalSince(lastCleanup) >= Self.cleanupInterval {
          lastCleanup = .now
          await self.deleteExpired()
        }
      }
    }
  }

  private func armSilenceNotice(after delay: TimeInterval) {
    Task {
      await notices.armSilenceNotice(after: delay)
      // The person may have paused while iOS was scheduling it.
      if !phase.isWanted { notices.disarmSilenceNotice() }
    }
  }

  private func heartbeat() async {
    guard let pipeline = storage?.pipeline else { return }
    let seconds = await pipeline.takeSeconds()
    record(status(heard: seconds.heard, stored: seconds.stored))
  }

  private func status(heard: TimeInterval, stored: TimeInterval) -> JournalEntry {
    let device = UIDevice.current
    var entry = JournalEntry(
      date: .now, kind: .heartbeat, recordedSeconds: heard, storedSeconds: stored,
      battery: device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil,
      isCharging: device.batteryState == .charging || device.batteryState == .full,
      thermalState: ProcessInfo.processInfo.thermalState.rawValue)
    if let now = ProcessPower.current(), let before = lastPower {
      let used = now - before
      (entry.cpuSeconds, entry.wakeups, entry.joules) = (used.cpuSeconds, used.wakeups, used.joules)
      lastPower = now
    }
    return entry
  }

  // MARK: - Journal

  /// Writes are chained so entries reach the file in the order they happened.
  private func record(_ entry: JournalEntry) {
    guard let journal = storage?.journal else { return }
    let previous = journalWrites
    journalWrites = Task { [weak self] in
      await previous?.value
      do { try await journal.append(entry) } catch {
        self?.fail("No se pudo actualizar el registro de la grabación.", error)
      }
    }
  }

  /// The last seconds are only counted once the consumer has stored them.
  private func record(heartbeatAfterConsumerEnds kind: JournalEntry.Kind) {
    guard let storage else { return }
    let date = Date.now
    let finished = consumer
    let previous = journalWrites
    var last = status(heard: 0, stored: 0)
    journalWrites = Task { [weak self] in
      await previous?.value
      await finished?.value
      let seconds = await storage.pipeline.takeSeconds()
      last.recordedSeconds = seconds.heard
      last.storedSeconds = seconds.stored
      do {
        try await storage.journal.append(last)
        try await storage.journal.append(JournalEntry(date: date, kind: kind))
      } catch { self?.fail("No se pudo actualizar el registro de la grabación.", error) }
    }
  }

  func deleteExpired() async {
    guard let storage else { return }
    do {
      try storage.store.deleteSegments(before: .now - Self.audioRetention)
      try await storage.journal.deleteEntries(before: .now - Self.journalRetention)
    } catch { fail("No se pudieron eliminar las grabaciones vencidas.", error) }
  }

  // MARK: - System events

  private func observeSystem() {
    microphone.onUnexpectedStop = { [weak self] in
      self?.note("the microphone stopped by itself")
      self?.askForTime()
      self?.send(.inputLost(.stalledInput))
    }
    // iOS 27 lifecycle notifications. The older interruption notification can miss its "ended" half.
    let session = AVAudioSession.sharedInstance()
    sessionObservers = [
      NotificationCenter.default.addObserver(of: session, for: .didBecomeInactive) { [weak self] message in
        guard case .systemInterruption(let context) = message.deactivationResult else { return }
        self?.note("interrupted, reason \(context.reason.rawValue)")
        self?.send(.interruptionBegan)
      },
      NotificationCenter.default.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
        // The advice is about playing music. Recording must always come back, whatever it says.
        self?.note("may resume, advice \(message.recommendation.rawValue)")
        self?.send(.interruptionEnded)
      },
    ]
    observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .mediaServicesReset }
    observe(.AVAudioEngineConfigurationChange) { _ in .configurationChanged }
    NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] note in
      let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
      MainActor.assumeIsolated {
        guard let self, self.phase.isWanted else { return }
        self.note("route changed, reason \(reason): \(self.microphone.routeDescription)")
        self.verifyInput()
      }
    }
  }

  private func observe(_ name: Notification.Name, event: @escaping @Sendable (Notification) -> CaptureEvent) {
    NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
      let event = event(note)
      MainActor.assumeIsolated {
        self?.note(name.rawValue)
        self?.send(event)
      }
    }
  }
}

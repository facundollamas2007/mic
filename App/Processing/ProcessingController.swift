import BackgroundTasks
import CaptureCore
import ConversationCore
import OSLog
import Observation
import ProcessingCore
import SyncCore
import UIKit

/// Turns recordings into conversations on this phone when the computer is not there to do it: at night while charging,
/// or whenever the person asks.
@MainActor
@Observable
final class ProcessingController {
  static let shared = ProcessingController(sync: .shared)

  enum Status: Equatable {
    case idle
    case preparing
    case downloadingModels(Double)
    case processing(done: Int, total: Int)
    case finished(Date)
    case sentToComputer(Date)
    case stopped(String)
    case failed(String)
  }

  private enum Place {
    /// With the app on screen, the only moment iOS lets it use the Neural Engine without a special permission.
    case onScreen
    /// In the time iOS gives at night, with the phone locked.
    case night

    var hardware: SpeechEngine.Hardware { self == .onScreen ? .neuralEngine : .processor }
  }

  private(set) var status: Status = .idle
  private(set) var backlog = LocalProcessor.Backlog()
  private(set) var library: LocalLibrary?
  /// iOS closed the app during a night run. Repeating it could stop the recording every night, so it stays off until
  /// the person turns it on again.
  private(set) var isNightSuspended = UserDefaults.standard.bool(forKey: suspendedKey)

  /// Also in `project.yml`, where iOS looks for it.
  private static let nightTask = "com.facundollamas.mic.night"
  private static let runningKey = "nightRunInProgress"
  private static let suspendedKey = "nightRunsSuspended"
  private static let pause: TimeInterval = 1800
  /// Raise it when transcription improves, to redo the conversations whose audio is still on the phone.
  private static let engineVersion = 2

  @ObservationIgnored private let sync: SyncController
  @ObservationIgnored private var opening: Task<Void, Never>?
  @ObservationIgnored private var store: SegmentStore?
  @ObservationIgnored private var models: ModelStore?
  @ObservationIgnored private var run: Task<Void, Never>?
  @ObservationIgnored private var place = Place.onScreen
  @ObservationIgnored private var stopReason: String?
  @ObservationIgnored private let log = Logger(subsystem: "com.facundollamas.mic", category: "processing")

  private init(sync: SyncController) { self.sync = sync }

  var isRunning: Bool {
    switch status {
    case .preparing, .downloadingModels, .processing: true
    case .idle, .finished, .sentToComputer, .stopped, .failed: false
    }
  }

  /// Called from several places at once when the app opens. Only one may open the library: a second copy would keep
  /// old data and write it over the new.
  func launch(store: SegmentStore?) async {
    guard library == nil, let store else { return }
    if opening == nil {
      opening = Task {
        await open(store)
        opening = nil
      }
    }
    await opening?.value
  }

  private func open(_ store: SegmentStore) async {
    if UserDefaults.standard.bool(forKey: Self.runningKey) {
      UserDefaults.standard.set(false, forKey: Self.runningKey)
      setNightSuspended(true)
    }
    do {
      let key = try KeyVault.masterKey()
      let folder = URL.applicationSupportDirectory
      models = try ModelStore(folder: folder.appending(path: "Models"))
      let library = try await Task.detached {
        try LocalLibrary(folder: folder.appending(path: "LocalConversations"), key: key)
      }.value
      try await library.redo(ifOlderThan: Self.engineVersion, existing: Set(try store.segments().map(\.id)))
      self.library = library
      self.store = store
    } catch { fail("No se pudieron abrir las conversaciones guardadas en este teléfono.", error) }
    scheduleNight()
  }

  func refresh() async {
    guard let store, let library, !isRunning else { return }
    let processor = LocalProcessor(store: store, library: library) { _ in throw ProcessingError.modelsUnavailable }
    if let found = try? await processor.backlog(skipping: await sync.sentRecordings()) { backlog = found }
  }

  func retryStuck() async {
    do { try await library?.forgetAttempts() } catch { fail("No se pudo actualizar el registro.", error) }
    processNow()
  }

  // MARK: - On demand

  func processNow() {
    guard run == nil else { return }
    start(.onScreen)
  }

  func stop() { cancel("El procesamiento se detuvo. Lo pendiente se conserva.") }

  /// In the background iOS refuses the Neural Engine and closes apps that use the processor too much, which would
  /// also end the recording.
  func leftScreen() {
    guard place == .onScreen else { return }
    cancel("El procesamiento se detuvo porque la aplicación dejó de estar en pantalla. Lo pendiente se conserva.")
  }

  private func cancel(_ reason: String) {
    guard run != nil else { return }
    stopReason = reason
    run?.cancel()
  }

  // MARK: - At night

  /// iOS requires this before the app finishes launching.
  func registerNightRun() {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.nightTask, using: .main) { task in
      nonisolated(unsafe) let task = task
      MainActor.assumeIsolated { Self.shared.startNight(task) }
    }
  }

  func setNightSuspended(_ isSuspended: Bool) {
    isNightSuspended = isSuspended
    UserDefaults.standard.set(isSuspended, forKey: Self.suspendedKey)
  }

  private func scheduleNight(after date: Date = .now) {
    let request = BGProcessingTaskRequest(identifier: Self.nightTask)
    request.requiresExternalPower = true
    request.earliestBeginDate = ProcessingPlan.nextNight(from: date)
    BGTaskScheduler.shared.submitTaskRequest(request) { [log] error in
      if let error { log.error("Night run not scheduled: \((error as NSError).code)") }
    }
  }

  private func startNight(_ task: BGTask) {
    // Asked again on every run, so what is said later tonight is also processed tonight.
    scheduleNight(after: .now + Self.pause)
    var isFinished = false
    let finish = { @MainActor (success: Bool) in
      guard !isFinished else { return }
      isFinished = true
      task.setTaskCompleted(success: success)
    }
    // iOS may have opened the app only for this.
    let work = Task {
      await CaptureController.shared.launch()
      await sync.launch(store: CaptureController.shared.store)
      await launch(store: CaptureController.shared.store)
      if ProcessingPlan.isNight(), !isNightSuspended, run == nil, !Task.isCancelled {
        UserDefaults.standard.set(true, forKey: Self.runningKey)
        start(.night)
        await run?.value
        UserDefaults.standard.set(false, forKey: Self.runningKey)
      }
      finish(true)
    }
    task.expirationHandler = {
      // Answered before anything else. Models and uploads take a while to stop, and iOS closes the app if it waits.
      Task { @MainActor in
        finish(false)
        self.cancel("El procesamiento continuará en otro momento de la noche.")
        work.cancel()
      }
    }
  }

  // MARK: - The work

  private func start(_ place: Place) {
    self.place = place
    stopReason = nil
    status = .preparing
    UIApplication.shared.isIdleTimerDisabled = place == .onScreen
    run = Task {
      await process(place)
      run = nil
      UIApplication.shared.isIdleTimerDisabled = false
      await refresh()
    }
  }

  private func process(_ place: Place) async {
    let engine = SharedEngine(folder: models?.folder ?? .temporaryDirectory, hardware: place.hardware)
    guard let models, let processor = makeProcessor(engine) else {
      if !isFailed { status = .failed("El almacenamiento de grabaciones no está disponible.") }
      return
    }
    do {
      // The computer has bigger models, so the phone only works when it is not there.
      let isComputerThere = await sync.sendAndWait()
      try Task.checkCancellation()
      let sent = await sync.sentRecordings()
      backlog = try await processor.backlog(skipping: sent)
      // Even then there may be recordings it refused.
      if isComputerThere, backlog.ready == 0 {
        status = .sentToComputer(.now)
        return
      }
      if backlog.ready > 0 {
        try await models.download { progress in await self.show(.downloadingModels(progress.fraction)) }
        status = .preparing
        // Before any conversation, so a problem with the models is not counted against them.
        try await engine.prepare()
        try await processor.run(
          skipping: sent, shouldContinue: { await self.mayContinue(place) },
          onProgress: { done, total in await self.show(.processing(done: done, total: total)) })
      }
      status = stopReason.map(Status.stopped) ?? .finished(.now)
    } catch {
      if Task.isCancelled || error is CancellationError {
        status = .stopped(stopReason ?? "El procesamiento se detuvo. Lo pendiente se conserva.")
      } else if error is URLError {
        fail("No se pudieron descargar los modelos de transcripción. Se requiere conexión Wi-Fi.", error)
      } else {
        fail("No se pudo procesar una o más conversaciones. Se volverá a intentar.", error)
      }
    }
  }

  private func makeProcessor(_ engine: SharedEngine) -> LocalProcessor? {
    guard let store, let library else { return nil }
    return LocalProcessor(store: store, library: library) { segments in
      HeardConversation(try await engine.recognize(Clip(segments, in: store)))
    }
  }

  private func show(_ status: Status) { if run?.isCancelled == false { self.status = status } }

  private func mayContinue(_ place: Place) -> Bool {
    if Task.isCancelled { return false }
    if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
      stopReason = "El procesamiento se detuvo porque el teléfono está caliente. Lo pendiente se conserva."
      return false
    }
    let battery = UIDevice.current.batteryState
    if place == .night, battery != .charging, battery != .full {
      stopReason = "El procesamiento se detuvo porque el teléfono dejó de cargarse. Lo pendiente se conserva."
      return false
    }
    return true
  }

  private var isFailed: Bool { if case .failed = status { true } else { false } }

  private func fail(_ message: String, _ error: any Error) {
    status = .failed(message)
    log.error("\(String(describing: type(of: error)), privacy: .public) \((error as NSError).code)")
  }
}

/// Holds the models only during a run, because they take a lot of memory.
private actor SharedEngine {
  private let folder: URL
  private let hardware: SpeechEngine.Hardware
  private var engine: SpeechEngine?

  init(folder: URL, hardware: SpeechEngine.Hardware) {
    self.folder = folder
    self.hardware = hardware
  }

  func prepare() async throws {
    if engine == nil { engine = try await SpeechEngine(folder: folder, hardware: hardware) }
  }

  func recognize(_ clip: Clip) async throws -> Recognition {
    guard let engine else { throw ProcessingError.modelsUnavailable }
    return try await engine.recognize(clip)
  }
}

extension Clip {
  init(_ segments: [StoredSegment], in store: SegmentStore) {
    let start = segments.first?.startedAt ?? .now
    self.init(
      pieces: segments.map { segment in
        Piece(offset: segment.startedAt.timeIntervalSince(start)) { try store.samples(of: segment) }
      })
  }
}

extension HeardConversation {
  fileprivate init(_ heard: Recognition) {
    self.init(
      words: heard.words.map { .init($0.text, $0.when, isApproximate: $0.isApproximate) },
      activity: heard.activity.map { .init($0.speaker, $0.when) },
      voices: heard.voices)
  }
}

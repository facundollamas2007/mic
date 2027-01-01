import AVFAudio

struct CapturedBuffer: Sendable {
  let audio: AVReadOnlyAudioPCMBuffer
  let capturedAt: Date
}

/// The only place that touches the audio session and the microphone.
@MainActor
final class MicrophoneEngine {
  var setup = AudioSetup.queue
  /// Called when the input stops and nobody asked for it.
  var onUnexpectedStop: @MainActor () -> Void = {}

  private var engine: AVAudioEngine?
  private var captureSession: CaptureSessionSource?
  private var queue: AudioQueueSource?
  private var continuation: AsyncStream<CapturedBuffer>.Continuation?

  /// Long buffers mean fewer wake-ups, which matters when recording all day.
  private static let bufferSeconds = 0.4

  func start() throws -> AsyncStream<CapturedBuffer> {
    stop()
    if setup == .captureSession { return try startCaptureSession() }
    try configureSession()
    return setup == .engine ? try run(AVAudioEngine()) : try startQueue()
  }

  private func startQueue() throws -> AsyncStream<CapturedBuffer> {
    let (stream, continuation) = Self.makeStream()
    let source = try AudioQueueSource(
      sampleRate: 16_000, bufferSeconds: Self.bufferSeconds,
      onUnexpectedStop: { [weak self] in Task { @MainActor in self?.onUnexpectedStop() } },
      deliver: { continuation.yield(CapturedBuffer(audio: $0, capturedAt: Self.date(of: $1, $0))) })
    try source.start()
    queue = source
    self.continuation = continuation
    return stream
  }

  /// After the system reconfigures the audio. Keeps the session, and only opens a new one if that is not enough.
  func restart() throws -> AsyncStream<CapturedBuffer> {
    guard let engine, setup == .engine else { return try start() }
    stop()
    do { return try run(engine) } catch { return try start() }
  }

  private func run(_ engine: AVAudioEngine) throws -> AsyncStream<CapturedBuffer> {
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw MicrophoneError.unavailable }

    let (stream, continuation) = Self.makeStream()
    try input.installAudioTap(
      onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * Self.bufferSeconds), format: format
    ) { buffer, time in
      continuation.yield(CapturedBuffer(audio: buffer, capturedAt: Self.date(of: time, buffer)))
    }
    engine.prepare()
    do { try engine.start() } catch {
      input.removeTap(onBus: 0)
      continuation.finish()
      throw error
    }
    self.engine = engine
    self.continuation = continuation
    return stream
  }

  private func startCaptureSession() throws -> AsyncStream<CapturedBuffer> {
    let (stream, continuation) = Self.makeStream()
    let source = try CaptureSessionSource { continuation.yield(CapturedBuffer(audio: $0, capturedAt: $1)) }
    try source.start()
    captureSession = source
    self.continuation = continuation
    return stream
  }

  /// Bounded at two minutes or more: far more slack than a slow disk needs, and safe if storage stops responding.
  private static func makeStream() -> (AsyncStream<CapturedBuffer>, AsyncStream<CapturedBuffer>.Continuation) {
    AsyncStream.makeStream(of: CapturedBuffer.self, bufferingPolicy: .bufferingNewest(6000))
  }

  /// When the buffer was captured, not when it was delivered: iOS can deliver several late and together.
  private nonisolated static func date(of time: AVAudioTime, _ buffer: AVReadOnlyAudioPCMBuffer) -> Date {
    guard time.isHostTimeValid else {
      return Date(timeIntervalSinceNow: -Double(buffer.frameLength) / buffer.format.sampleRate)
    }
    let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
    return Date(timeIntervalSinceNow: AVAudioTime.seconds(forHostTime: time.hostTime) - now)
  }

  func nudge() -> OSStatus { queue?.nudge() ?? noErr }

  func stop() {
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
    queue?.stop()
    queue = nil
    captureSession?.stop()
    captureSession = nil
    continuation?.finish()
    continuation = nil
  }

  /// Gives the microphone back to other apps. Only for a pause or a stop chosen by the person.
  func release() {
    stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  var routeDescription: String {
    let session = AVAudioSession.sharedInstance()
    let inputs = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
    let source = session.currentRoute.inputs.first?.selectedDataSource
    return [
      setup.rawValue, inputs, "to " + session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ","),
      "\(Int(session.sampleRate)) Hz", "\((session.ioBufferDuration * 1000).rounded()) ms",
      "\(session.inputNumberOfChannels) ch", session.mode.rawValue, source?.dataSourceName ?? "",
      source?.selectedPolarPattern?.rawValue ?? "",
    ].joined(separator: " | ")
  }

  private func configureSession() throws {
    let session = AVAudioSession.sharedInstance()
    // Recording lasts all day, so it must not take over the phone: music keeps playing, through the
    // speaker or Bluetooth headphones, and vibration and system sounds keep working.
    try session.setCategory(
      .playAndRecord, mode: setup.mode, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
    try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
    try session.setPrefersNoInterruptionsFromSystemAlerts(true)
    try session.setPreferredSampleRate(setup.sampleRate)
    try session.setPreferredIOBufferDuration(setup.bufferDuration)
    try session.setActive(true)
    // Headset microphones only hear their owner; the built-in one hears the conversation.
    if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
      try session.setPreferredInput(builtIn)
    }
  }
}

enum MicrophoneError: Error {
  case unavailable
}

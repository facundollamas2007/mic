import AVFAudio

struct CapturedBuffer: Sendable {
  let audio: AVReadOnlyAudioPCMBuffer
  let capturedAt: Date
}

/// The only place that touches the audio session and the microphone.
@MainActor
final class MicrophoneEngine {
  private var engine: AVAudioEngine?
  private var continuation: AsyncStream<CapturedBuffer>.Continuation?

  /// Long buffers mean fewer wake-ups, which matters when recording all day.
  private static let bufferSeconds = 0.4
  /// `-hardwareSeconds 0.02` at launch changes it, to compare consumption without installing another version.
  private static let hardwareSeconds: Double = {
    let requested = UserDefaults.standard.double(forKey: "hardwareSeconds")
    return requested > 0 ? requested : 0.1
  }()

  func start() throws -> AsyncStream<CapturedBuffer> {
    stop()
    try configureSession()

    let engine = AVAudioEngine()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw MicrophoneError.unavailable }

    // Two minutes of slack: far more than a slow disk needs, and bounded if storage stops responding.
    let (stream, continuation) = AsyncStream.makeStream(
      of: CapturedBuffer.self, bufferingPolicy: .bufferingNewest(Int(120 / Self.bufferSeconds)))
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

  /// When the buffer was captured, not when it was delivered: iOS can deliver several late and together.
  private nonisolated static func date(of time: AVAudioTime, _ buffer: AVReadOnlyAudioPCMBuffer) -> Date {
    guard time.isHostTimeValid else {
      return Date(timeIntervalSinceNow: -Double(buffer.frameLength) / buffer.format.sampleRate)
    }
    let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
    return Date(timeIntervalSinceNow: AVAudioTime.seconds(forHostTime: time.hostTime) - now)
  }

  func stop() {
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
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
    return "\(inputs) \((session.ioBufferDuration * 1000).rounded()) ms"
  }

  private func configureSession() throws {
    let session = AVAudioSession.sharedInstance()
    // Recording lasts all day, so it must not take over the phone: music keeps playing, through the
    // speaker or Bluetooth headphones, and vibration and system sounds keep working.
    try session.setCategory(
      .playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
    try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
    try session.setPrefersNoInterruptionsFromSystemAlerts(true)
    // By default iOS hands over audio about every 20 ms, waking the processor fifty times a second. Nothing here
    // is in a hurry. iOS takes this as a wish and rounds it.
    try session.setPreferredIOBufferDuration(Self.hardwareSeconds)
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

import AVFAudio

/// Ways of opening the microphone, to find which one uses the least battery.
enum AudioSetup: String, CaseIterable {
  /// An audio queue. The one in use: it survives route changes.
  case queue
  /// The audio engine, which the first version used.
  case engine
  /// Less signal processing by the system, and only the primary microphone.
  case measurement
  case longBuffers
  case lowRate
  case measurementLowRate
  /// Apple mentions energy savings when a capture session manages the audio session.
  case captureSession

  var mode: AVAudioSession.Mode {
    self == .measurement || self == .measurementLowRate ? .measurement : .default
  }
  /// Zero means no preference, which also clears the one a previous setup left.
  var sampleRate: Double { self == .lowRate || self == .measurementLowRate ? 16_000 : 0 }
  var bufferDuration: Double { self == .longBuffers ? 0.08 : 0 }
}

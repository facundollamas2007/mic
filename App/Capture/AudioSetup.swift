import AVFAudio

/// Ways of opening the microphone, to find which one uses the least battery.
enum AudioSetup: String, CaseIterable {
  case reference
  /// Less signal processing by the system, and only the primary microphone.
  case measurement
  case longBuffers
  case lowRate
  case mono
  case measurementMonoLowRate
  /// Apple mentions energy savings when a capture session manages the audio session.
  case captureSession

  var mode: AVAudioSession.Mode {
    self == .measurement || self == .measurementMonoLowRate ? .measurement : .default
  }
  /// Zero means no preference, which also clears the one a previous setup left.
  var sampleRate: Double { self == .lowRate || self == .measurementMonoLowRate ? 16_000 : 0 }
  var bufferDuration: Double { self == .longBuffers ? 0.08 : 0 }
  var isMono: Bool { self == .mono || self == .measurementMonoLowRate }
}

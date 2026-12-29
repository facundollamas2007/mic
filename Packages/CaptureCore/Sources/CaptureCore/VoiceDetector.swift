import CoreML
import Foundation

/// How likely it is that someone is talking in a window of 16 kHz mono audio.
public protocol VoiceDetecting: AnyObject {
  func probability(in window: [Float]) throws -> Float
}

/// Silero VAD on the CPU. The Neural Engine needs a special permission in the background since iOS 27, and on
/// the CPU this already costs eight times less than compressing the same audio.
public final class SileroVoiceDetector: VoiceDetecting {
  static let windowFrames = 4096
  private static let contextFrames = 64
  private static let stateSize = 128

  private let model: MLModel
  private let input: MLMultiArray
  private var hidden: MLMultiArray
  private var cell: MLMultiArray
  private var context = [Float](repeating: 0, count: contextFrames)

  public init() throws {
    guard let url = Bundle.module.url(forResource: "SileroVAD", withExtension: "mlmodelc") else {
      throw CaptureError.voiceDetectorUnavailable
    }
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .cpuOnly
    model = try MLModel(contentsOf: url, configuration: configuration)
    input = try MLMultiArray(
      shape: [1, NSNumber(value: Self.contextFrames + Self.windowFrames)], dataType: .float32)
    hidden = try Self.emptyState()
    cell = try Self.emptyState()
  }

  public func probability(in window: [Float]) throws -> Float {
    guard window.count == Self.windowFrames else { throw CaptureError.voiceDetectorUnavailable }
    input.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
      _ = target.update(fromContentsOf: context + window)
    }
    context = Array(window.suffix(Self.contextFrames))
    let output = try model.prediction(
      from: MLDictionaryFeatureProvider(dictionary: ["audio_input": input, "hidden_state": hidden, "cell_state": cell]))
    guard let nextHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
      let nextCell = output.featureValue(for: "new_cell_state")?.multiArrayValue,
      let voice = output.featureValue(for: "vad_output")?.multiArrayValue
    else { throw CaptureError.voiceDetectorUnavailable }
    hidden = nextHidden
    cell = nextCell
    return voice[0].floatValue
  }

  private static func emptyState() throws -> MLMultiArray {
    let state = try MLMultiArray(shape: [1, NSNumber(value: stateSize)], dataType: .float32)
    state.withUnsafeMutableBufferPointer(ofType: Float.self) { values, _ in values.update(repeating: 0) }
    return state
  }
}

/// Decides what to keep. Generous on purpose: silence kept by mistake costs a few kilobytes, a word dropped
/// by mistake is gone.
struct VoiceGate {
  /// Low threshold: in tests with quiet, muffled and noisy speech nothing was missed even at 0.35.
  static let threshold: Float = 0.15
  /// Kept from before the first detected voice.
  static let leadWindows = 8
  /// Kept after the last one: about ten seconds, so a pause in a conversation does not cut it.
  static let tailWindows = 40

  private var remaining = 0
  var isOpen: Bool { remaining > 0 }

  /// Returns whether this window must be kept.
  mutating func shouldKeep(probability: Float) -> Bool {
    if probability >= Self.threshold {
      remaining = Self.tailWindows
      return true
    }
    guard remaining > 0 else { return false }
    remaining -= 1
    return true
  }
}

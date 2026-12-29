import Foundation

/// What the recorder heard in the last few seconds, for the screen that shows it live.
public struct LiveListening: Equatable, Sendable {
  /// About a quarter of a second of audio.
  public struct Moment: Equatable, Sendable, Identifiable {
    public let id: Int
    /// Loudness from 0 (quiet room) to 1 (shouting next to the phone).
    public let level: Double
    /// How sure the detector is that someone is talking, from 0 to 1.
    public let voice: Double
    public let isKept: Bool
    public var hasVoice: Bool { voice >= Double(VoiceGate.threshold) }
  }

  public static let momentsShown = 40

  /// Oldest first.
  public internal(set) var moments: [Moment] = []
  public internal(set) var lastVoiceAt: Date?

  public init() {}

  mutating func add(_ window: [Float], voice: Float, isKept: Bool, at date: Date) {
    let power = window.reduce(0) { $0 + $1 * $1 } / Float(max(window.count, 1))
    let decibels = 10 * log10(Double(max(power, 1e-10)))
    let moment = Moment(
      id: (moments.last?.id ?? 0) + 1, level: min(max((decibels + 65) / 50, 0), 1), voice: Double(voice), isKept: isKept
    )
    moments.append(moment)
    if moments.count > Self.momentsShown { moments.removeFirst() }
    if moment.hasVoice { lastVoiceAt = date }
  }
}

import Foundation

/// Detects a microphone that stopped delivering audio without reporting an error.
///
/// iOS can keep a session active while delivering no buffers, or buffers of exact zeros. A quiet room
/// still has noise, so several seconds of exact zeros mean the input is dead.
public struct SignalMonitor: Sendable {
  public enum Verdict: Equatable, Sendable {
    case healthy
    case lost(GapReason)
  }

  private let limit: TimeInterval
  private var lastBufferAt: TimeInterval
  private var silentSeconds: TimeInterval = 0
  private var current: Verdict?

  public init(limit: TimeInterval = 3, now: TimeInterval) {
    self.limit = limit
    lastBufferAt = now
  }

  /// Returns a verdict only when it changes.
  public mutating func received(seconds: TimeInterval, isDigitalSilence: Bool, now: TimeInterval) -> Verdict? {
    lastBufferAt = now
    silentSeconds = isDigitalSilence ? silentSeconds + seconds : 0
    if !isDigitalSilence { return change(to: .healthy) }
    return silentSeconds >= limit ? change(to: .lost(.silentInput)) : nil
  }

  public mutating func tick(now: TimeInterval) -> Verdict? {
    now - lastBufferAt >= limit ? change(to: .lost(.stalledInput)) : nil
  }

  private mutating func change(to verdict: Verdict) -> Verdict? {
    guard verdict != current else { return nil }
    current = verdict
    return verdict
  }
}

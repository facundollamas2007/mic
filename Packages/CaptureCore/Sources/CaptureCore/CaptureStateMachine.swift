import Foundation

/// Why audio is missing. Stored in the journal, so raw values must stay stable.
public enum GapReason: String, Codable, Sendable, CaseIterable {
  case interruption
  case stalledInput
  case silentInput
  case engineFailure
  case mediaServicesReset
  case processEnded
}

public enum CapturePhase: Equatable, Sendable {
  case stopped
  case starting
  case recording
  case paused
  case recovering(GapReason)

  /// The person asked for recording and has not paused or stopped it.
  public var isWanted: Bool { self != .stopped && self != .paused }
}

public enum CaptureEvent: Equatable, Sendable {
  case start
  case pause
  case stop
  case engineStarted
  case engineFailed
  case interruptionBegan
  case interruptionEnded
  case inputReceived
  case inputLost(GapReason)
  case mediaServicesReset
  case configurationChanged
  case retryDue
  case becameActive
}

public enum CaptureEffect: Equatable, Sendable {
  case startEngine
  /// The system reconfigured the audio. The session is still ours, so it must not be released: in the background
  /// iOS may refuse to give it back.
  case restartEngine
  case stopEngine
  case scheduleRetry(seconds: Double)
  case cancelRetry
  case openGap(GapReason)
  case closeGap
  case alert(GapReason)
  case armSilenceNotice
  case disarmSilenceNotice
}

/// Single source of truth for what the recorder is doing. Pure, so every interruption path is testable.
public struct CaptureStateMachine: Sendable {
  public private(set) var phase: CapturePhase = .stopped

  static let retryDelays: [Double] = [2, 5, 15, 30, 60]
  /// iOS does not always report the end of an interruption, so probe slowly instead of waiting forever.
  static let interruptionProbe: Double = 60

  private var engineRunning = false
  private var failedAttempts = 0

  public init() {}

  public mutating func handle(_ event: CaptureEvent) -> [CaptureEffect] {
    switch event {
    case .start:
      guard !phase.isWanted else { return retryNow() }
      phase = .starting
      failedAttempts = 0
      return [.armSilenceNotice, .startEngine]

    case .pause:
      guard phase.isWanted else { return [] }
      return halt(as: .paused)

    case .stop:
      guard phase != .stopped else { return [] }
      return halt(as: .stopped)

    case .engineStarted:
      guard phase.isWanted else { return [.stopEngine] }
      engineRunning = true
      return []

    case .engineFailed:
      guard phase.isWanted else { return [] }
      return fail(currentReason ?? .engineFailure)

    case .interruptionBegan:
      guard phase.isWanted else { return [] }
      engineRunning = false
      phase = .recovering(.interruption)
      return [.openGap(.interruption), .stopEngine, .scheduleRetry(seconds: Self.interruptionProbe)]

    case .interruptionEnded, .retryDue, .becameActive:
      return retryNow()

    case .inputReceived:
      // Buffers queued before an interruption must not count as a recovery.
      guard phase.isWanted, phase != .recording, engineRunning else { return [] }
      phase = .recording
      failedAttempts = 0
      return [.cancelRetry, .closeGap]

    case .inputLost(let reason):
      guard phase.isWanted, engineRunning else { return [] }
      engineRunning = false
      if case .recovering = phase { return [.stopEngine] + fail(reason) }
      phase = .recovering(reason)
      return [.openGap(reason), .stopEngine, .startEngine]

    case .mediaServicesReset:
      guard phase.isWanted else { return [] }
      engineRunning = false
      phase = .recovering(.mediaServicesReset)
      return [.openGap(.mediaServicesReset), .stopEngine, .startEngine]

    case .configurationChanged:
      guard phase.isWanted, engineRunning else { return [] }
      engineRunning = false
      return [.restartEngine]
    }
  }

  private var currentReason: GapReason? {
    if case .recovering(let reason) = phase { reason } else { nil }
  }

  private mutating func halt(as target: CapturePhase) -> [CaptureEffect] {
    phase = target
    engineRunning = false
    failedAttempts = 0
    return [.cancelRetry, .stopEngine, .closeGap, .disarmSilenceNotice]
  }

  private mutating func retryNow() -> [CaptureEffect] {
    guard case .recovering = phase, !engineRunning else { return [] }
    return [.cancelRetry, .startEngine]
  }

  private mutating func fail(_ reason: GapReason) -> [CaptureEffect] {
    engineRunning = false
    phase = .recovering(reason)
    let delay = Self.retryDelays[min(failedAttempts, Self.retryDelays.count - 1)]
    failedAttempts += 1
    var effects: [CaptureEffect] = [.openGap(reason), .scheduleRetry(seconds: delay)]
    // A call in progress also fails to restart; that is expected and must not nag.
    if failedAttempts == 2, reason != .interruption { effects.append(.alert(reason)) }
    return effects
  }
}

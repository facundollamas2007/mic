import Foundation

/// What really happened in a period: how much was recorded, what is missing and what it cost in battery.
public struct CaptureReport: Equatable, Sendable {
  public struct Gap: Equatable, Sendable, Identifiable {
    public var id: Date { start }
    public let start: Date
    public let end: Date
    public let reason: GapReason
    public let isOngoing: Bool
    public var seconds: TimeInterval { end.timeIntervalSince(start) }
  }

  /// Time during which recording was wanted, pauses excluded.
  public let wantedSeconds: TimeInterval
  /// Time listened to, silence included.
  public let recordedSeconds: TimeInterval
  /// Time with voices, the only audio that is kept.
  public let storedSeconds: TimeInterval
  public let gaps: [Gap]
  /// Battery percentage points per hour while unplugged. Includes everything the phone did.
  public let batteryPointsPerHour: Double?
  public let highestThermalState: Int

  /// Share of the wanted time that was listened to. Can only be trusted together with `gaps`.
  public var coverage: Double? { wantedSeconds > 0 ? min(1, recordedSeconds / wantedSeconds) : nil }

  /// Missing time that no gap explains: audio lost without anything noticing.
  public var unexplainedSeconds: TimeInterval {
    max(0, wantedSeconds - recordedSeconds - gaps.reduce(0) { $0 + $1.seconds })
  }

  public init(entries: [JournalEntry], from start: Date, to end: Date) {
    let range = start...max(start, end)
    var wanted: TimeInterval = 0
    var recorded: TimeInterval = 0
    var stored: TimeInterval = 0
    var gaps: [Gap] = []
    var wantedSince: Date?
    var openGap: (date: Date, reason: GapReason)?
    var lastBattery: JournalEntry?
    var drop = 0.0
    var unplugged: TimeInterval = 0
    var hottest = 0

    func overlap(_ from: Date, _ to: Date) -> TimeInterval {
      max(0, min(to, range.upperBound).timeIntervalSince(max(from, range.lowerBound)))
    }
    func addGap(_ gap: (date: Date, reason: GapReason), until: Date, ongoing: Bool) {
      guard overlap(gap.date, until) > 0 else { return }
      gaps.append(
        Gap(
          start: max(gap.date, range.lowerBound), end: min(until, range.upperBound), reason: gap.reason,
          isOngoing: ongoing))
    }

    for entry in entries where entry.date <= range.upperBound {
      switch entry.kind {
      case .started:
        wantedSince = wantedSince ?? entry.date
      case .paused, .stopped:
        if let since = wantedSince { wanted += overlap(since, entry.date) }
        wantedSince = nil
      case .gapOpened:
        openGap = openGap ?? (entry.date, entry.reason ?? .engineFailure)
      case .gapClosed:
        if let gap = openGap { addGap(gap, until: entry.date, ongoing: false) }
        openGap = nil
      case .heartbeat, .routeChanged, .alertShown, .system:
        break
      }
      guard range.contains(entry.date) else { continue }
      recorded += entry.recordedSeconds ?? 0
      // The first version kept everything and did not write this number.
      stored += entry.storedSeconds ?? entry.recordedSeconds ?? 0
      hottest = max(hottest, entry.thermalState ?? 0)
      guard let level = entry.battery else { continue }
      if let previous = lastBattery, let before = previous.battery, previous.isCharging == false,
        entry.isCharging == false, entry.date.timeIntervalSince(previous.date) < 600
      {
        drop += before - level
        unplugged += entry.date.timeIntervalSince(previous.date)
      }
      lastBattery = entry
    }
    if let since = wantedSince { wanted += overlap(since, range.upperBound) }
    if let gap = openGap { addGap(gap, until: range.upperBound, ongoing: true) }

    wantedSeconds = wanted
    recordedSeconds = recorded
    storedSeconds = stored
    self.gaps = gaps
    // iOS reports battery in coarse steps, so shorter samples only show noise.
    batteryPointsPerHour = unplugged >= 1800 ? drop * 100 / (unplugged / 3600) : nil
    highestThermalState = hottest
  }
}

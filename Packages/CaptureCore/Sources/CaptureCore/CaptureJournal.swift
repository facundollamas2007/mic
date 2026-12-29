import Foundation

/// One line of the recorder's diary. Never holds anything that was said.
public struct JournalEntry: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case started, paused, stopped
    case gapOpened, gapClosed
    case heartbeat
    case routeChanged
    case alertShown
    /// Something iOS said or refused, with its exact code, to find out later why a recording stopped.
    case system
  }

  public var date: Date
  public var kind: Kind
  public var reason: GapReason?
  /// Audio listened to, silence included.
  public var recordedSeconds: Double?
  /// Part of it that had voices and was kept.
  public var storedSeconds: Double?
  /// 0...1, only on heartbeats.
  public var battery: Double?
  public var isCharging: Bool?
  public var thermalState: Int?
  /// Used by this app since the previous heartbeat.
  public var cpuSeconds: Double?
  public var wakeups: Double?
  public var joules: Double?
  public var detail: String?

  public init(
    date: Date, kind: Kind, reason: GapReason? = nil, recordedSeconds: Double? = nil, storedSeconds: Double? = nil,
    battery: Double? = nil,
    isCharging: Bool? = nil, thermalState: Int? = nil, detail: String? = nil
  ) {
    self.date = date
    self.kind = kind
    self.reason = reason
    self.recordedSeconds = recordedSeconds
    self.storedSeconds = storedSeconds
    self.battery = battery
    self.isCharging = isCharging
    self.thermalState = thermalState
    self.detail = detail
  }
}

/// Append-only log on disk, so a crash or a reboot can be reconstructed afterwards.
public actor CaptureJournal {
  private static let sessionKinds: Set<JournalEntry.Kind> = [.started, .paused, .stopped]
  private static let gapKinds: Set<JournalEntry.Kind> = [.gapOpened, .gapClosed]

  private let url: URL
  private var entries: [JournalEntry]
  private var hasOpenGap: Bool

  public init(url: URL) throws {
    self.url = url
    let decoder = JSONDecoder()
    let data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
    // A crash can leave half a line at the end; skip whatever does not decode.
    entries = data.split(separator: UInt8(ascii: "\n"))
      .compactMap { try? decoder.decode(JournalEntry.self, from: Data($0)) }
    hasOpenGap = entries.last { Self.gapKinds.contains($0.kind) }?.kind == .gapOpened
    if !data.isEmpty, data.last != UInt8(ascii: "\n") { try Self.write(Data("\n".utf8), to: url) }
  }

  /// Opening an open gap, or closing a closed one, changes nothing.
  public func append(_ entry: JournalEntry) throws {
    switch entry.kind {
    case .gapOpened:
      guard !hasOpenGap else { return }
      hasOpenGap = true
    case .gapClosed:
      guard hasOpenGap else { return }
      hasOpenGap = false
    default: break
    }
    entries.append(entry)
    try Self.write(try Self.line(for: entry), to: url)
  }

  /// Call once at launch. If the last run ended while recording was wanted, records the gap from the last
  /// sign of life and returns true so the app can offer to resume.
  public func recoverFromTermination() throws -> Bool {
    let last = entries.last { Self.sessionKinds.contains($0.kind) }
    guard last?.kind == .started, let lastSign = entries.last?.date else { return false }
    try append(JournalEntry(date: lastSign, kind: .gapOpened, reason: .processEnded))
    return true
  }

  /// For a pause requested when the recording process is already dead: ends the session, so opening the app
  /// later does not resume it against the person's wish.
  public func pauseAfterTermination(at date: Date) throws {
    guard try recoverFromTermination() else { return }
    try append(JournalEntry(date: date, kind: .gapClosed))
    try append(JournalEntry(date: date, kind: .paused))
  }

  /// The person wants to be recorded: started and not paused since.
  public var isSessionOpen: Bool { entries.last { Self.sessionKinds.contains($0.kind) }?.kind == .started }

  public func report(from start: Date, to end: Date) -> CaptureReport {
    CaptureReport(entries: entries, from: start, to: end)
  }

  public func deleteEntries(before date: Date) throws {
    let old = entries.filter { $0.date < date }
    // A recording or a gap that started before the cut and is still going must survive it.
    let session = old.last { Self.sessionKinds.contains($0.kind) }
    let gap = old.last { Self.gapKinds.contains($0.kind) }
    var carried: [JournalEntry] = []
    if let session, session.kind == .started { carried.append(session) }
    if let gap, gap.kind == .gapOpened { carried.append(gap) }
    carried.sort { $0.date < $1.date }
    guard old.count > carried.count else { return }
    let kept = carried + entries.filter { $0.date >= date }
    let data = try kept.reduce(into: Data()) { $0.append(try Self.line(for: $1)) }
    try data.write(to: url, options: SegmentStore.writingOptions.union(.atomic))
    entries = kept
  }

  private static func line(for entry: JournalEntry) throws -> Data {
    var data = try JSONEncoder().encode(entry)
    data.append(UInt8(ascii: "\n"))
    return data
  }

  private static func write(_ data: Data, to url: URL) throws {
    guard FileManager.default.fileExists(atPath: url.path) else {
      return try data.write(to: url, options: SegmentStore.writingOptions)
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }
}

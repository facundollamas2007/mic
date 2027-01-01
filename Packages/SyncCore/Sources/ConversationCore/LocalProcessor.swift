import CaptureCore
import CryptoKit
import Foundation
import SyncCore

/// What the models heard in one conversation. Times are seconds from the start of its first recording.
public struct HeardConversation: Sendable {
  public let words: [Attribution.Heard<String>]
  public let activity: [Attribution.Heard<String>]
  public let voices: [String: [Float]]

  public init(
    words: [Attribution.Heard<String>], activity: [Attribution.Heard<String>], voices: [String: [Float]]
  ) {
    self.words = words
    self.activity = activity
    self.voices = voices
  }
}

/// Turns recordings into conversations on the phone. Twin of `Server/src/mic_server/processing.py`.
public struct LocalProcessor: Sendable {
  public typealias Recognizer = @Sendable ([StoredSegment]) async throws -> HeardConversation

  /// Holes shorter than this are the seams between recordings, not lost audio.
  static let seam = 2.0

  private let store: SegmentStore
  private let library: LocalLibrary
  private let recognize: Recognizer

  public init(store: SegmentStore, library: LocalLibrary, recognize: @escaping Recognizer) {
    self.store = store
    self.library = library
    self.recognize = recognize
  }

  struct Recording: Sendable {
    let segment: StoredSegment
    let when: Range<Double>
    let listeningSince: Double
  }

  public struct Backlog: Equatable, Sendable {
    /// Conversations that can be processed now.
    public let ready: Int
    /// Conversations that failed too many times on this phone. The computer can still process them.
    public let stuck: Int

    public init(ready: Int = 0, stuck: Int = 0) {
      self.ready = ready
      self.stuck = stuck
    }
  }

  /// The last conversation is not counted until two minutes have passed without voices: it may still be going on.
  /// `sent` are the recordings the computer has, which are its job.
  public func backlog(skipping sent: Set<UUID> = [], now: Date = .now) async throws -> Backlog {
    let all = try await groups(skipping: sent, now: now)
    let ready = await withoutStuck(all).count
    return Backlog(ready: ready, stuck: all.count - ready)
  }

  /// Processes one conversation at a time, so memory stays low and stopping loses only the one in progress.
  /// `shouldContinue` is asked before each. A conversation that fails does not hold back the others, but two in a row
  /// mean the problem is not in them, so the run ends. The first error is thrown at the end. Returns how many conversations were stored.
  @discardableResult
  public func run(
    skipping sent: Set<UUID> = [], now: Date = .now, shouldContinue: @Sendable () async -> Bool = { true },
    onProgress: @Sendable (_ done: Int, _ total: Int) async -> Void = { _, _ in }
  ) async throws -> Int {
    let groups = await withoutStuck(try await groups(skipping: sent, now: now))
    var stored = 0
    var failure: (any Error)?
    var failuresInARow = 0
    for (index, group) in groups.enumerated() {
      await onProgress(index, groups.count)
      guard await shouldContinue() else { return stored }
      let first = group[0].segment.id
      try await library.beginAttempt(first)
      do {
        let heard = try await recognize(group.map(\.segment))
        let found = Self.conversations(heard, in: group, now: now)
        try await library.add(found, processed: Set(group.map(\.segment.id)))
        stored += found.count
        failuresInARow = 0
      } catch {
        if error is CancellationError || Task.isCancelled {
          try await library.cancelAttempt(first)
          throw CancellationError()
        }
        failure = failure ?? error
        failuresInARow += 1
        if failuresInARow == 2 { break }
      }
    }
    if failuresInARow < 2 { await onProgress(groups.count, groups.count) }
    try await library.forgetRecordings(except: Set(try store.segments().map(\.id)))
    if let failure { throw failure }
    return stored
  }

  private func withoutStuck(_ groups: [[Recording]]) async -> [[Recording]] {
    var result: [[Recording]] = []
    for group in groups where await !library.isStuck(group[0].segment.id) { result.append(group) }
    return result
  }

  private func groups(skipping sent: Set<UUID>, now: Date) async throws -> [[Recording]] {
    var recordings: [Recording] = []
    for segment in try store.finishedSegments(now: now) where !sent.contains(segment.id) {
      guard await !library.isProcessed(segment.id) else { continue }
      do {
        let contents = try store.read(segment)
        let start = segment.startedAt.timeIntervalSince1970
        recordings.append(
          Recording(
            segment: segment, when: start..<(start + max(contents.duration, 0.01)),
            listeningSince: contents.header.listeningSince?.timeIntervalSince1970 ?? start))
      } catch is CaptureError {
        // Damaged for good: it must not hold back the rest of the day.
        try await library.add([], processed: [segment.id])
      }
    }
    // The phone keeps only audio with voices, so recordings are already the speech of the day.
    return Timeline.splitAtSilences(recordings.map(\.when))
      .filter { now.timeIntervalSince1970 - $0.upperBound >= Timeline.newConversation }
      .flatMap { range in
        var members = recordings.filter { range.overlaps($0.when) }
        return Timeline.splitLong(members.map(\.when)).map { piece in
          defer { members.removeFirst(piece.count) }
          return Array(members.prefix(piece.count))
        }
      }
  }

  static func conversations(
    _ heard: HeardConversation, in group: [Recording], now: Date
  ) -> [(conversation: Conversation, voices: [String: [Float]], segments: Set<UUID>)] {
    guard let origin = group.first?.when.lowerBound else { return [] }
    let turns = Attribution.turns(from: Attribution.attribute(heard.words, to: heard.activity))
    func when(_ turn: Turn) -> Range<Double> { Double(turn.startMs) / 1000..<Double(turn.endMs) / 1000 }
    // The phone also keeps noises that sound like voices. Without words they are silence.
    let parts = Timeline.splitAtPauses(turns, when: when)
      .flatMap { Timeline.splitWhenCompanyChanges($0, when: when, who: \.speaker) }
    let holes = zip(group, group.dropFirst()).compactMap { before, after -> Range<Double>? in
      guard after.listeningSince - before.when.upperBound > seam else { return nil }
      return (before.when.upperBound - origin)..<(after.listeningSince - origin)
    }
    return parts.map { part in
      let start = part[0].startMs
      let end = part.map(\.endMs).max() ?? start
      let startedAt = Date(timeIntervalSince1970: origin + Double(start) / 1000)
      let labels = part.compactMap(\.speaker).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
      let conversation = Conversation(
        id: identifier(for: startedAt), startedAt: startedAt, updatedAt: now, seconds: Double(end - start) / 1000,
        speakers: labels.map { Speaker(label: $0) },
        turns: part.enumerated().map { index, turn in
          Turn(
            id: index, speaker: turn.speaker, startMs: turn.startMs - start, endMs: turn.endMs - start, text: turn.text,
            isUncertain: turn.isUncertain)
        },
        gaps: holes.compactMap { hole in
          let gap = AudioGap(
            startMs: Attribution.milliseconds(hole.lowerBound) - start,
            endMs: Attribution.milliseconds(hole.upperBound) - start)
          return gap.startMs >= 0 && gap.endMs <= end - start ? gap : nil
        })
      let whole = (origin + Double(start) / 1000)..<(origin + Double(max(end, start + 1)) / 1000)
      return (
        conversation, heard.voices.filter { labels.contains($0.key) },
        Set(group.filter { $0.when.overlaps(whole) }.map(\.segment.id))
      )
    }
  }

  /// The same audio always gives the same ID, so repeating the work replaces a conversation instead of copying it.
  private static func identifier(for start: Date) -> UUID {
    let text = "mic-phone-\(Int((start.timeIntervalSince1970 * 1000).rounded()))"
    var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
    bytes[6] = bytes[6] & 0x0F | 0x80
    bytes[8] = bytes[8] & 0x3F | 0x80
    return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
  }
}

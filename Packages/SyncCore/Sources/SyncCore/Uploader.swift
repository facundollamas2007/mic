import CaptureCore
import Foundation

/// Sends finished recordings the PC does not have yet. Safe to stop and repeat at any point: the PC is
/// asked what it is missing, and receiving the same recording twice changes nothing.
public actor Uploader {
  public struct Progress: Equatable, Sendable {
    public let sent: Int
    public let total: Int
  }

  private static let batch = 500
  /// Recordings sent at the same time. Each one is small, so far from home most of the time goes in waiting for answers.
  /// This is as fast as sending them in one package, and a cut loses only the ones on their way.
  private static let together = 8

  private let store: SegmentStore
  private let ledger: URL
  private let erasures: URL
  /// Recordings the PC already has.
  public private(set) var confirmed: Set<UUID>
  /// Recordings of deleted conversations that the PC may have and must erase.
  private var toErase: Set<UUID>

  /// `ledger` remembers what the PC confirmed, so each run asks only about the rest.
  public init(store: SegmentStore, ledger: URL) {
    self.store = store
    self.ledger = ledger
    erasures = ledger.deletingLastPathComponent().appending(path: "erasures.json")
    confirmed = Self.read(ledger)
    toErase = Self.read(erasures)
  }

  private static func read(_ url: URL) -> Set<UUID> {
    (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
  }

  public func pendingCount() throws -> Int { try pending().count }

  /// Forget confirmations, because a newly paired PC has nothing.
  public func reset() throws {
    confirmed = []
    toErase = []
    try save()
    try saveErasures()
  }

  /// The PC may be off now, so this is remembered and done first in the next run.
  public func erase(_ recordings: Set<UUID>) throws {
    toErase.formUnion(recordings)
    try saveErasures()
  }

  /// `shouldContinue` is asked before each recording, so leaving the network stops the run cleanly.
  public func run(
    with client: ServerClient, shouldContinue: @Sendable () async -> Bool = { true },
    onProgress: @Sendable (Progress) async -> Void = { _ in }
  ) async throws {
    // Segments newer than this may still be open, so they are not known to be all here.
    let moment = Date.now - SegmentStore.openLimit
    try await sendErasures(with: client)
    let segments = try pending()
    var sent = 0
    for start in stride(from: 0, to: segments.count, by: Self.batch) {
      let group = segments[start..<min(start + Self.batch, segments.count)]
      let missing = try await client.missing(group.map(\.id))
      for segment in group where !missing.contains(segment.id) {
        confirmed.insert(segment.id)
        sent += 1
      }
      var waiting = group.filter { missing.contains($0.id) }[...]
      while !waiting.isEmpty {
        guard await shouldContinue() else { return try save() }
        let together = waiting.prefix(Self.together)
        waiting = waiting.dropFirst(Self.together)
        do {
          for id in try await send(Array(together), with: client) { confirmed.insert(id) }
        } catch {
          try save()
          throw error
        }
        sent += together.count
        await onProgress(Progress(sent: sent, total: segments.count))
      }
      try save()
    }
    try await client.reportSent(until: moment)
  }

  /// Returns the ones the PC has now. One it refuses must not block every later recording: it stays pending.
  private func send(_ segments: [StoredSegment], with client: ServerClient) async throws -> [UUID] {
    let store = store
    return try await withThrowingTaskGroup(of: UUID?.self) { tasks in
      for segment in segments {
        tasks.addTask {
          do {
            try await client.upload(segment, key: try store.transferKey(of: segment))
            return segment.id
          } catch SyncError.rejected(let status) where [409, 413, 422].contains(status) {
            return nil
          } catch is CaptureError { return nil }
        }
      }
      var stored: [UUID] = []
      var failure: (any Error)?
      // What did arrive is kept even if another one failed.
      while let result = await tasks.nextResult() {
        switch result {
        case .success(let id): if let id { stored.append(id) }
        case .failure(let error): failure = failure ?? error
        }
      }
      if let failure {
        confirmed.formUnion(stored)
        throw failure
      }
      return stored
    }
  }

  private func sendErasures(with client: ServerClient) async throws {
    while !toErase.isEmpty {
      let group = Array(toErase.prefix(Self.batch))
      try await client.erase(group)
      toErase.subtract(group)
      try saveErasures()
    }
  }

  private func saveErasures() throws { try JSONEncoder().encode(toErase).write(to: erasures, options: .atomic) }

  private func pending() throws -> [StoredSegment] {
    try store.finishedSegments().filter { !confirmed.contains($0.id) }
  }

  private func save() throws {
    // Expired recordings are gone from the phone, so their confirmations are no longer needed.
    confirmed.formIntersection(try store.segments().map(\.id))
    try JSONEncoder().encode(confirmed).write(to: ledger, options: .atomic)
  }
}

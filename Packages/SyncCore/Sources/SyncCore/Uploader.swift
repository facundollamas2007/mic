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

  private let store: SegmentStore
  private let ledger: URL
  private var confirmed: Set<UUID>

  /// `ledger` remembers what the PC confirmed, so each run asks only about the rest.
  public init(store: SegmentStore, ledger: URL) {
    self.store = store
    self.ledger = ledger
    let data = try? Data(contentsOf: ledger)
    confirmed = data.flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
  }

  public func pendingCount() throws -> Int { try pending().count }

  /// Forget confirmations, because a newly paired PC has nothing.
  public func reset() throws {
    confirmed = []
    try save()
  }

  /// `shouldContinue` is asked before each recording, so unplugging the phone stops the run cleanly.
  public func run(
    with client: ServerClient, shouldContinue: @Sendable () async -> Bool = { true },
    onProgress: @Sendable (Progress) async -> Void = { _ in }
  ) async throws {
    // Segments newer than this may still be open, so they are not known to be all here.
    let moment = Date.now - SegmentStore.openLimit
    let segments = try pending()
    var sent = 0
    for start in stride(from: 0, to: segments.count, by: Self.batch) {
      let group = segments[start..<min(start + Self.batch, segments.count)]
      let missing = try await client.missing(group.map(\.id))
      for segment in group {
        guard await shouldContinue() else { return try save() }
        if missing.contains(segment.id) {
          do { try await client.upload(segment, key: try store.transferKey(of: segment)) } catch {
            try save()
            // One recording the PC refuses must not block every later recording. It stays pending and is retried.
            if case SyncError.rejected(let status) = error, [409, 413, 422].contains(status) { continue }
            if error is CaptureError { continue }
            throw error
          }
        }
        confirmed.insert(segment.id)
        sent += 1
        await onProgress(Progress(sent: sent, total: segments.count))
      }
      try save()
    }
    try await client.reportSent(until: moment)
  }

  private func pending() throws -> [StoredSegment] {
    try store.finishedSegments().filter { !confirmed.contains($0.id) }
  }

  private func save() throws {
    // Expired recordings are gone from the phone, so their confirmations are no longer needed.
    confirmed.formIntersection(try store.segments().map(\.id))
    try JSONEncoder().encode(confirmed).write(to: ledger, options: .atomic)
  }
}

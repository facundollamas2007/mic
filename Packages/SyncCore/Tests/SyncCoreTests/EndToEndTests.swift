import CaptureCore
import CryptoKit
import Foundation
import Testing

@testable import SyncCore

/// Runs against a real local server. `Scripts/test-sync.sh` starts it and passes the pairing links.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MIC_TEST_LINK"] != nil))
struct EndToEndTests {
  private func link(pin: String? = nil) throws -> PairingLink {
    var text = try #require(ProcessInfo.processInfo.environment["MIC_TEST_LINK"])
    if let pin { text = text.replacing(/pin=[0-9a-f]{64}/, with: "pin=\(pin)") }
    return try #require(URL(string: text).flatMap(PairingLink.init))
  }

  private func phone() throws -> (store: SegmentStore, folder: URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
    return (try SegmentStore(directory: folder, wrapper: MasterKeyWrapper(master: .init(size: .bits256))), folder)
  }

  /// The conversation is seeded by the script.
  private func readsNamesAndDeletesAConversation(with client: ServerClient) async throws {
    let day = Date(timeIntervalSince1970: 1_798_545_601.25)
    #expect(try await client.conversations(from: day + 60, to: day + 120).isEmpty)
    let summary = try #require(try await client.conversations(from: day - 60, to: day + 60).first)
    #expect(summary.preview == "hola buenas")
    #expect(abs(summary.startedAt.timeIntervalSince(day)) < 0.001)
    let found = try await client.conversation(summary.id)
    #expect(found.turns.map(\.text) == ["hola", "buenas"])
    #expect(found.analysis == nil)
    #expect(try await client.conversations([found.id, UUID()]).map(\.id) == [found.id], "a missing one is no error")
    #expect(try await client.days(from: day, to: day).isEmpty)
    #expect(try await client.status().waitingSince == nil)
    let named = try await client.name(found.speakers[1], in: found.id, as: "Ana María", isOwner: false)
    #expect(named.speakers.map(\.name) == [nil, "Ana María"])
    await #expect(throws: SyncError.rejected(status: 409)) {
      try await client.name(found.speakers[0], in: found.id, as: "Ana María", isOwner: false)
    }
    try await client.delete(found.id)
    await #expect(throws: SyncError.rejected(status: 404)) { try await client.conversation(found.id) }
  }

  @Test func refusesAnotherCertificateThenPairsAndUploads() async throws {
    let good = try link()
    let impostor = try link(pin: String(repeating: "0", count: 64))
    await #expect(throws: SyncError.wrongServer) { try await ServerClient.pair(impostor, deviceName: "iPhone") }

    let server = try await ServerClient.pair(good, deviceName: "iPhone")
    await #expect(throws: SyncError.pairingRejected) { try await ServerClient.pair(good, deviceName: "iPhone") }

    try await readsNamesAndDeletesAConversation(with: ServerClient(server))

    let (store, folder) = try phone()
    defer { try? FileManager.default.removeItem(at: folder) }
    let ages: [TimeInterval] = [600, 500, 400, 5]
    for age in ages { try await record(seconds: 2, at: .now - age, in: store) }
    func markAsWrittenLongAgo() throws {
      for segment in try store.segments().dropLast() {
        try FileManager.default.setAttributes([.modificationDate: Date.now - 300], ofItemAtPath: segment.url.path)
      }
    }
    // A damaged recording in the middle must not stop the others.
    let damaged = try store.segments()[1]
    var bytes = try Data(contentsOf: damaged.url)
    bytes[bytes.count - 60] ^= 1
    try bytes.write(to: damaged.url)
    try markAsWrittenLongAgo()

    let uploader = Uploader(store: store, ledger: folder.appending(path: "uploaded.json"))
    let client = try ServerClient(server)
    #expect(await client.isReachable())
    #expect(try await uploader.pendingCount() == 3, "the one still being recorded waits")
    try await uploader.run(with: client)
    #expect(try await uploader.pendingCount() == 1)
    #expect(try await client.missing(try store.segments().map(\.id)).count == 2)

    // Deleted on the phone while the PC was away: it is remembered, and the PC erases it before anything else.
    let deleted = try store.segments()[0]
    try await uploader.erase([deleted.id, UUID()])
    try FileManager.default.removeItem(at: deleted.url)
    let reopened = Uploader(store: store, ledger: folder.appending(path: "uploaded.json"))
    try await reopened.run(with: client)
    #expect(try await client.missing([deleted.id]).isEmpty, "it stays known, so it is never asked for again")

    // After losing its notes the phone asks again and sends nothing twice.
    try await uploader.reset()
    try await uploader.run(with: client)
    #expect(try await uploader.pendingCount() == 1)

    let stranger = HomeServer(host: server.host, port: server.port, pin: server.pin, deviceID: UUID(), token: "no")
    await #expect(throws: SyncError.notAuthorized) { try await ServerClient(stranger).missing([]) }
    let absent = HomeServer(host: server.host, port: 1025, pin: server.pin, deviceID: UUID(), token: "no")
    #expect(await (try ServerClient(absent)).isReachable() == false)
  }
}

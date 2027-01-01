import Foundation
import Testing

@testable import SyncCore

@Suite struct ConversationTests {
  /// Literal output of the server, so a change on one side only is noticed.
  static let json = """
    {"schema_version":1,"id":"5f0c1c1e-3b1c-5d0a-8c55-0b7c5a3a9d10","started_at":"2026-12-29T12:00:01.250000Z",
     "updated_at":"2026-12-30T03:00:00Z",
     "seconds":9.5,"speakers":[{"label":"A","name":"Yo","is_owner":true,"is_confirmed":true},
     {"label":"B","name":null,"is_owner":false,"is_confirmed":false}],
     "turns":[{"id":0,"speaker":"A","start_ms":0,"end_ms":900,"text":"Hola","is_uncertain":false},
     {"id":1,"speaker":null,"start_ms":1000,"end_ms":1500,"text":"sí","is_uncertain":true}],
     "gaps":[{"start_ms":2000,"end_ms":5000}],
     "analysis":{"title":"Cuentas","summary":"{A} y {B} hablan.","topics":[],
     "fights":[{"intensity":"leve","trigger":"x","positions":{"A":"y"},"key_points":["z"],"outcome":"w","analysis":"v","turns":[1]}],
     "tasks":[{"text":"Llamar","person":"A","when":"2026-12-30","turns":[0]}],
     "to_discuss":[{"text":"Mudanza","person":null,"when":null,"turns":[0]}],
     "promises":[],"decisions":[],"events":[],"facts":[]}}
    """

  @Test func readsWhatTheServerSends() throws {
    let found = try ContractCoding.decoder.decode(Conversation.self, from: Data(Self.json.utf8))
    #expect(abs(found.startedAt.timeIntervalSince1970 - 1_798_545_601.25) < 0.001)
    #expect(found.speaker(of: found.turns[0])?.isOwner == true)
    #expect(found.speaker(of: found.turns[1]) == nil)
    #expect(found.gaps == [AudioGap(startMs: 2000, endMs: 5000)])
    #expect(found.analysis?.fights.first?.keyPoints == ["z"])
    #expect(found.analysis?.fights.first?.intensity == "leve")
    #expect(found.analysis?.notes(.toDiscuss).map(\.text) == ["Mudanza"])
    #expect(
      found.withNames("{A}, {B}, {Z} y {nadie}") { $0.name ?? "Persona \($0.label)" } == "Yo, Persona B, Z y {nadie}")
    let copy = try ContractCoding.decoder.decode(Conversation.self, from: ContractCoding.encoder.encode(found))
    #expect(copy == found)
  }

  @Test func cacheForgetsWhatTheServerDeleted() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let cache = try ConversationCache(folder: folder)
    let found = try ContractCoding.decoder.decode(Conversation.self, from: Data(Self.json.utf8))
    let summary = ConversationSummary(
      id: found.id, startedAt: found.startedAt, updatedAt: found.updatedAt, seconds: 9.5, speakers: found.speakers,
      preview: "Hola", hasGaps: true)
    try await cache.store([summary])
    try await cache.store(found)
    let reopened = try ConversationCache(folder: folder)
    #expect(await reopened.summaries() == [summary])
    #expect(await reopened.conversation(found.id) == found)
    #expect(await reopened.conversation(found.id)?.isCurrent(summary) == true)
    try await reopened.store([])
    #expect(await reopened.conversation(found.id) == nil)
  }
}

import AVFAudio
import CaptureCore
import CryptoKit
import Foundation
import SyncCore
import Testing

@testable import ConversationCore

/// The whole path on the phone, from recordings to conversations, with invented models.
@Suite struct LocalProcessorTests {
  private let day = Date(timeIntervalSince1970: 1_800_000_000)
  private let mine: [Float] = [1, 0, 0]
  private let hers: [Float] = [0, 1, 0]
  private let folder = FileManager.default.temporaryDirectory.appending(path: "local-\(UUID().uuidString)")
  private let key = SymmetricKey(size: .bits256)

  private func setUp() throws -> (SegmentStore, LocalLibrary) {
    (
      try SegmentStore(directory: folder.appending(path: "audio"), wrapper: MasterKeyWrapper(master: key)),
      try LocalLibrary(folder: folder.appending(path: "library"), key: key)
    )
  }

  /// Ten seconds of audio starting at `minute`. Recordings of one call come from one uninterrupted listening.
  private func record(_ minutes: [Double], in store: SegmentStore, interrupted: Bool = false) async throws {
    let detector = MinuteDetector(voices: minutes.map { ($0 * 60)...($0 * 60 + 1) })
    var pipeline = CapturePipeline(store: store, detector: detector, now: 0)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let last = (minutes.max() ?? 0) * 60 + 20
    // The same second over and over: only the times matter here.
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
    pcm.frameLength = 16_000
    for frame in 0..<16_000 { pcm.floatChannelData?[0][frame] = frame % 2 == 0 ? 0.01 : -0.01 }
    let buffer = AVReadOnlyAudioPCMBuffer(copying: pcm)
    for second in 0..<Int(last) {
      if interrupted, second % 60 == 30 {
        try await pipeline.finish()
        pipeline = CapturePipeline(store: store, detector: nil, now: 0)
        continue
      }
      _ = try await pipeline.consume(buffer, capturedAt: day + Double(second), now: Double(second))
    }
    try await pipeline.finish()
    // As if it had been written when it was recorded.
    for segment in try store.segments() {
      try FileManager.default.setAttributes(
        [.modificationDate: segment.startedAt + 60], ofItemAtPath: segment.url.path)
    }
  }

  private final class MinuteDetector: VoiceDetecting {
    private let voices: [ClosedRange<Double>]
    private var time = 0.0
    init(voices: [ClosedRange<Double>]) { self.voices = voices }
    func probability(in window: [Float]) -> Float {
      defer { time += 0.256 }
      return voices.contains { $0.contains(time) } ? 0.9 : 0.01
    }
  }

  /// What is said in the recording of each minute, one word per second.
  private func models(
    _ script: [Int: [(String, String)]], voices: [String: [Float]] = [:]
  ) -> LocalProcessor.Recognizer {
    let day = day
    return { segments in
      let origin = try #require(segments.first?.startedAt)
      let lines = segments.flatMap { segment -> [(String, String, Range<Double>)] in
        // Recordings start two seconds before the voice.
        let minute = Int((segment.startedAt.timeIntervalSince(day) / 60).rounded())
        let start = segment.startedAt.timeIntervalSince(origin) + 2
        return (script[minute] ?? []).enumerated().map { index, line in
          (line.0, line.1, (start + Double(index))..<(start + Double(index) + 0.9))
        }
      }
      return HeardConversation(
        words: lines.map { .init($0.1, $0.2) }, activity: lines.map { .init($0.0, $0.2) },
        voices: voices.filter { voice in lines.contains { $0.0 == voice.key } })
    }
  }

  @Test func aDayBecomesConversations() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 2, 10], in: store)
    let recognize = models([1: [("A", "hola"), ("B", "buenas")], 2: [("A", "chau")], 10: [("C", "che")]])
    let processor = LocalProcessor(store: store, library: library, recognize: recognize)

    #expect(try await processor.run(now: day + 11 * 60) == 1, "the last one may still be going on")
    #expect(try await processor.run(now: day + 20 * 60) == 1)
    #expect(try await processor.run(now: day + 30 * 60) == 0, "nothing is processed twice")
    let found = await library.conversations()
    #expect(found.map { $0.turns.map(\.text) } == [["che"], ["hola", "buenas", "chau"]])
    #expect(found[1].speakers.map(\.label) == ["A", "B"])
    #expect(found[1].turns[0].startMs == 0)
    #expect(abs(found[1].startedAt.timeIntervalSince(day) - 60) < 1)
    #expect(found[1].gaps.isEmpty, "silence the phone skipped is not lost audio")
    #expect(found[1].analysis == nil)
    #expect(try LocalLibrary(folder: folder.appending(path: "library"), key: key) != nil)
  }

  @Test func lostAudioInsideAConversationIsShown() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 2], in: store, interrupted: true)
    let processor = LocalProcessor(store: store, library: library) { segments in
      let length = segments.last.map { $0.startedAt.timeIntervalSince(segments[0].startedAt) + 5 } ?? 5
      let times = stride(from: 0.0, to: length, by: 1).map { $0..<$0 + 0.5 }
      return HeardConversation(words: times.map { .init("a", $0) }, activity: times.map { .init("A", $0) }, voices: [:])
    }
    try await processor.run(now: day + 3600)
    let gaps = await library.conversations().flatMap(\.gaps)
    #expect(gaps.count <= 1, "a hole of one second is only a seam")
  }

  @Test func aFailureOrAStopLeavesTheRestPending() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    struct Broken: Error {}
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    let later = day + 3600
    await #expect(throws: Broken.self) {
      try await LocalProcessor(store: store, library: library) { _ in throw Broken() }.run(now: later)
    }
    let working = LocalProcessor(
      store: store, library: library, recognize: models([1: [("A", "uno")], 10: [("A", "dos")]]))
    #expect(try await working.backlog(now: later) == .init(ready: 2, stuck: 0))
    #expect(try await working.run(now: later, shouldContinue: { await library.conversations().isEmpty }) == 1)
    #expect(try await working.backlog(now: later).ready == 1)
  }

  @Test func whatAlwaysFailsStopsBeingTriedAndNeverBlocksTheRest() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    struct Broken: Error {}
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    let later = day + 3600
    let first = try #require(try store.segments().first).id
    let recognize = models([10: [("A", "dos")]])
    let processor = LocalProcessor(store: store, library: library) { segments in
      if segments.contains(where: { $0.id == first }) { throw Broken() }
      return try await recognize(segments)
    }
    for _ in 1...3 { await #expect(throws: Broken.self) { try await processor.run(now: later) } }
    #expect(await library.conversations().map { $0.turns[0].text } == ["dos"])
    #expect(try await processor.backlog(now: later) == .init(ready: 0, stuck: 1))
    #expect(try await processor.run(now: later) == 0)
    // It is still counted after the app is closed and opened.
    let reopened = try LocalLibrary(folder: folder.appending(path: "library"), key: key)
    #expect(await reopened.isStuck(first))
    try await library.forgetAttempts()
    #expect(try await processor.backlog(now: later) == .init(ready: 1, stuck: 0))
  }

  @Test func aProblemWithTheModelsDoesNotCondemnTheWholeDay() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    struct Broken: Error {}
    let (store, library) = try setUp()
    try await record([1, 10, 20, 30], in: store)
    let processor = LocalProcessor(store: store, library: library) { _ in throw Broken() }
    for _ in 1...3 { await #expect(throws: Broken.self) { try await processor.run(now: day + 3600) } }
    #expect(try await processor.backlog(now: day + 3600) == .init(ready: 2, stuck: 2))
  }

  @Test func stoppingOnPurposeIsNotAFailure() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1], in: store)
    let later = day + 3600
    let processor = LocalProcessor(store: store, library: library) { _ in throw CancellationError() }
    for _ in 1...4 { await #expect(throws: CancellationError.self) { try await processor.run(now: later) } }
    #expect(try await processor.backlog(now: later) == .init(ready: 1, stuck: 0))
  }

  @Test func whatTheComputerHasIsNotDoneHere() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    let sent: Set = [try #require(try store.segments().first).id]
    let processor = LocalProcessor(
      store: store, library: library, recognize: models([1: [("A", "uno")], 10: [("A", "dos")]]))
    #expect(try await processor.run(skipping: sent, now: day + 3600) == 1)
    #expect(await library.conversations().map { $0.turns[0].text } == ["dos"])
  }

  @Test func namingAVoiceOnceNamesItEverywhereAndSurvivesARestart() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 10, 20], in: store)
    let recognize = models(
      [1: [("A", "hola"), ("B", "buenas")], 10: [("X", "otra"), ("Y", "vez")], 20: [("Z", "nadie")]],
      voices: ["A": mine, "B": hers, "X": [0.1, 0.9, 0], "Y": [0.95, 0.1, 0], "Z": [0, 0, 1]])
    try await LocalProcessor(store: store, library: library, recognize: recognize).run(now: day + 3600)
    let first = try #require(await library.conversations().last)
    _ = try await library.name("A", in: first.id, as: "Yo", isOwner: true)
    let named = try await library.name("B", in: first.id, as: "Ana", isOwner: false)
    #expect(named.speakers.map(\.isConfirmed) == [true, true])
    await #expect(throws: LocalLibrary.LibraryError.nameTaken) {
      try await library.name("B", in: first.id, as: "Yo", isOwner: true)
    }

    let reopened = try LocalLibrary(folder: folder.appending(path: "library"), key: key)
    let all = await reopened.conversations()
    #expect(all[1].speakers.map(\.name) == ["Ana", "Yo"])
    #expect(all[1].speakers.map(\.isConfirmed) == [false, false])
    #expect(all[1].speakers.map(\.isOwner) == [false, true])
    #expect(all[0].speakers.map(\.name) == [nil])
    // A correction wins over the guess.
    _ = try await reopened.name("X", in: all[1].id, as: "Eva", isOwner: false)
    #expect(await reopened.conversation(all[1].id)?.speakers.map(\.name) == ["Eva", "Yo"])
  }

  @Test func aBetterEngineRedoesWhatStillHasAudioAndKeepsTheNames() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    func run(_ text: String, _ voice: [Float]) async throws {
      let recognize = models([1: [("A", text)], 10: [("A", text)]], voices: ["A": voice])
      try await LocalProcessor(store: store, library: library, recognize: recognize).run(now: day + 3600)
    }
    try await run("olá", mine)
    let first = try #require(await library.conversations().last)
    _ = try await library.name("A", in: first.id, as: "Yo", isOwner: true)
    let old = try #require(try store.segments().first)
    try FileManager.default.removeItem(at: old.url)

    let existing = Set(try store.segments().map(\.id))
    try await library.redo(ifOlderThan: 2, existing: existing)
    #expect(await library.conversations().map(\.id) == [first.id], "without audio it cannot be repeated")
    try await run("hola", [0.98, 0.05, 0])
    let all = await library.conversations()
    #expect(all.map { $0.turns[0].text } == ["hola", "olá"])
    #expect(all.map { $0.speakers[0].isOwner } == [true, true])
    try await library.redo(ifOlderThan: 2, existing: existing)
    #expect(await library.conversations().count == 2, "only once")
  }

  @Test func handingOverKeepsThePeopleAndDeletingForgetsThem() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    let recognize = models([1: [("A", "uno")], 10: [("A", "dos")]], voices: ["A": mine])
    try await LocalProcessor(store: store, library: library, recognize: recognize).run(now: day + 3600)
    let all = await library.conversations()
    _ = try await library.name("A", in: all[1].id, as: "Yo", isOwner: true)
    _ = try await library.delete(all[1].id, keepingVoices: true)
    #expect(await library.conversations().map { $0.speakers[0].isOwner } == [true])
    #expect(await library.isProcessed(try #require(try store.segments().first).id), "it is not done again here")
    _ = try await library.delete(all[0].id)
    let reopened = try LocalLibrary(folder: folder.appending(path: "library"), key: key)
    #expect(await reopened.index.people.isEmpty)
    #expect(await reopened.index.examples?.isEmpty ?? true)
  }

  @Test func deletingErasesTextAndTellsWhichAudioGoes() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (store, library) = try setUp()
    try await record([1, 10], in: store)
    let recognize = models([1: [("A", "secreto")], 10: [("A", "otra")]], voices: ["A": mine])
    try await LocalProcessor(store: store, library: library, recognize: recognize).run(now: day + 3600)
    let files = try FileManager.default.contentsOfDirectory(
      at: folder.appending(path: "library"), includingPropertiesForKeys: nil)
    #expect(try files.allSatisfy { try Data(contentsOf: $0).range(of: Data("secreto".utf8)) == nil }, "encrypted")
    let old = try #require(await library.conversations().last)
    let audio = try await library.delete(old.id)
    #expect(audio == [try #require(try store.segments().first).id])
    #expect(await library.conversations().map { $0.turns[0].text } == ["otra"])
    await #expect(throws: LocalLibrary.LibraryError.notFound) { try await library.delete(old.id) }
    #expect(throws: (any Error).self) {
      try LocalLibrary(folder: folder.appending(path: "library"), key: SymmetricKey(size: .bits256))
    }
  }
}

import Foundation
import Testing

@testable import ProcessingCore

@Suite struct RecognitionTests {
  @Test func wordsWithoutTimesAreSpreadInOrder() {
    let words = GuessedTimes.words(in: "hola  que\ntal ", seconds: 6)
    #expect(words.map(\.text) == ["hola", "que", "tal"])
    #expect(words.map(\.when) == [0..<2, 2..<4, 4..<6])
    #expect(GuessedTimes.words(in: " ", seconds: 6).isEmpty)
  }

  @Test func timesSkipWhatWasNotRecorded() {
    var clock = PieceClock()
    clock.add(offset: 0, seconds: 60)
    clock.add(offset: 100, seconds: 30)
    #expect(clock.clipTime(10) == 10)
    #expect(clock.clipTime(65) == 105)
    #expect(clock.clipRanges(50..<70) == [50..<60, 100..<110])
    #expect(clock.clipRanges(70..<80) == [110..<120])
  }

  @Test func cutsWhereItIsQuiet() {
    var samples = [Float](repeating: 0.5, count: 160_000)
    for index in 120_000..<124_800 { samples[index] = 0 }
    let cut = QuietCut.index(in: samples, search: 80_000)
    #expect((120_000..<124_800).contains(cut))
  }

  @Test func fingerprintsUseSpeechWithNobodyElse() {
    func talking(_ speaker: String, _ when: Range<Double>) -> Recognition.Activity {
      .init(speaker: speaker, when: when)
    }
    let spans = CleanSpeech.spans(in: [
      talking("A", 0..<10), talking("B", 4..<6), talking("B", 20..<21), talking("C", 30..<60), talking("A", 61..<65),
    ])
    #expect(spans["A"]?.count == 3)
    #expect(spans["A"]?.allSatisfy { !$0.overlaps(4..<6) } == true)
    #expect(spans["B"] == nil, "too short or mixed with someone else")
    #expect(spans["C"].map { $0.count } == 1)
  }

  @Test func averagesDirectionsNotLoudness() {
    let result = SpeechEngine.average([[10, 0], [0, 1]])
    #expect(abs(result[0] - result[1]) < 0.001)
    #expect(SpeechEngine.average([]).isEmpty)
  }

  @Test func refusesAFileWithAnotherHash() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = ModelStore.File(
      url: try #require(URL(string: "https://huggingface.co/robots.txt")), path: "a/b.bin", bytes: 1, sha256: "00")
    let store = try ModelStore(folder: folder, files: [file])
    #expect(await store.isReady() == false)
    await #expect(throws: (any Error).self) { try await store.download() }
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "a/b.bin").path))
  }
}

/// Uses the real models: `MODELS_FOLDER=<folder> swift test --filter EngineTests`. Downloads 634 MB the first time.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MODELS_FOLDER"] != nil))
struct EngineTests {
  @Test(arguments: [SpeechEngine.Hardware.neuralEngine, .processor])
  func understandsAConversationBetweenThreeVoices(hardware: SpeechEngine.Hardware) async throws {
    let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["MODELS_FOLDER"]))
    let store = try ModelStore(folder: folder)
    if await !store.isReady() { try await store.download() }
    let lines = [
      ("Mónica", "Hola, ¿a qué hora llegan mañana para arreglar el techo de la casa?"),
      ("Grandpa (Español (México))", "Llegan a las ocho de la mañana. No te olvides de dejar la llave con la vecina."),
      ("Mónica", "Perfecto, esta noche paso por su casa y le dejo la llave."),
      ("Eddy (Español (España))", "También necesitan una escalera, porque la última vez vinieron sin nada."),
      ("Grandpa (Español (México))", "Tengo una escalera grande en el garaje, la podemos usar sin problema."),
      ("Mónica", "Muy bien, entonces ya tenemos todo listo para mañana temprano."),
    ]
    var samples: [Float] = []
    for (voice, text) in lines { samples += try speak(text, voice: voice) + [Float](repeating: 0, count: 9600) }
    // Two pieces with ten unrecorded minutes between them.
    let half = QuietCut.index(in: Array(samples[..<(samples.count / 2)]), search: 80_000)
    let (first, second) = (Array(samples[..<half]), Array(samples[half...]))
    let clip = Clip(pieces: [
      .init(offset: 0, samples: { first }), .init(offset: Double(half) / 16_000 + 600, samples: { second }),
    ])

    let clock = ContinuousClock()
    var engine: SpeechEngine?
    let loading = try await clock.measure { engine = try await SpeechEngine(folder: folder, hardware: hardware) }
    var heard: Recognition?
    let working = try await clock.measure { heard = try await engine?.recognize(clip) }
    let result = try #require(heard)
    let seconds = Double(samples.count) / 16_000
    print("\(hardware): load \(loading), \(seconds.rounded()) s of audio in \(working)")
    print(result.words.map(\.text).joined(separator: " "))
    for item in result.activity { print(item.speaker, item.when.lowerBound.rounded(), item.when.upperBound.rounded()) }
    let text = result.words.map { $0.text.lowercased() }.joined(separator: " ")
    for word in ["techo", "vecina", "llave", "escalera", "garaje", "temprano"] { #expect(text.contains(word)) }
    #expect(Set(result.activity.map(\.speaker)).count == 3)
    #expect(result.voices.count >= 2)
    #expect(result.words.contains { $0.when.lowerBound > 600 })
  }

  private func speak(_ text: String, voice: String) throws -> [Float] {
    let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).raw")
    defer { try? FileManager.default.removeItem(at: file) }
    let say = Process()
    say.executableURL = URL(filePath: "/usr/bin/say")
    say.arguments = ["-v", voice, "-o", file.path, "--file-format=WAVE", "--data-format=LEF32@16000", text]
    try say.run()
    say.waitUntilExit()
    let data = try Data(contentsOf: file)
    // The samples follow the "data" mark and its four-byte length.
    let mark = try #require(data.range(of: Data("data".utf8)))
    return data[(mark.upperBound + 4)...].withUnsafeBytes { raw in
      (0..<raw.count / 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
    }
  }
}

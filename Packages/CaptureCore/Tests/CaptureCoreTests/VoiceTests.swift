import AVFAudio
import CryptoKit
import Foundation
import Testing

@testable import CaptureCore

/// Says there is a voice in the seconds it is told, counting from the first window.
private final class ScriptedDetector: VoiceDetecting {
  private let voices: [ClosedRange<Double>]
  private var time = 0.0
  init(_ voices: [ClosedRange<Double>]) { self.voices = voices }

  func probability(in window: [Float]) -> Float {
    defer { time += 0.256 }
    return voices.contains { $0.contains(time) } ? 0.9 : 0.01
  }
}

private final class BrokenDetector: VoiceDetecting {
  func probability(in window: [Float]) throws -> Float { throw CaptureError.voiceDetectorUnavailable }
}

@Suite struct VoiceTests {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  /// Feeds `samples` in the phone's 0.4 s buffers, skipping the ones that start inside `lost`.
  private func record(
    _ samples: [Float], detector: sending (any VoiceDetecting)?, lost: Range<Double>? = nil, drift: Double = 0
  ) async throws -> (segments: [SegmentContents], heard: Double, stored: Double) {
    let folder = FileManager.default.temporaryDirectory.appending(path: "voice-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try SegmentStore(directory: folder, wrapper: MasterKeyWrapper(master: .init(size: .bits256)))
    let pipeline = CapturePipeline(store: store, detector: detector, now: 0)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    for offset in stride(from: 0, to: samples.count, by: 6400) {
      let time = Double(offset) / 16_000
      if lost?.contains(time) == true { continue }
      let part = samples[offset..<min(offset + 6400, samples.count)]
      let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(part.count)))
      pcm.frameLength = pcm.frameCapacity
      pcm.floatChannelData?[0].update(from: Array(part), count: part.count)
      _ = try await pipeline.consume(
        AVReadOnlyAudioPCMBuffer(copying: pcm), capturedAt: start + time * (1 + drift), now: time)
    }
    try await pipeline.finish()
    let seconds = await pipeline.takeSeconds()
    return (try store.segments().map { try store.read($0) }, seconds.heard, seconds.stored)
  }

  private func noise(seconds: Double, level: Float = 0.002) -> [Float] {
    (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -level...level) }
  }

  @Test func keepsVoicesWithMarginAndDropsTheRest() async throws {
    let result = try await record(noise(seconds: 200), detector: ScriptedDetector([60...62, 150...151]))
    #expect(result.segments.count == 2)
    let first = try #require(result.segments.first)
    let begins = first.header.startedAt.timeIntervalSince(start)
    #expect(begins > 57.5 && begins < 58.5, "two seconds from before the voice are kept, starts at \(begins)")
    #expect(begins + first.duration > 71.5, "and ten from after it")
    #expect(abs(result.heard - 200) < 0.01, "silence was listened to, so it is not lost audio")
    #expect(result.stored < 30)
    let since = try #require(result.segments.last?.header.listeningSince)
    #expect(since == start, "nothing was missed between both segments")
  }

  @Test func aHoleInTheAudioIsNotMistakenForSilence() async throws {
    let result = try await record(noise(seconds: 60), detector: ScriptedDetector([0...60]), lost: 20..<30)
    #expect(result.segments.count == 2)
    let last = try #require(result.segments.last?.header)
    #expect(abs(last.startedAt.timeIntervalSince(start) - 30) < 0.5)
    #expect(last.listeningSince == last.startedAt)
  }

  @Test func showsWhatIsBeingHeardRightNow() async throws {
    var live = LiveListening()
    let quiet = [Float](repeating: 0.0003, count: 4096)
    let loud = [Float](repeating: 0.1, count: 4096)
    for index in 0..<50 { live.add(quiet, voice: 0.01, isKept: false, at: start + Double(index)) }
    #expect(live.moments.count == LiveListening.momentsShown)
    #expect(live.lastVoiceAt == nil)
    live.add(loud, voice: 0.9, isKept: true, at: start + 60)
    live.add(quiet, voice: 0.02, isKept: true, at: start + 61)
    #expect(live.lastVoiceAt == start + 60)
    let last = Array(live.moments.suffix(3))
    #expect(last.map(\.hasVoice) == [false, true, false])
    #expect(last[1].level > 0.7 && last[0].level < 0.1)
    #expect(Set(live.moments.map(\.id)).count == live.moments.count)
  }

  /// Real clocks drift about a hundred times less; this is a whole day in a few minutes.
  @Test func clocksDriftingApartAreNotLostAudio() async throws {
    let result = try await record(
      noise(seconds: 900), detector: ScriptedDetector([10...11, 890...891]), drift: 0.003)
    #expect(result.segments.count == 2)
    #expect(result.segments.allSatisfy { $0.header.listeningSince == start })
    let last = try #require(result.segments.last?.header.startedAt.timeIntervalSince(start))
    #expect(abs(last - (888 * 1.003)) < 0.7, "the time follows the clock: \(last)")
  }

  @Test func withoutAWorkingDetectorEverythingIsKept() async throws {
    #expect(try await record(noise(seconds: 30), detector: nil).stored > 29.5)
    #expect(try await record(noise(seconds: 30), detector: BrokenDetector()).stored > 29.5)
  }

  @Test func theRealDetectorIgnoresAQuietRoom() async throws {
    let result = try await record(noise(seconds: 120, level: 0.0005), detector: try SileroVoiceDetector())
    #expect(result.stored < 1, "kept \(result.stored) s")
  }

  /// Isolated words are the hard case: there is no earlier voice holding the gate open for them.
  @Test(arguments: [Float(0.1), 0.01, 0.003])
  func theRealDetectorHearsIsolatedWords(peak: Float) async throws {
    let words = ["Sí", "Bueno", "Vení", "No sé", "Mañana a las ocho"]
    var audio = noise(seconds: 20, level: 0.0003)
    var spoken: [ClosedRange<Double>] = []
    for word in words {
      let voice = try speak(word)
      let loudest = voice.map(abs).max() ?? 1
      let begin = Double(audio.count) / 16_000
      audio += voice.map { $0 / loudest * peak + Float.random(in: -0.0003...0.0003) }
      spoken.append(begin...Double(audio.count) / 16_000)
      audio += noise(seconds: 20, level: 0.0003)
    }
    let result = try await record(audio, detector: try SileroVoiceDetector())
    let kept = result.segments.map { segment -> ClosedRange<Double> in
      let begin = segment.header.startedAt.timeIntervalSince(start)
      return begin...begin + segment.duration
    }
    for (word, when) in zip(words, spoken) {
      #expect(
        kept.contains { $0.lowerBound <= when.lowerBound && $0.upperBound >= when.upperBound }, "lost \"\(word)\"")
    }
    #expect(result.stored < result.heard * 0.75)
  }

  private func speak(_ text: String) throws -> [Float] {
    let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: file) }
    let say = Process()
    say.executableURL = URL(filePath: "/usr/bin/say")
    say.arguments = ["-o", file.path, "--data-format=LEF32@16000", text]
    try say.run()
    say.waitUntilExit()
    let audio = try AVAudioFile(forReading: file)
    let pcm = try #require(
      AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
    try audio.read(into: pcm)
    let samples = Array(UnsafeBufferPointer(start: pcm.floatChannelData?[0], count: Int(pcm.frameLength)))
    // The synthesizer adds silence around the word.
    let first = samples.firstIndex { abs($0) > 0.01 } ?? 0
    let last = samples.lastIndex { abs($0) > 0.01 } ?? samples.count - 1
    return Array(samples[first...last])
  }
}

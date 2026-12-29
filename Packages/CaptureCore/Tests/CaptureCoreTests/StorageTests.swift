import AVFAudio
import CryptoKit
import Foundation
import Testing

@testable import CaptureCore

private func temporaryFolder() -> URL {
  FileManager.default.temporaryDirectory.appending(path: "capture-\(UUID().uuidString)")
}

private func makeStore(_ wrapper: any KeyWrapping = MasterKeyWrapper(master: .init(size: .bits256))) throws
  -> SegmentStore
{
  try SegmentStore(directory: temporaryFolder(), wrapper: wrapper)
}

/// A tone whose pitch changes each second, so lost or reordered audio is noticeable.
private func buffer(rate: Double, channels: UInt32 = 1, from start: Double, seconds: Double) throws
  -> AVReadOnlyAudioPCMBuffer
{
  let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
  let frames = AVAudioFrameCount(rate * seconds)
  let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
  pcm.frameLength = frames
  for channel in 0..<Int(channels) {
    for frame in 0..<Int(frames) {
      let time = start + Double(frame) / rate
      pcm.floatChannelData?[channel][frame] = Float(0.3 * sin(2 * .pi * pitch(at: time) * time))
    }
  }
  return AVReadOnlyAudioPCMBuffer(copying: pcm)
}

private func age(_ segment: StoredSegment, by seconds: TimeInterval) throws {
  try FileManager.default.setAttributes([.modificationDate: Date.now - seconds], ofItemAtPath: segment.url.path)
}

private func pitch(at time: Double) -> Double { 200 + 100 * Double(Int(time) % 5) }

private func measuredPitch(_ samples: ArraySlice<Float>) -> Double {
  let crossings = zip(samples, samples.dropFirst()).count { $0 < 0 && $1 >= 0 }
  return Double(crossings) / (Double(samples.count) / OpusFormat.sampleRate)
}

@Suite struct StorageTests {
  @Test(arguments: [(48_000.0, UInt32(1)), (44_100.0, 2), (16_000.0, 1)])
  func recordsSegmentsThatDecodeToTheSameAudio(rate: Double, channels: UInt32) async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
    let begin = Date(timeIntervalSince1970: 1_800_000_000)
    for step in 0..<650 {
      let time = Double(step) * 0.1
      _ = try await pipeline.consume(
        try buffer(rate: rate, channels: channels, from: time, seconds: 0.1), capturedAt: begin + time, now: time)
    }
    try await pipeline.finish()
    let seconds = await pipeline.takeSeconds()
    #expect(abs(seconds.heard - 65) < 0.001)
    #expect(abs(seconds.stored - 65) < 0.1)

    let segments = try store.segments()
    #expect(segments.count == 2)
    #expect(abs(try #require(segments.first).startedAt.timeIntervalSince(begin)) < 0.01)
    let first = try store.read(try #require(segments.first))
    #expect(first.isComplete)
    let total = try segments.reduce(0) { $0 + (try store.read($1).duration) }
    #expect(abs(total - 65) < 0.1, "stored \(total) s")

    let decoded = try OpusDecoder().decode(first.packets)
    let samples = Array(UnsafeBufferPointer(start: decoded.floatChannelData?[0], count: Int(decoded.frameLength)))
    for second in [0, 7, 33, 58] {
      let middle = Int((Double(second) + 0.25) * OpusFormat.sampleRate)
      #expect(abs(measuredPitch(samples[middle..<middle + 8000]) - pitch(at: Double(second))) < 5)
    }
  }

  @Test func storesAboutTwentyFourKilobitsAndNoReadableAudio() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
    for step in 0..<30 {
      _ = try await pipeline.consume(
        try buffer(rate: 48_000, from: Double(step), seconds: 1),
        capturedAt: Date(timeIntervalSince1970: 1_800_000_000) + Double(step), now: Double(step))
    }
    try await pipeline.finish()
    let segment = try #require(try store.segments().first)
    let bitRate = Double(segment.bytes * 8) / 30
    #expect(bitRate > 10_000 && bitRate < 30_000, "\(bitRate) bps")
    let raw = try Data(contentsOf: segment.url)
    let packets = try store.read(segment).packets
    #expect(packets.filter { $0.count > 16 }.allSatisfy { raw.range(of: $0) == nil })
  }

  /// Regenerates the file the server's tests read, so both sides are checked against the same bytes:
  /// `WRITE_FIXTURE=<folder> swift test --filter writesTheFixtureForTheServer`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["WRITE_FIXTURE"] != nil))
  func writesTheFixtureForTheServer() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
    for step in 0..<3 {
      _ = try await pipeline.consume(
        try buffer(rate: 48_000, from: Double(step), seconds: 1),
        capturedAt: Date(timeIntervalSince1970: 1_800_000_000) + Double(step), now: Double(step))
    }
    try await pipeline.finish()
    let segment = try #require(try store.segments().first)
    let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["WRITE_FIXTURE"]))
    try Data(contentsOf: segment.url).write(to: folder.appending(path: "tone.micseg"))
    let facts: [String: String] = [
      "id": segment.id.uuidString, "key": try store.transferKey(of: segment).base64EncodedString(),
      "packets": String(try store.read(segment).packets.count),
    ]
    try JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys, .prettyPrinted])
      .write(to: folder.appending(path: "tone.json"))
  }

  @Test func transferKeyOpensOnlyItsSegment() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    for age in [150.0, 30] {
      let writer = try SegmentWriter(directory: store.directory, startedAt: .now - age, wrapper: store.wrapper)
      try writer.close(with: [Data(repeating: 1, count: 40)])
    }
    let segments = try store.segments()
    #expect(try store.finishedSegments().isEmpty, "one written just now may be open even if it looks old")
    try age(segments[0], by: 150)
    let keys = try segments.map { try store.transferKey(of: $0) }
    #expect(keys.allSatisfy { $0.count == 32 })
    #expect(Set(keys).count == 2)
    #expect(try store.finishedSegments() == [segments[0]], "a segment that may still be open is never sent")
    #expect(try store.finishedSegments(now: .now + 130) == segments)
  }

  @Test func anotherKeyCannotRead() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let writer = try SegmentWriter(directory: store.directory, startedAt: .now, wrapper: store.wrapper)
    try writer.close(with: [Data(repeating: 7, count: 40)])
    let stranger = try SegmentStore(
      directory: store.directory, wrapper: MasterKeyWrapper(master: .init(size: .bits256)))
    let segment = try #require(try stranger.segments().first)
    #expect(throws: CaptureError.corruptSegment) { try stranger.read(segment) }
  }

  @Test func detectsEditsAndSurvivesACrash() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let writer = try SegmentWriter(directory: store.directory, startedAt: .now, wrapper: store.wrapper)
    for value in 0..<5 { try writer.append([Data(repeating: UInt8(value), count: 60)]) }
    try writer.close()
    let segment = try #require(try store.segments().first)
    let intact = try Data(contentsOf: segment.url)
    #expect(try store.read(segment).isComplete)

    // Cut at every position after the header: either whole records come back or, in the header, it is rejected.
    for cut in stride(from: intact.count - 1, to: intact.count - 300, by: -7) {
      try intact.prefix(cut).write(to: segment.url)
      let partial = try store.read(segment)
      #expect(!partial.isComplete)
      #expect(partial.packets == (0..<partial.packets.count).map { Data(repeating: UInt8($0), count: 60) })
    }
    for position in stride(from: 10, to: intact.count, by: 11) {
      var edited = intact
      edited[position] ^= 0x01
      try edited.write(to: segment.url)
      guard let read = try? store.read(segment) else { continue }
      // A changed length can only look like a cut: what comes back is always an untouched prefix.
      #expect(!read.isComplete)
      #expect(read.packets == (0..<read.packets.count).map { Data(repeating: UInt8($0), count: 60) })
    }
    try (intact + Data([0])).write(to: segment.url)
    #expect(throws: CaptureError.corruptSegment) { try store.read(segment) }
  }

  @Test func deletesTheMinutesOfAConversation() throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for minute in 0..<6 {
      let writer = try SegmentWriter(
        directory: store.directory, startedAt: start + Double(minute) * 60, wrapper: store.wrapper)
      try writer.close(with: [Data(repeating: 1, count: 40)])
    }
    try store.deleteSegments(overlapping: DateInterval(start: start + 90, end: start + 200))
    #expect(try store.segments().map { $0.startedAt.timeIntervalSince(start) } == [0, 240, 300])
  }

  @Test func deletesOnlyExpiredRecordingsAndExportsTheRest() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for age in [10.0, 8, 1] {
      let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
      _ = try await pipeline.consume(
        try buffer(rate: 48_000, from: 0, seconds: 2), capturedAt: now - age * 86_400, now: 0)
      try await pipeline.finish()
    }
    try Data("keep".utf8).write(to: store.directory.appending(path: "notes.txt"))
    #expect(try store.deleteSegments(before: now - 7 * 86_400) == 2)
    let left = try store.segments()
    #expect(left.map(\.startedAt) == [now - 86_400])
    #expect(FileManager.default.fileExists(atPath: store.directory.appending(path: "notes.txt").path))

    let output = store.directory.appending(path: "export.m4a")
    try store.export(left, to: output)
    let exported = try AVAudioFile(forReading: output)
    #expect(abs(Double(exported.length) / exported.fileFormat.sampleRate - 2) < 0.2)
    #expect(throws: CaptureError.nothingToExport) { try store.export([], to: output) }
  }

  @Test func aStorageFailureStartsANewSegment() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
    let second = try buffer(rate: 48_000, from: 0, seconds: 1)
    try FileManager.default.removeItem(at: store.directory)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    await #expect(throws: (any Error).self) { try await pipeline.consume(second, capturedAt: start, now: 1) }
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    for step in 1..<4 { _ = try await pipeline.consume(second, capturedAt: start + Double(step), now: Double(step)) }
    try await pipeline.finish()
    let segments = try store.segments()
    #expect(segments.count == 1)
    let contents = try store.read(try #require(segments.first))
    #expect(contents.isComplete)
    #expect(abs(contents.duration - 3) < 0.1)
  }

  @Test func deadMicrophoneIsReportedThroughThePipeline() async throws {
    let store = try makeStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let zeros = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
    zeros.frameLength = 48_000
    zeros.floatChannelData?[0].update(repeating: 0, count: 48_000)
    let silent = AVReadOnlyAudioPCMBuffer(copying: zeros)
    var verdicts: [SignalMonitor.Verdict?] = []
    for second in 1...4 { verdicts.append(try await pipeline.consume(silent, capturedAt: .now, now: Double(second))) }
    #expect(verdicts == [nil, nil, .lost(.silentInput), nil])
    #expect(await pipeline.takeSeconds().heard == 0, "zeros must not count as recorded time")
  }
}

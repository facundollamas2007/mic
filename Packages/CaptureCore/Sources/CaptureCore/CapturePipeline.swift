import AVFAudio
import Foundation

/// Compresses, encrypts and stores microphone buffers, and reports whether they carry real audio.
public actor CapturePipeline {
  public static let segmentSeconds: TimeInterval = 60

  private let store: SegmentStore
  private var monitor: SignalMonitor
  private var encoder: OpusEncoder?
  private var inputFormat: AVAudioFormat?
  private var writer: SegmentWriter?
  private var pending: [Data] = []
  private var secondsSinceReport: TimeInterval = 0

  private static let packetsPerRecord = Int(OpusFormat.sampleRate) / OpusFormat.framesPerPacket

  public init(store: SegmentStore, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    self.store = store
    monitor = SignalMonitor(now: now)
  }

  /// Call before each engine start, so the previous run does not count as a stall or as a recovery.
  public func prepare(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    monitor = SignalMonitor(now: now)
  }

  /// Stores one buffer. `capturedAt` is when its first sample was recorded.
  public func consume(
    _ source: AVReadOnlyAudioPCMBuffer, capturedAt: Date,
    now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) throws -> SignalMonitor.Verdict? {
    do { return try store(AVAudioPCMBuffer(copying: source), capturedAt: capturedAt, now: now) } catch {
      // A half-written record makes everything after it unreadable, so never continue the same file.
      writer = nil
      encoder = nil
      inputFormat = nil
      pending = []
      throw error
    }
  }

  private func store(
    _ buffer: AVAudioPCMBuffer, capturedAt: Date, now: TimeInterval
  ) throws -> SignalMonitor.Verdict? {
    guard buffer.frameLength > 0 else { return nil }
    let seconds = Double(buffer.frameLength) / buffer.format.sampleRate

    if inputFormat != buffer.format {
      try closeSegment()
      encoder = try OpusEncoder(inputFormat: buffer.format)
      inputFormat = buffer.format
    }
    let writer = try writer ?? openSegment(at: capturedAt)
    pending += try encoder?.encode(buffer) ?? []
    if pending.count >= Self.packetsPerRecord {
      try writer.append(pending)
      pending = []
    }
    let isDigitalSilence = buffer.isDigitalSilence
    // A dead microphone also delivers buffers; counting them would hide the loss.
    if !isDigitalSilence { secondsSinceReport += seconds }
    if Double(writer.packetCount * OpusFormat.framesPerPacket) / OpusFormat.sampleRate >= Self.segmentSeconds {
      try closeSegment()
    }
    return monitor.received(seconds: seconds, isDigitalSilence: isDigitalSilence, now: now)
  }

  public func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SignalMonitor.Verdict? {
    monitor.tick(now: now)
  }

  /// Seconds of real audio stored since the previous call.
  public func takeRecordedSeconds() -> TimeInterval {
    defer { secondsSinceReport = 0 }
    return secondsSinceReport
  }

  public func finish() throws { try closeSegment() }

  private func openSegment(at date: Date) throws -> SegmentWriter {
    let new = try SegmentWriter(directory: store.directory, startedAt: date, wrapper: store.wrapper)
    writer = new
    return new
  }

  private func closeSegment() throws {
    guard let writer else { return }
    self.writer = nil
    let tail = pending + (try encoder?.finish() ?? [])
    pending = []
    encoder = try inputFormat.map(OpusEncoder.init)
    try writer.close(with: tail)
  }
}

extension AVAudioPCMBuffer {
  /// True when every sample is exactly zero, which a working microphone never produces.
  var isDigitalSilence: Bool {
    let list = mutableAudioBufferList
    let count = Int(list.pointee.mNumberBuffers)
    return withUnsafePointer(to: &list.pointee.mBuffers) { first in
      UnsafeBufferPointer(start: first, count: count).allSatisfy { buffer in
        guard let data = buffer.mData else { return true }
        return UnsafeRawBufferPointer(start: data, count: Int(buffer.mDataByteSize)).allSatisfy { $0 == 0 }
      }
    }
  }
}

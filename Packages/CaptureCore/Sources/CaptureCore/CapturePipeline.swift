import AVFAudio
import Foundation

/// Keeps the audio in which someone talks, compressed and encrypted, and reports whether the microphone works.
public actor CapturePipeline {
  public static let segmentSeconds: TimeInterval = 60
  private static let window = SileroVoiceDetector.windowFrames
  private static let windowSeconds = Double(window) / OpusFormat.sampleRate
  private static let packetsPerRecord = Int(OpusFormat.sampleRate) / OpusFormat.framesPerPacket
  /// Buffers arrive with some jitter. A bigger jump means audio is missing between two of them.
  private static let maximumJump: TimeInterval = 1

  private let store: SegmentStore
  /// Nil keeps everything: without a working detector, storing silence is better than losing voices.
  private var detector: (any VoiceDetecting)?
  private var monitor: SignalMonitor
  private var gate = VoiceGate()

  private var resampler: Resampler?
  private var inputFormat: AVAudioFormat?
  /// Samples not yet decided about, and when the first of them was captured.
  private var samples: [Float] = []
  private var samplesStart = Date.distantPast
  /// The last silent windows, in case the next one brings a voice.
  private var lead: [[Float]] = []
  private var listeningSince: Date?

  private var encoder: OpusEncoder?
  private var writer: SegmentWriter?
  private var packets: [Data] = []
  public private(set) var live = LiveListening()
  private var heardSeconds: TimeInterval = 0
  private var storedSeconds: TimeInterval = 0

  public init(
    store: SegmentStore, detector: sending (any VoiceDetecting)?,
    now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) {
    self.store = store
    self.detector = detector
    monitor = SignalMonitor(now: now)
  }

  /// Call before each engine start, so the previous run does not count as a stall or as a recovery.
  public func prepare(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    monitor = SignalMonitor(now: now)
  }

  /// Takes one buffer. `capturedAt` is when its first sample was recorded.
  public func consume(
    _ source: AVReadOnlyAudioPCMBuffer, capturedAt: Date,
    now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) throws -> SignalMonitor.Verdict? {
    let buffer = AVAudioPCMBuffer(copying: source)
    guard buffer.frameLength > 0 else { return nil }
    do { try take(buffer, capturedAt: capturedAt) } catch {
      reset()
      throw error
    }
    let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
    let isDigitalSilence = buffer.isDigitalSilence
    // A dead microphone also delivers buffers; counting them would hide the loss.
    if !isDigitalSilence { heardSeconds += seconds }
    return monitor.received(seconds: seconds, isDigitalSilence: isDigitalSilence, now: now)
  }

  public func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SignalMonitor.Verdict? {
    monitor.tick(now: now)
  }

  /// Seconds listened to and seconds kept since the previous call.
  public func takeSeconds() -> (heard: TimeInterval, stored: TimeInterval) {
    defer { (heardSeconds, storedSeconds) = (0, 0) }
    return (heardSeconds, storedSeconds)
  }

  /// Closes the current segment. What was only being remembered in case a voice followed is forgotten.
  public func finish() throws {
    defer { reset() }
    if writer != nil { try write(samples) }
    try closeSegment()
  }

  private func reset() {
    // After a failed write the file can end in half a record, which makes everything after it unreadable. It
    // must never be continued.
    writer = nil
    encoder = nil
    packets = []
    live.moments = []
    samples = []
    lead = []
    gate = VoiceGate()
    listeningSince = nil
    resampler = nil
    inputFormat = nil
  }

  private func take(_ buffer: AVAudioPCMBuffer, capturedAt: Date) throws {
    let expected = samplesStart + Double(samples.count) / OpusFormat.sampleRate
    let difference = capturedAt.timeIntervalSince(expected)
    let hasJumped = abs(difference) > Self.maximumJump
    if listeningSince != nil, hasJumped || inputFormat != buffer.format { try finish() }
    if listeningSince == nil {
      listeningSince = capturedAt
      samplesStart = capturedAt
      inputFormat = buffer.format
      resampler = try Resampler(inputFormat: buffer.format)
    } else {
      // The audio clock and the phone's clock drift apart slowly. Follow it, or after hours it would look like a jump.
      samplesStart += difference * 0.05
    }
    samples += try resampler?.samples(from: buffer) ?? []

    while samples.count >= Self.window {
      let window = Array(samples.prefix(Self.window))
      try decide(window, start: samplesStart)
      samples.removeFirst(Self.window)
      samplesStart += Self.windowSeconds
    }
  }

  private func decide(_ window: [Float], start: Date) throws {
    let voice = probability(in: window)
    let isKept = gate.shouldKeep(probability: voice)
    live.add(window, voice: voice, isKept: isKept, at: start)
    guard isKept else {
      try closeSegment()
      lead.append(window)
      if lead.count > VoiceGate.leadWindows { lead.removeFirst() }
      return
    }
    if writer == nil {
      writer = try SegmentWriter(
        directory: store.directory, startedAt: start - Double(lead.count) * Self.windowSeconds,
        listeningSince: listeningSince, wrapper: store.wrapper)
      encoder = try OpusEncoder()
    }
    try write(lead.flatMap(\.self) + window)
    lead = []
    let written = Double((writer?.packetCount ?? 0) * OpusFormat.framesPerPacket) / OpusFormat.sampleRate
    if written >= Self.segmentSeconds { try closeSegment() }
  }

  private func probability(in window: [Float]) -> Float {
    guard let detector else { return 1 }
    if let found = try? detector.probability(in: window) { return found }
    self.detector = nil
    return 1
  }

  private func write(_ samples: [Float]) throws {
    packets += try encoder?.encode(samples) ?? []
    storedSeconds += Double(samples.count) / OpusFormat.sampleRate
    if packets.count >= Self.packetsPerRecord {
      try writer?.append(packets)
      packets = []
    }
  }

  private func closeSegment() throws {
    guard let writer else { return }
    self.writer = nil
    let tail = packets + (try encoder?.finish() ?? [])
    packets = []
    encoder = nil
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

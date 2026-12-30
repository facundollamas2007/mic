import AVFAudio
import Foundation

public struct StoredSegment: Identifiable, Equatable, Sendable {
  public let id: UUID
  public let url: URL
  public let startedAt: Date
  public let bytes: Int
}

/// Owns the folder of encrypted recordings: creating, listing, reading, exporting and deleting them.
public struct SegmentStore: Sendable {
  static let fileExtension = "micseg"
  /// A segment lasts about a minute, so one older than this is no longer being written.
  public static let openLimit: TimeInterval = 2 * CapturePipeline.segmentSeconds

  /// The content is already encrypted, so this class only needs to allow writing with the screen locked.
  static var writingOptions: Data.WritingOptions {
    #if os(iOS)
      [.completeFileProtectionUntilFirstUserAuthentication]
    #else
      []
    #endif
  }

  public let directory: URL
  let wrapper: any KeyWrapping

  public init(directory: URL, wrapper: any KeyWrapping) throws {
    self.directory = directory
    self.wrapper = wrapper
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var folder = directory
    try folder.setResourceValues(values)
  }

  public func segments() throws -> [StoredSegment] {
    try FileManager.default
      .contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
      .filter { $0.pathExtension == Self.fileExtension }
      .compactMap { url in
        let name = url.deletingPathExtension().lastPathComponent
        guard let dash = name.firstIndex(of: "-"), let stamp = Double(name[..<dash]),
          let id = UUID(uuidString: String(name[name.index(after: dash)...]))
        else { return nil }
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return StoredSegment(id: id, url: url, startedAt: Date(timeIntervalSince1970: stamp / 1000), bytes: bytes)
      }
      .sorted { $0.startedAt < $1.startedAt }
  }

  public func read(_ segment: StoredSegment) throws -> SegmentContents {
    try SegmentReader.read(segment.url, wrapper: wrapper)
  }

  /// Segments nothing is writing to any more, oldest first.
  public func finishedSegments(now: Date = .now) throws -> [StoredSegment] {
    // A segment is closed after a minute, so one started and last written over two minutes ago is finished or
    // was cut by a crash. Both dates are needed: the clock can jump while a segment is open.
    try segments().filter { segment in
      let written = try segment.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      return min(now.timeIntervalSince(segment.startedAt), now.timeIntervalSince(written ?? now)) > Self.openLimit
    }
  }

  /// The one-time key of a segment, to hand it to the paired PC over an authenticated connection.
  public func transferKey(of segment: StoredSegment) throws -> Data {
    let handle = try FileHandle(forReadingFrom: segment.url)
    defer { try? handle.close() }
    let start = try handle.read(upToCount: SegmentCoding.magic.count + 4 + SegmentCoding.maximumHeader) ?? Data()
    let header = try SegmentReader.header(in: start).header
    return try wrapper.unwrap(header.wrappedKey, segment: header.id).withUnsafeBytes { Data($0) }
  }

  /// The recorded audio, at 16 kHz mono.
  public func samples(of segment: StoredSegment) throws -> [Float] {
    let packets = try read(segment).packets
    guard !packets.isEmpty else { return [] }
    let buffer = try OpusDecoder().decode(packets)
    guard let channel = buffer.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }

  @discardableResult
  public func deleteSegments(before date: Date) throws -> Int {
    let expired = try segments().filter { $0.startedAt < date }
    for segment in expired { try FileManager.default.removeItem(at: segment.url) }
    return expired.count
  }

  /// Deletes every segment that may hold audio of that period, whole minutes included.
  public func deleteSegments(overlapping period: DateInterval) throws {
    let first = period.start - CapturePipeline.segmentSeconds
    for segment in try segments() where segment.startedAt > first && segment.startedAt < period.end {
      try FileManager.default.removeItem(at: segment.url)
    }
  }

  /// Writes decrypted audio to `url` as M4A. The caller must delete the file once it has been shared.
  public func export(_ segments: [StoredSegment], to url: URL) throws {
    guard !segments.isEmpty else { throw CaptureError.nothingToExport }
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: OpusFormat.sampleRate, AVNumberOfChannelsKey: 1,
      AVEncoderBitRateKey: 48_000,
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    for segment in segments {
      let packets = try read(segment).packets
      guard !packets.isEmpty else { continue }
      try file.write(from: try OpusDecoder().decode(packets))
    }
    guard file.length > 0 else { throw CaptureError.nothingToExport }
  }
}

import AVFAudio
import Foundation

public struct StoredSegment: Identifiable, Equatable, Sendable {
  public let id: String
  public let url: URL
  public let startedAt: Date
  public let bytes: Int
}

/// Owns the folder of encrypted recordings: creating, listing, reading, exporting and deleting them.
public struct SegmentStore: Sendable {
  static let fileExtension = "micseg"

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
        guard let stamp = name.split(separator: "-").first.flatMap({ Double($0) }) else { return nil }
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return StoredSegment(
          id: name, url: url, startedAt: Date(timeIntervalSince1970: stamp / 1000), bytes: bytes)
      }
      .sorted { $0.startedAt < $1.startedAt }
  }

  public func read(_ segment: StoredSegment) throws -> SegmentContents {
    try SegmentReader.read(segment.url, wrapper: wrapper)
  }

  @discardableResult
  public func deleteSegments(before date: Date) throws -> Int {
    let expired = try segments().filter { $0.startedAt < date }
    for segment in expired { try FileManager.default.removeItem(at: segment.url) }
    return expired.count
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

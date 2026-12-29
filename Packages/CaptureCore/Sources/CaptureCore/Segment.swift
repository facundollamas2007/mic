import CryptoKit
import Foundation

/// An encrypted stretch of audio, about a minute long.
///
/// Layout: magic, header length, JSON header, then records of `length + AES-GCM box`. Each record holds
/// about one second and is authenticated with the header and its position, so a crash loses at most a
/// second and edits, reordering or truncation are detected.
public struct SegmentHeader: Codable, Equatable, Sendable {
  public static let currentVersion = 1

  public let version: Int
  public let id: UUID
  public let startedAt: Date
  /// Since when the microphone was heard without a break. If that is before the previous segment ended, the time
  /// between them was silence; otherwise audio was lost. Missing in the first recordings.
  public let listeningSince: Date?
  public let sampleRate: Double
  public let framesPerPacket: Int
  let wrappedKey: Data
}

public struct SegmentContents: Sendable {
  public let header: SegmentHeader
  public let packets: [Data]
  /// False when the app died while writing: the audio is valid up to the cut.
  public let isComplete: Bool

  public var duration: TimeInterval {
    Double(packets.count * header.framesPerPacket) / header.sampleRate
  }
}

enum SegmentCoding {
  static let magic = Data("MICSEG".utf8)
  static let maximumRecord = 1 << 20
  static let maximumHeader = 4096

  static func authenticatedData(header: Data, index: Int, isLast: Bool) -> Data {
    var data = Data(SHA256.hash(data: header))
    data.append(bigEndian: UInt32(index))
    data.append(isLast ? 1 : 0)
    return data
  }

  static func pack(_ packets: [Data]) -> Data {
    packets.reduce(into: Data()) { result, packet in
      result.append(bigEndian: UInt32(packet.count))
      result.append(packet)
    }
  }

  static func unpack(_ data: Data) throws -> [Data] {
    var reader = ByteReader(data)
    var packets: [Data] = []
    while !reader.isAtEnd {
      guard let packet = reader.readBlock(limit: maximumRecord) else { throw CaptureError.corruptSegment }
      packets.append(packet)
    }
    return packets
  }
}

/// Appends encrypted records to one file. Not thread safe: owned by `CapturePipeline`.
final class SegmentWriter {
  let header: SegmentHeader
  let url: URL
  private(set) var packetCount = 0

  private let key = SymmetricKey(size: .bits256)
  private let headerData: Data
  private let handle: FileHandle
  private var recordIndex = 0

  init(directory: URL, startedAt: Date, listeningSince: Date? = nil, wrapper: any KeyWrapping) throws {
    let id = UUID()
    header = SegmentHeader(
      version: SegmentHeader.currentVersion, id: id, startedAt: startedAt, listeningSince: listeningSince,
      sampleRate: OpusFormat.sampleRate,
      framesPerPacket: OpusFormat.framesPerPacket, wrappedKey: try wrapper.wrap(key, segment: id))
    headerData = try JSONEncoder().encode(header)
    let milliseconds = Int64((startedAt.timeIntervalSince1970 * 1000).rounded())
    url = directory.appending(path: "\(milliseconds)-\(id.uuidString).\(SegmentStore.fileExtension)")

    var prefix = SegmentCoding.magic
    prefix.append(bigEndian: UInt32(headerData.count))
    prefix.append(headerData)
    try prefix.write(to: url, options: SegmentStore.writingOptions)
    handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
  }

  func append(_ packets: [Data]) throws {
    guard !packets.isEmpty else { return }
    try write(packets, isLast: false)
    packetCount += packets.count
  }

  func close(with packets: [Data] = []) throws {
    defer { try? handle.close() }
    try write(packets, isLast: true)
    packetCount += packets.count
    try handle.synchronize()
  }

  private func write(_ packets: [Data], isLast: Bool) throws {
    let context = SegmentCoding.authenticatedData(header: headerData, index: recordIndex, isLast: isLast)
    let box = try AES.GCM.seal(SegmentCoding.pack(packets), using: key, authenticating: context)
    guard let sealed = box.combined else { throw CaptureError.corruptSegment }
    var record = Data([isLast ? 1 : 0])
    record.append(bigEndian: UInt32(sealed.count))
    record.append(sealed)
    try handle.write(contentsOf: record)
    recordIndex += 1
  }
}

enum SegmentReader {
  static func header(in data: Data) throws -> (header: SegmentHeader, raw: Data, rest: ByteReader) {
    var reader = ByteReader(data)
    guard reader.read(SegmentCoding.magic.count) == SegmentCoding.magic,
      let raw = reader.readBlock(limit: SegmentCoding.maximumHeader),
      let header = try? JSONDecoder().decode(SegmentHeader.self, from: raw)
    else { throw CaptureError.notASegment }
    guard header.version == SegmentHeader.currentVersion else {
      throw CaptureError.unsupportedSegmentVersion(header.version)
    }
    return (header, raw, reader)
  }

  static func read(_ url: URL, wrapper: any KeyWrapping) throws -> SegmentContents {
    let (header, headerData, rest) = try header(in: try Data(contentsOf: url))
    var reader = rest
    let key = try wrapper.unwrap(header.wrappedKey, segment: header.id)

    var packets: [Data] = []
    var index = 0
    var isComplete = false
    // A partial record at the end is what a crash leaves behind. Anything else that fails is tampering.
    while !isComplete, let flag = reader.read(1)?.first,
      let sealed = reader.readBlock(limit: SegmentCoding.maximumRecord)
    {
      isComplete = flag == 1
      let context = SegmentCoding.authenticatedData(header: headerData, index: index, isLast: isComplete)
      do {
        let plain = try AES.GCM.open(try .init(combined: sealed), using: key, authenticating: context)
        packets += try SegmentCoding.unpack(plain)
      } catch { throw CaptureError.corruptSegment }
      index += 1
    }
    if isComplete, !reader.isAtEnd { throw CaptureError.corruptSegment }
    return SegmentContents(header: header, packets: packets, isComplete: isComplete)
  }
}

struct ByteReader {
  private let data: Data
  private var offset: Data.Index

  init(_ data: Data) {
    self.data = data
    offset = data.startIndex
  }

  var isAtEnd: Bool { offset == data.endIndex }

  mutating func read(_ count: Int) -> Data? {
    guard count >= 0, data.endIndex - offset >= count else { return nil }
    defer { offset += count }
    return Data(data[offset..<offset + count])
  }

  mutating func readBlock(limit: Int) -> Data? {
    guard let length = read(4)?.reduce(0, { $0 << 8 | Int($1) }), length <= limit else { return nil }
    return read(length)
  }
}

extension Data {
  mutating func append(bigEndian value: UInt32) {
    append(contentsOf: Swift.withUnsafeBytes(of: value.bigEndian) { Array($0) })
  }
}

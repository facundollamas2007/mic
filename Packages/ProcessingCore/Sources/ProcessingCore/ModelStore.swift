import CryptoKit
import Foundation

/// The speech models on this device: what they are, downloading them once, and checking they are the right ones.
///
/// Only models come from the internet. Nothing recorded is ever sent.
public actor ModelStore {
  struct File: Decodable, Sendable {
    let url: URL
    let path: String
    let bytes: Int
    let sha256: String
  }

  public struct Progress: Equatable, Sendable {
    public let done: Int
    public let total: Int
    public var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
  }

  public nonisolated let folder: URL
  private let files: [File]
  private let session: URLSession

  public init(folder: URL) throws {
    guard let list = Bundle.module.url(forResource: "models", withExtension: "json") else {
      throw ProcessingError.modelsUnavailable
    }
    try self.init(folder: folder, files: JSONDecoder().decode([File].self, from: Data(contentsOf: list)))
  }

  init(folder: URL, files: [File]) throws {
    self.folder = folder
    self.files = files
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var copy = folder
    try copy.setResourceValues(values)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.allowsCellularAccess = false
    configuration.waitsForConnectivity = false
    session = URLSession(configuration: configuration)
  }

  public nonisolated var totalBytes: Int { files.reduce(0) { $0 + $1.bytes } }

  /// Every file was checked when it was saved, so its size is enough here.
  public func isReady() -> Bool { files.allSatisfy(isPresent) }

  /// Downloads what is missing. It can be stopped and repeated: finished files are kept.
  public func download(onProgress: @Sendable (Progress) async -> Void = { _ in }) async throws {
    var done = files.filter(isPresent).reduce(0) { $0 + $1.bytes }
    await onProgress(Progress(done: done, total: totalBytes))
    for file in files where !isPresent(file) {
      let (temporary, response) = try await session.download(from: file.url)
      defer { try? FileManager.default.removeItem(at: temporary) }
      guard (response as? HTTPURLResponse)?.statusCode == 200, try Self.hash(of: temporary) == file.sha256 else {
        throw ProcessingError.damagedModel(file.path)
      }
      let target = folder.appending(path: file.path)
      try FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: target)
      try FileManager.default.moveItem(at: temporary, to: target)
      done += file.bytes
      await onProgress(Progress(done: done, total: totalBytes))
    }
  }

  public func delete() throws {
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
      try FileManager.default.removeItem(at: folder.appending(path: name))
    }
  }

  private func isPresent(_ file: File) -> Bool {
    let path = folder.appending(path: file.path).path
    return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) == file.bytes
  }

  /// Read in pieces: the biggest file does not fit comfortably in the memory of a phone that is also recording.
  private static func hash(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty { hash.update(data: piece) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

public enum ProcessingError: Error, Equatable, Sendable {
  case modelsUnavailable
  case damagedModel(String)
  case busy
}

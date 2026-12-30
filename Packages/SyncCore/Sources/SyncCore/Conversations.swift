import Foundation

/// Mirror of `Server/src/mic_server/contract.py`. Change both together.
public struct Speaker: Codable, Hashable, Sendable, Identifiable {
  public let label: String
  public let name: String?
  public let isOwner: Bool
  public let isConfirmed: Bool
  public var id: String { label }

  public init(label: String, name: String? = nil, isOwner: Bool = false, isConfirmed: Bool = false) {
    self.label = label
    self.name = name
    self.isOwner = isOwner
    self.isConfirmed = isConfirmed
  }
}

public struct Turn: Codable, Hashable, Sendable, Identifiable {
  public let id: Int
  public let speaker: String?
  public let startMs: Int
  public let endMs: Int
  public let text: String
  public let isUncertain: Bool

  public init(id: Int, speaker: String?, startMs: Int, endMs: Int, text: String, isUncertain: Bool) {
    self.id = id
    self.speaker = speaker
    self.startMs = startMs
    self.endMs = endMs
    self.text = text
    self.isUncertain = isUncertain
  }
}

public struct AudioGap: Codable, Hashable, Sendable {
  public let startMs: Int
  public let endMs: Int

  public init(startMs: Int, endMs: Int) {
    self.startMs = startMs
    self.endMs = endMs
  }
}

/// Results of a future AI. Nothing produces them yet.
public struct Analysis: Codable, Hashable, Sendable {
  public struct Topic: Codable, Hashable, Sendable {
    public let title: String
    public let summary: String
    public let turns: [Int]
  }
  public struct Task: Codable, Hashable, Sendable {
    public let text: String
    public let due: String?
    public let turns: [Int]
  }
  public struct Fight: Codable, Hashable, Sendable {
    public let trigger: String
    public let positions: [String: String]
    public let keyPoints: [String]
    public let outcome: String
    public let turns: [Int]
  }

  public let topics: [Topic]
  public let tasks: [Task]
  public let fights: [Fight]
}

public struct ConversationSummary: Codable, Hashable, Sendable, Identifiable {
  public let id: UUID
  public let startedAt: Date
  public let updatedAt: Date
  public let seconds: Double
  public let speakers: [Speaker]
  public let preview: String
  public let hasGaps: Bool

  public var interval: DateInterval { DateInterval(start: startedAt, duration: max(0, seconds)) }
}

public struct Conversation: Codable, Hashable, Sendable, Identifiable {
  public let id: UUID
  public let startedAt: Date
  public let updatedAt: Date
  public let seconds: Double
  public let speakers: [Speaker]
  public let turns: [Turn]
  public let gaps: [AudioGap]
  public let analysis: Analysis?

  public init(
    id: UUID, startedAt: Date, updatedAt: Date, seconds: Double, speakers: [Speaker], turns: [Turn], gaps: [AudioGap],
    analysis: Analysis? = nil
  ) {
    self.id = id
    self.startedAt = startedAt
    self.updatedAt = updatedAt
    self.seconds = seconds
    self.speakers = speakers
    self.turns = turns
    self.gaps = gaps
    self.analysis = analysis
  }

  public var summary: ConversationSummary {
    let text = turns.prefix(20).map(\.text).joined(separator: " ")
    return ConversationSummary(
      id: id, startedAt: startedAt, updatedAt: updatedAt, seconds: seconds, speakers: speakers,
      preview: String(text.prefix(140)), hasGaps: !gaps.isEmpty)
  }

  public var interval: DateInterval { DateInterval(start: startedAt, duration: seconds) }

  /// Whether this copy is what the server has now.
  public func isCurrent(_ summary: ConversationSummary) -> Bool {
    // Copies on disk keep milliseconds only.
    abs(updatedAt.timeIntervalSince(summary.updatedAt)) < 0.01 && speakers == summary.speakers
  }

  public func speaker(of turn: Turn) -> Speaker? { speakers.first { $0.label == turn.speaker } }
}

enum ContractCoding {
  static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .custom { decoder in
      let text = try decoder.singleValueContainer().decode(String.self)
      let exact = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
      guard let date = (try? Date(text, strategy: exact)) ?? (try? Date(text, strategy: .iso8601)) else {
        throw SyncError.invalidResponse
      }
      return date
    }
    return decoder
  }

  static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    return encoder
  }
}

extension ServerClient {
  public func conversations(from start: Date, to end: Date) async throws -> [ConversationSummary] {
    struct Answer: Decodable { let conversations: [ConversationSummary] }
    let query = [
      URLQueryItem(name: "since", value: start.formatted(.iso8601)),
      URLQueryItem(name: "until", value: end.formatted(.iso8601)),
    ]
    let answer: Answer = try await call("GET", "v1/conversations", query: query)
    return answer.conversations
  }

  public func conversation(_ id: UUID) async throws -> Conversation {
    try await call("GET", "v1/conversations/\(id.uuidString.lowercased())")
  }

  public func delete(_ id: UUID) async throws {
    try await perform("DELETE", "v1/conversations/\(id.uuidString.lowercased())")
  }

  public func name(
    _ speaker: Speaker, in id: UUID, as name: String, isOwner: Bool
  ) async throws -> Conversation {
    struct Body: Encodable {
      let name: String
      let isOwner: Bool
    }
    let body = try ContractCoding.encoder.encode(Body(name: name, isOwner: isOwner))
    return try await call("PUT", "v1/conversations/\(id.uuidString.lowercased())/speakers/\(speaker.label)", body: body)
  }
}

/// Transcripts kept on the phone so they can be read away from home. Unreadable while the phone is locked.
public actor ConversationCache {
  private let folder: URL

  public init(folder: URL) throws {
    self.folder = folder
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var copy = folder
    try copy.setResourceValues(values)
  }

  public func summaries() -> [ConversationSummary] { read("summaries") ?? [] }

  /// Keeps the list and drops the transcripts of conversations that are no longer in it.
  public func store(_ summaries: [ConversationSummary]) throws {
    try write(summaries, as: "summaries")
    let kept = Set(summaries.map(\.id.uuidString) + ["summaries"])
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    where !kept.contains(file.deletingPathExtension().lastPathComponent) {
      try FileManager.default.removeItem(at: file)
    }
  }

  public func conversation(_ id: UUID) -> Conversation? { read(id.uuidString) }
  public func store(_ conversation: Conversation) throws { try write(conversation, as: conversation.id.uuidString) }

  public func deleteAll() throws {
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
      try FileManager.default.removeItem(at: file)
    }
  }

  private func read<Value: Decodable>(_ name: String) -> Value? {
    let data = try? Data(contentsOf: folder.appending(path: "\(name).json"))
    return data.flatMap { try? ContractCoding.decoder.decode(Value.self, from: $0) }
  }

  private func write(_ value: some Encodable, as name: String) throws {
    #if os(iOS)
      let options: Data.WritingOptions = [.atomic, .completeFileProtection]
    #else
      let options: Data.WritingOptions = .atomic
    #endif
    try ContractCoding.encoder.encode(value).write(to: folder.appending(path: "\(name).json"), options: options)
  }
}

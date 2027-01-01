import CaptureCore
import CryptoKit
import Foundation
import SyncCore

/// Conversations processed on this phone, with the voices needed to recognize people later.
///
/// Everything is encrypted with the recordings' master key. File protection alone is not enough here: processing runs
/// at night with the phone locked, when files under complete protection cannot be written.
public actor LocalLibrary {
  struct Entry: Codable {
    var conversation: Conversation
    /// Speaker label to voice.
    var voices: [String: [Float]]
    /// Speaker label to person.
    var people: [String: UUID]
    /// Labels a person confirmed. The others are guesses.
    var confirmed: Set<String>
    var segments: Set<UUID>
  }

  struct Person: Codable {
    var name: String
    var isOwner: Bool
  }

  struct Index: Codable {
    var people: [UUID: Person] = [:]
    /// Recordings already processed, or without anything to process.
    var processed: Set<UUID> = []
    /// How many times each conversation was started and not finished, by its first recording.
    var attempts: [UUID: Int] = [:]
    /// Optional because files written by earlier versions do not have them.
    var engineVersion: Int?
    /// Confirmed voices of conversations that were redone, so nobody has to be named twice.
    var examples: [UUID: [[Float]]]?
  }

  public enum LibraryError: Error, Equatable {
    case nameTaken
    case notFound
  }

  /// Something in a recording can make the models fail, or iOS close the app. Trying forever would do it every night.
  static let maximumAttempts = 3

  private let folder: URL
  private let key: SymmetricKey
  private(set) var index: Index
  private var entries: [UUID: Entry] = [:]

  public init(folder: URL, key: SymmetricKey) throws {
    self.folder = folder
    self.key = key
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var copy = folder
    try copy.setResourceValues(values)
    index = try Self.open("index", in: folder, key) ?? Index()
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
      guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
      if let entry: Entry = try Self.open(id.uuidString, in: folder, key) { entries[id] = entry }
    }
  }

  public func conversations() -> [Conversation] {
    entries.values.map(present).sorted { $0.startedAt > $1.startedAt }
  }

  public func conversation(_ id: UUID) -> Conversation? { entries[id].map(present) }

  public func isProcessed(_ segment: UUID) -> Bool { index.processed.contains(segment) }

  /// Stores conversations and marks their recordings as processed. The conversations go first: if the app is closed
  /// in between, the recordings are processed again and replace them, because the same audio gives the same ID.
  public func add(
    _ found: [(conversation: Conversation, voices: [String: [Float]], segments: Set<UUID>)], processed: Set<UUID>
  ) throws {
    for item in found {
      var entry = Entry(
        conversation: item.conversation, voices: item.voices, people: [:], confirmed: [], segments: item.segments)
      match(&entry)
      try save(entry)
    }
    index.processed.formUnion(processed)
    for id in processed { index.attempts[id] = nil }
    try saveIndex()
  }

  /// After an improvement in transcription, forgets what the older one wrote, if the audio is still here to repeat it.
  public func redo(ifOlderThan version: Int, existing recordings: Set<UUID>) throws {
    guard index.engineVersion ?? 1 < version else { return }
    for entry in Array(entries.values) where !entry.segments.isEmpty && entry.segments.isSubset(of: recordings) {
      keepExamples(of: entry)
      entries[entry.conversation.id] = nil
      try FileManager.default.removeItem(at: Self.url(entry.conversation.id.uuidString, in: folder))
      index.processed.subtract(entry.segments)
    }
    index.attempts = [:]
    index.engineVersion = version
    try saveIndex()
  }

  public func isStuck(_ recording: UUID) -> Bool { index.attempts[recording, default: 0] >= Self.maximumAttempts }

  /// When the person asks to try again.
  public func forgetAttempts() throws {
    index.attempts = [:]
    try saveIndex()
  }

  /// Written before the work starts, so it also counts when the app is closed in the middle.
  func beginAttempt(_ recording: UUID) throws {
    index.attempts[recording, default: 0] += 1
    try saveIndex()
  }

  /// For work that was stopped on purpose.
  func cancelAttempt(_ recording: UUID) throws {
    index.attempts[recording] = index.attempts[recording].flatMap { $0 > 1 ? $0 - 1 : nil }
    try saveIndex()
  }

  /// Says who a voice is, and looks for the same voice in every other conversation.
  public func name(_ label: String, in id: UUID, as name: String, isOwner: Bool) throws -> Conversation {
    guard var entry = entries[id], entry.conversation.speakers.contains(where: { $0.label == label }) else {
      throw LibraryError.notFound
    }
    let person = try person(named: name, isOwner: isOwner)
    guard !entry.confirmed.contains(where: { $0 != label && entry.people[$0] == person }) else {
      throw LibraryError.nameTaken
    }
    entry.people[label] = person
    entry.confirmed.insert(label)
    entries[id] = entry
    try saveIndex()
    for var other in Array(entries.values) {
      match(&other)
      try save(other)
    }
    return present(try saved(id))
  }

  /// Returns the recordings that belonged only to that conversation, whose audio must be deleted too.
  ///
  /// `keepingVoices` is for a conversation the computer now has: the people in it are still known here. Without it,
  /// whoever is in no other conversation is forgotten, with the examples of their voice.
  public func delete(_ id: UUID, keepingVoices: Bool = false) throws -> Set<UUID> {
    guard let entry = entries[id] else { throw LibraryError.notFound }
    if keepingVoices { keepExamples(of: entry) }
    try FileManager.default.removeItem(at: Self.url(id.uuidString, in: folder))
    entries[id] = nil
    if !keepingVoices {
      let used = Set(entries.values.flatMap(\.people.values))
      index.people = index.people.filter { used.contains($0.key) }
      index.examples = index.examples?.filter { used.contains($0.key) }
    }
    try saveIndex()
    let shared = entries.values.reduce(into: Set<UUID>()) { $0.formUnion($1.segments) }
    return entry.segments.subtracting(shared)
  }

  private func keepExamples(of entry: Entry) {
    for label in entry.confirmed {
      guard let person = entry.people[label], let voice = entry.voices[label] else { continue }
      index.examples = (index.examples ?? [:]).merging([person: [voice]], uniquingKeysWith: +)
    }
  }

  /// Forgets recordings that no longer exist, so the list does not grow forever.
  public func forgetRecordings(except existing: Set<UUID>) throws {
    let kept = index.processed.intersection(existing)
    let attempts = index.attempts.filter { existing.contains($0.key) }
    guard kept != index.processed || attempts != index.attempts else { return }
    index.processed = kept
    index.attempts = attempts
    try saveIndex()
  }

  private func saved(_ id: UUID) throws -> Entry {
    guard let entry = entries[id] else { throw LibraryError.notFound }
    return entry
  }

  private func person(named name: String, isOwner: Bool) throws -> UUID {
    let sameName = index.people.first { $0.value.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    if isOwner {
      if let owner = index.people.first(where: \.value.isOwner) { return owner.key }
      guard sameName == nil else { throw LibraryError.nameTaken }
    } else if let sameName {
      guard !sameName.value.isOwner else { throw LibraryError.nameTaken }
      return sameName.key
    }
    let id = UUID()
    index.people[id] = Person(name: name, isOwner: isOwner)
    return id
  }

  /// Only voices a person confirmed are examples, so a wrong guess never teaches another.
  private func match(_ entry: inout Entry) {
    var known = Dictionary(uniqueKeysWithValues: (index.examples ?? [:]).map { ($0.key.uuidString, $0.value) })
    for other in Array(entries.values) + [entry] {
      for label in other.confirmed {
        guard let person = other.people[label], let voice = other.voices[label] else { continue }
        known[person.uuidString, default: []].append(voice)
      }
    }
    let taken = Set(entry.confirmed.compactMap { entry.people[$0]?.uuidString })
    let doubtful = entry.voices.filter { !entry.confirmed.contains($0.key) }
    let found = People.match(doubtful, known: known, taken: taken)
    entry.people = entry.people.filter { entry.confirmed.contains($0.key) }
    for (label, person) in found { entry.people[label] = UUID(uuidString: person) }
  }

  private func present(_ entry: Entry) -> Conversation {
    let base = entry.conversation
    let speakers = base.speakers.map { speaker in
      let person = entry.people[speaker.label].flatMap { index.people[$0] }
      return Speaker(
        label: speaker.label, name: person?.name, isOwner: person?.isOwner ?? false,
        isConfirmed: person != nil && entry.confirmed.contains(speaker.label))
    }
    return Conversation(
      id: base.id, startedAt: base.startedAt, updatedAt: base.updatedAt, seconds: base.seconds, speakers: speakers,
      turns: base.turns, gaps: base.gaps, analysis: base.analysis)
  }

  // MARK: - Files

  private func save(_ entry: Entry) throws {
    try Self.seal(entry, as: entry.conversation.id.uuidString, in: folder, key)
    entries[entry.conversation.id] = entry
  }

  private func saveIndex() throws { try Self.seal(index, as: "index", in: folder, key) }

  private static func url(_ name: String, in folder: URL) -> URL { folder.appending(path: "\(name).sealed") }

  private static func seal(_ value: some Encodable, as name: String, in folder: URL, _ key: SymmetricKey) throws {
    let box = try AES.GCM.seal(JSONEncoder().encode(value), using: key, authenticating: Data(name.utf8))
    guard let data = box.combined else { throw CocoaError(.coderInvalidValue) }
    #if os(iOS)
      let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    #else
      let options: Data.WritingOptions = .atomic
    #endif
    try data.write(to: url(name, in: folder), options: options)
  }

  private static func open<Value: Decodable>(_ name: String, in folder: URL, _ key: SymmetricKey) throws -> Value? {
    let url = url(name, in: folder)
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
    let data = try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
    return try JSONDecoder().decode(Value.self, from: data)
  }
}

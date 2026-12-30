import Foundation

/// Everything that is known about a day, put together from its conversations.
///
/// Topics, tasks and fights come from the analysis of each conversation, so they appear here as soon as something
/// produces one. The rest needs no analysis.
public struct DaySummary: Equatable, Sendable {
  /// Something found in a conversation, with the way back to it.
  public struct Finding<Item: Hashable & Sendable>: Hashable, Sendable, Identifiable {
    public let item: Item
    public let conversation: UUID
    public let startedAt: Date
    public var id: Self { self }
  }

  public struct Person: Equatable, Sendable, Identifiable {
    public let name: String
    public let isOwner: Bool
    public let seconds: TimeInterval
    public let conversations: Int
    public var id: String { isOwner ? "owner" : name }
  }

  public let conversations: [Conversation]
  /// People with a name, the ones who talked most first.
  public let people: [Person]
  /// How many voices nobody has identified yet, counted in each conversation.
  public let unknownVoices: Int
  /// Time with someone talking. Two people at once count once.
  public let talkSeconds: TimeInterval
  public let lostSeconds: TimeInterval

  public let topics: [Finding<Analysis.Topic>]
  public let tasks: [Finding<Analysis.Task>]
  public let fights: [Finding<Analysis.Fight>]
  public let analyzed: Int

  public init(_ all: [Conversation]) {
    let conversations = all.sorted { $0.startedAt < $1.startedAt }
    self.conversations = conversations
    var talked: [String: (person: Speaker, seconds: TimeInterval, conversations: Set<UUID>)] = [:]
    var unknown = 0
    var talk = 0
    for conversation in conversations {
      for speaker in conversation.speakers {
        guard speaker.isOwner || speaker.name != nil else {
          unknown += 1
          continue
        }
        let own = conversation.turns.filter { $0.speaker == speaker.label }
        let key = speaker.isOwner ? "owner" : speaker.name ?? ""
        var entry = talked[key] ?? (speaker, 0, [])
        entry.seconds += Double(Self.covered(own)) / 1000
        entry.conversations.insert(conversation.id)
        talked[key] = entry
      }
      talk += Self.covered(conversation.turns)
    }
    people = talked.values
      .map {
        Person(
          name: $0.person.name ?? "", isOwner: $0.person.isOwner, seconds: $0.seconds,
          conversations: $0.conversations.count)
      }
      .sorted { ($0.seconds, $1.name) > ($1.seconds, $0.name) }
    unknownVoices = unknown
    talkSeconds = Double(talk) / 1000
    lostSeconds = Double(conversations.flatMap(\.gaps).reduce(0) { $0 + $1.endMs - $1.startMs }) / 1000

    func findings<Item>(_ items: (Analysis) -> [Item]) -> [Finding<Item>] {
      conversations.flatMap { conversation in
        (conversation.analysis.map(items) ?? []).map {
          Finding(item: $0, conversation: conversation.id, startedAt: conversation.startedAt)
        }
      }
    }
    topics = findings(\.topics)
    tasks = findings(\.tasks)
    fights = findings(\.fights)
    analyzed = conversations.count { $0.analysis != nil }
  }

  /// Milliseconds with at least one of the turns, so overlapping turns are not counted twice.
  private static func covered(_ turns: [Turn]) -> Int {
    var total = 0
    var end = Int.min
    for turn in turns.sorted(by: { $0.startMs < $1.startMs }) where turn.endMs > end {
      total += turn.endMs - max(turn.startMs, end)
      end = turn.endMs
    }
    return total
  }
}

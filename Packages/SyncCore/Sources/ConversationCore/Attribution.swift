import Foundation
import SyncCore

/// Decides who said each word, from when each person was talking.
///
/// Twin of `Server/src/mic_server/attribution.py`. Both are tested with the same `cases.json`; change them together.
public enum Attribution {
  public struct Heard<Value: Sendable>: Sendable {
    public let value: Value
    public let when: Range<Double>
    /// The time is a guess, so who said it is one too.
    public let isApproximate: Bool

    public init(_ value: Value, _ when: Range<Double>, isApproximate: Bool = false) {
      self.value = value
      self.when = when
      self.isApproximate = isApproximate
    }
  }

  public struct Word: Equatable, Sendable {
    public let text: String
    public let startMs: Int
    public let endMs: Int
    public let speaker: String?
    public let isUncertain: Bool
  }

  /// A second voice this present during a word makes its speaker a guess.
  static let rivalShare = 0.5
  /// A word this close to someone's speech is theirs even if the edges do not touch.
  static let near = 0.3
  static let turnPauseMs = 2000

  public static func attribute(_ words: [Heard<String>], to activity: [Heard<String>]) -> [Word] {
    let activity = activity.sorted { $0.when.lowerBound < $1.when.lowerBound }
    return words.sorted { ($0.when.lowerBound, $0.when.upperBound) < ($1.when.lowerBound, $1.when.upperBound) }
      .map { word in
        let (speaker, isUncertain) = speaker(during: word.when, activity)
        return Word(
          text: word.value, startMs: milliseconds(word.when.lowerBound), endMs: milliseconds(word.when.upperBound),
          speaker: speaker, isUncertain: isUncertain || word.isApproximate)
      }
  }

  public static func turns(from words: [Word]) -> [Turn] {
    var groups: [[Word]] = []
    for word in words {
      if let last = groups.last?.last, last.speaker == word.speaker, word.startMs - last.endMs < turnPauseMs {
        groups[groups.count - 1].append(word)
      } else {
        groups.append([word])
      }
    }
    return groups.enumerated().map { index, group in
      Turn(
        id: index, speaker: group[0].speaker, startMs: group[0].startMs, endMs: group.map(\.endMs).max() ?? 0,
        text: group.map(\.text).joined(separator: " "),
        isUncertain: group.count { $0.isUncertain } * 2 >= group.count)
    }
  }

  static func milliseconds(_ seconds: Double) -> Int { Int((seconds * 1000).rounded(.toNearestOrEven)) }

  private static func speaker(during when: Range<Double>, _ activity: [Heard<String>]) -> (String?, Bool) {
    // In order of appearance, so that a draw is settled the same way as on the server.
    var shares: [(speaker: String, seconds: Double)] = []
    var closest: (distance: Double, speaker: String)?
    for item in activity.prefix(while: { $0.when.lowerBound <= when.upperBound + near }) {
      let overlap = max(0, min(item.when.upperBound, when.upperBound) - max(item.when.lowerBound, when.lowerBound))
      if let index = shares.firstIndex(where: { $0.speaker == item.value }) {
        shares[index].seconds += overlap
      } else {
        shares.append((item.value, overlap))
      }
      guard item.when.upperBound >= when.lowerBound - near else { continue }
      let distance = max(item.when.lowerBound - when.upperBound, when.lowerBound - item.when.upperBound)
      if closest.map({ (distance, item.value) < ($0.distance, $0.speaker) }) ?? true {
        closest = (distance, item.value)
      }
    }
    let ranking = shares.enumerated().sorted { ($1.element.seconds, $0.offset) < ($0.element.seconds, $1.offset) }
    if let first = ranking.first?.element, first.seconds > 0 {
      let rival = ranking.count > 1 ? ranking[1].element.seconds : 0
      return (first.speaker, rival >= rivalShare * first.seconds)
    }
    return (closest?.speaker, true)
  }
}

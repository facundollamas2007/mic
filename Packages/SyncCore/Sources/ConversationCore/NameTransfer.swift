import Foundation
import SyncCore

/// Carries the names given on the phone over to the computer's version of the same talk.
///
/// Both separate the voices on their own, so "A" here can be "C" there. The same person is who talks at the same time.
public enum NameTransfer {
  /// Share of what someone said that must match, so a wrong pairing never puts a name on another person.
  static let minimumShare = 0.6

  /// The label each confirmed person has in the computer's version. Who cannot be told apart is left out.
  public static func labels(from phone: Conversation, to computer: Conversation) -> [String: Speaker] {
    let shift = Int((phone.startedAt.timeIntervalSince(computer.startedAt) * 1000).rounded())
    var found: [String: (speaker: Speaker, shared: Int)] = [:]
    for speaker in phone.speakers where speaker.isConfirmed {
      let own = phone.turns.filter { $0.speaker == speaker.label }.map { ($0.startMs + shift)..<($0.endMs + shift) }
      let total = own.reduce(0) { $0 + $1.count }
      var shared: [String: Int] = [:]
      for turn in computer.turns {
        guard let label = turn.speaker else { continue }
        let range = turn.startMs..<turn.endMs
        shared[label, default: 0] += own.reduce(0) { $0 + $1.clamped(to: range).count }
      }
      guard let best = shared.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), total > 0,
        Double(best.value) >= minimumShare * Double(total), best.value > found[best.key]?.shared ?? 0
      else { continue }
      found[best.key] = (speaker, best.value)
    }
    // What someone said on the computer wins over what was said on the phone.
    return found.filter { label, _ in !computer.speakers.contains { $0.label == label && $0.isConfirmed } }
      .mapValues(\.speaker)
  }
}

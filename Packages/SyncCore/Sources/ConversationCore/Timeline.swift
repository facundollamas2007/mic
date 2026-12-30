import Foundation

/// Splits speech into conversations, using only times and who spoke.
///
/// Twin of `Server/src/mic_server/timeline.py`. Both are tested with the same `cases.json`; change them together.
public enum Timeline {
  public static let sameConversation = 45.0
  public static let newConversation = 300.0

  /// Joins speech separated by less than `silence` seconds.
  public static func splitAtSilences(
    _ speech: [Range<Double>], silence: Double = newConversation
  ) -> [Range<Double>] {
    speech.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }
      .reduce(into: []) { groups, part in
        if let last = groups.last, part.lowerBound - last.upperBound < silence {
          groups[groups.count - 1] = last.lowerBound..<max(last.upperBound, part.upperBound)
        } else {
          groups.append(part)
        }
      }
  }

  /// After a medium silence, a completely different group of people means a different conversation.
  public static func splitWhenCompanyChanges<Item>(
    _ items: [Item], when: (Item) -> Range<Double>, who: (Item) -> String?
  ) -> [[Item]] {
    var parts: [[Item]] = []
    for item in items {
      if let last = parts.last?.last, when(item).lowerBound - when(last).upperBound < sameConversation {
        parts[parts.count - 1].append(item)
      } else {
        parts.append([item])
      }
    }
    return parts.reduce(into: []) { merged, part in
      let new = Set(part.compactMap(who))
      let old = Set(merged.last?.compactMap(who) ?? [])
      // Unknown voices are no evidence of a change, so they never split.
      if merged.isEmpty || (!new.isEmpty && !old.isEmpty && new.isDisjoint(with: old)) {
        merged.append(part)
      } else {
        merged[merged.count - 1] += part
      }
    }
  }
}

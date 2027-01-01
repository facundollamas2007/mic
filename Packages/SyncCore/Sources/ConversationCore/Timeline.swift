import Foundation

/// Splits speech into conversations, using only times and who spoke.
///
/// Twin of `Server/src/mic_server/timeline.py`. Both are tested with the same `cases.json`; change them together.
public enum Timeline {
  public static let sameConversation = 45.0
  public static let newConversation = 120.0
  /// A busy day can go ten hours without a real pause. Nobody can read that, and the models only tell eight voices
  /// apart.
  public static let longest = 3600.0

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

  /// Like `splitAtSilences`, for things that happen at a time.
  public static func splitAtPauses<Item>(
    _ items: [Item], silence: Double = newConversation, when: (Item) -> Range<Double>
  ) -> [[Item]] {
    items.reduce(into: []) { groups, item in
      let end = groups.last?.suffix(20).map { when($0).upperBound }.max()
      if let end, when(item).lowerBound - end < silence {
        groups[groups.count - 1].append(item)
      } else {
        groups.append([item])
      }
    }
  }

  /// Cuts at the longest silence of the middle half, again and again, until every piece is short enough.
  ///
  /// `parts` are the recordings of one conversation, in order. Near the ends it would leave crumbs.
  public static func splitLong(_ parts: [Range<Double>], longest: Double = longest) -> [[Range<Double>]] {
    guard parts.count >= 2, let start = parts.first?.lowerBound, let end = parts.last?.upperBound,
      end - start > longest
    else { return [parts] }
    let quarter = (end - start) / 4
    let all = Array(1..<parts.count)
    let inside = all.filter { ((start + quarter)...(start + quarter * 3)).contains(parts[$0].lowerBound) }
    func silence(_ index: Int) -> Double { parts[index].lowerBound - parts[index - 1].upperBound }
    let cut = (inside.isEmpty ? all : inside).max { (silence($0), $1) < (silence($1), $0) } ?? 1
    return splitLong(Array(parts[..<cut]), longest: longest) + splitLong(Array(parts[cut...]), longest: longest)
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

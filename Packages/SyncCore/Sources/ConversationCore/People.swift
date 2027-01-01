import Foundation

/// Matches voices to known people. When in doubt it answers nobody: a wrong name is worse than none.
///
/// Twin of `Server/src/mic_server/people.py`. Both are tested with the same `cases.json`; change them together.
public enum People {
  /// Measured on real days: two people in the same talk never passed 0.42, and the same person in two talks was rarely
  /// under 0.55.
  static let minimumSimilarity = 0.5
  static let minimumMargin = 0.08

  public static func similarity(_ one: [Float], _ other: [Float]) -> Double {
    guard one.count == other.count else { return -1 }
    var (product, first, second) = (0.0, 0.0, 0.0)
    for (a, b) in zip(one, other) {
      product += Double(a) * Double(b)
      first += Double(a) * Double(a)
      second += Double(b) * Double(b)
    }
    let scale = first.squareRoot() * second.squareRoot()
    return scale > 0 ? product / scale : -1
  }

  /// Speaker label to person. Two speakers of a conversation are never the same person, and `taken` are people
  /// already placed in it: a voice that sounds most like one of them gets no name, not the second best.
  public static func match(
    _ voices: [String: [Float]], known: [String: [[Float]]], taken: Set<String> = []
  ) -> [String: String] {
    let candidates = voices.compactMap { label, voice -> (score: Double, label: String, person: String)? in
      let scores = known.compactMap { person, prints in
        prints.map { similarity(voice, $0) }.max().map { (score: $0, person: person) }
      }
      .sorted { ($0.score, $0.person) > ($1.score, $1.person) }
      guard let best = scores.first, best.score >= minimumSimilarity else { return nil }
      if scores.count > 1, best.score - scores[1].score < minimumMargin { return nil }
      return (best.score, label, best.person)
    }
    var result: [String: String] = [:]
    for item in candidates.sorted(by: { ($0.score, $0.label) > ($1.score, $1.label) })
    where !taken.contains(item.person) && !result.values.contains(item.person) {
      result[item.label] = item.person
    }
    return result
  }
}

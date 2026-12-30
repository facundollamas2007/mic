import Foundation

/// The audio of one conversation, in pieces that are loaded one at a time. An hour of samples takes 230 MB, too much
/// to hold at once on a phone that is also recording.
public struct Clip: Sendable {
  public struct Piece: Sendable {
    /// Seconds from the start of the conversation.
    public let offset: Double
    /// 16 kHz mono.
    public let samples: @Sendable () throws -> [Float]

    public init(offset: Double, samples: @escaping @Sendable () throws -> [Float]) {
      self.offset = offset
      self.samples = samples
    }
  }

  public let pieces: [Piece]

  public init(pieces: [Piece]) { self.pieces = pieces.sorted { $0.offset < $1.offset } }
}

/// What the models heard. Times are seconds from the start of the clip.
public struct Recognition: Sendable {
  public struct Word: Equatable, Sendable {
    public let text: String
    public let when: Range<Double>
    /// The text is right but the time is a guess, so who said it is one too.
    public var isApproximate = false
  }

  /// One stretch in which one person was talking. Two can overlap.
  public struct Activity: Equatable, Sendable {
    public let speaker: String
    public let when: Range<Double>
  }

  public let words: [Word]
  public let activity: [Activity]
  /// A fingerprint of each voice, for the speakers with enough clean speech.
  public let voices: [String: [Float]]
}

/// For audio in which the words were understood but not located: better a guessed time than losing them.
enum GuessedTimes {
  static func words(in text: String, seconds: Double) -> [(text: String, when: Range<Double>)] {
    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    let step = seconds / Double(max(words.count, 1))
    return words.enumerated().map { ($0.element, (Double($0.offset) * step)..<(Double($0.offset + 1) * step)) }
  }
}

/// Audio pieces are fed to the models one after another, without the time between them. This converts back.
struct PieceClock {
  private var starts: [(stream: Double, clip: Double)] = []
  private(set) var length = 0.0

  mutating func add(offset: Double, seconds: Double) {
    starts.append((length, offset))
    length += seconds
  }

  func clipTime(_ stream: Double) -> Double {
    guard let start = starts.last(where: { $0.stream <= stream }) ?? starts.first else { return stream }
    return start.clip + stream - start.stream
  }

  /// A stretch that crosses pieces becomes one part in each, because the time between them is not part of it.
  func clipRanges(_ range: Range<Double>) -> [Range<Double>] {
    starts.indices.compactMap { index in
      let start = starts[index]
      let end = index + 1 < starts.count ? starts[index + 1].stream : length
      let low = max(range.lowerBound, start.stream)
      let high = min(range.upperBound, end)
      return low < high ? (start.clip + low - start.stream)..<(start.clip + high - start.stream) : nil
    }
  }
}

/// Chooses where to cut long audio for the transcriber, so no word is split.
enum QuietCut {
  /// Index of the quietest tenth of a second in the last `search` samples.
  static func index(in samples: [Float], search: Int, step: Int = 1600) -> Int {
    let first = max(0, samples.count - search)
    var best = (index: samples.count, power: Float.infinity)
    for start in stride(from: first, through: samples.count - step, by: step) {
      let power = samples[start..<start + step].reduce(0) { $0 + $1 * $1 }
      if power < best.power { best = (start + step / 2, power) }
    }
    return best.index
  }
}

/// Picks the best audio to fingerprint each voice: long stretches in which nobody else talks.
enum CleanSpeech {
  static func spans(
    in activity: [Recognition.Activity], minimum: Double = 1.5, wanted: Double = 20
  ) -> [String: [Range<Double>]] {
    var result: [String: [Range<Double>]] = [:]
    for (speaker, own) in Dictionary(grouping: activity, by: \.speaker) {
      let others = activity.filter { $0.speaker != speaker }.map(\.when)
      let clean = own.flatMap { subtract(others, from: $0.when) }
        .filter { $0.upperBound - $0.lowerBound >= minimum }
        .sorted { $0.upperBound - $0.lowerBound > $1.upperBound - $1.lowerBound }
      var total = 0.0
      var chosen: [Range<Double>] = []
      for span in clean where total < wanted {
        // The edges of a stretch often hold a bit of someone else.
        let piece = (span.lowerBound + 0.1)..<min(span.upperBound - 0.1, span.lowerBound + 10)
        chosen.append(piece)
        total += piece.upperBound - piece.lowerBound
      }
      if !chosen.isEmpty { result[speaker] = chosen.sorted { $0.lowerBound < $1.lowerBound } }
    }
    return result
  }

  private static func subtract(_ others: [Range<Double>], from range: Range<Double>) -> [Range<Double>] {
    var rest = [range]
    for other in others where other.overlaps(range) {
      rest = rest.flatMap { part -> [Range<Double>] in
        guard part.overlaps(other) else { return [part] }
        var pieces: [Range<Double>] = []
        if part.lowerBound < other.lowerBound { pieces.append(part.lowerBound..<other.lowerBound) }
        if other.upperBound < part.upperBound { pieces.append(other.upperBound..<part.upperBound) }
        return pieces
      }
    }
    return rest
  }
}

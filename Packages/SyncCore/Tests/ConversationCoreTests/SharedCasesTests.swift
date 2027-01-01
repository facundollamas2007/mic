import Foundation
import SyncCore
import Testing

@testable import ConversationCore

/// The same cases run in `Server/tests/test_logic.py`, so the phone and the computer never disagree.
@Suite struct SharedCasesTests {
  private let cases: [String: Any]

  init() throws {
    let url = try #require(Bundle.module.url(forResource: "cases", withExtension: "json"))
    cases = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
  }

  private func group(_ name: String) throws -> [[String: Any]] { try #require(cases[name] as? [[String: Any]]) }
  private func ranges(_ value: Any?) throws -> [Range<Double>] {
    try #require(value as? [[Double]]).map { $0[0]..<$0[1] }
  }
  private func heard(_ value: Any?) throws -> [Attribution.Heard<String>] {
    try #require(value as? [[Any]]).map {
      .init(try #require($0[0] as? String), try #require($0[1] as? Double)..<(try #require($0[2] as? Double)))
    }
  }

  @Test func silences() throws {
    for item in try group("silences") {
      #expect(Timeline.splitAtSilences(try ranges(item["speech"])) == (try ranges(item["expected"])))
    }
  }

  @Test func endlessConversations() throws {
    for item in try group("long") {
      let pieces = Timeline.splitLong(try ranges(item["parts"]))
      #expect(pieces.map(\.count) == item["expected"] as? [Int], "\(item["name"] ?? "")")
    }
  }

  @Test func company() throws {
    for item in try group("company") {
      let turns = try #require(item["turns"] as? [[Any]]).map {
        (who: $0[0] as? String, when: try #require($0[1] as? Double)..<(try #require($0[2] as? Double)))
      }
      let parts = Timeline.splitWhenCompanyChanges(turns, when: \.when, who: \.who)
      #expect(parts.map(\.count) == item["expected"] as? [Int], "\(item["name"] ?? "")")
    }
  }

  @Test func attribution() throws {
    for item in try group("attribution") {
      let words = Attribution.attribute(try heard(item["words"]), to: try heard(item["activity"]))
      let expected = try #require(item["expected"] as? [[Any]]).map {
        Attribution.Word(
          text: $0[0] as? String ?? "", startMs: $0[3] as? Int ?? -1, endMs: $0[4] as? Int ?? -1,
          speaker: $0[1] as? String, isUncertain: $0[2] as? Bool ?? false)
      }
      #expect(words == expected)
      let turns = try #require(item["turns"] as? [[Any]]).enumerated().map {
        Turn(
          id: $0.offset, speaker: $0.element[0] as? String, startMs: $0.element[2] as? Int ?? -1,
          endMs: $0.element[3] as? Int ?? -1, text: $0.element[1] as? String ?? "",
          isUncertain: $0.element[4] as? Bool ?? false)
      }
      #expect(Attribution.turns(from: words) == turns)
    }
  }

  @Test func people() throws {
    for item in try group("people") {
      let voices = try #require(item["voices"] as? [String: [Double]]).mapValues { $0.map(Float.init) }
      let known = try #require(item["known"] as? [String: [[Double]]]).mapValues { $0.map { $0.map(Float.init) } }
      let taken = Set(try #require(item["taken"] as? [String]))
      #expect(
        People.match(voices, known: known, taken: taken) == item["expected"] as? [String: String],
        "\(item["name"] ?? "")")
    }
  }
}

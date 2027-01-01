import Foundation
import Testing

@testable import SyncCore

@Suite struct DaySummaryTests {
  private let me = Speaker(label: "A", name: "Yo", isOwner: true, isConfirmed: true)
  private let ana = Speaker(label: "B", name: "Ana", isOwner: false, isConfirmed: false)
  private let someone = Speaker(label: "C", name: nil, isOwner: false, isConfirmed: false)

  private func conversation(
    hour: Double, _ speakers: [Speaker], _ turns: [(String?, Int, Int)], gaps: [AudioGap] = [],
    analysis: Analysis? = nil
  ) -> Conversation {
    let start = Date(timeIntervalSince1970: 1_798_500_000 + hour * 3600)
    return Conversation(
      id: UUID(), startedAt: start, updatedAt: start, seconds: 60, speakers: speakers,
      turns: turns.enumerated().map {
        Turn(
          id: $0.offset, speaker: $0.element.0, startMs: $0.element.1, endMs: $0.element.2, text: "x",
          isUncertain: false)
      }, gaps: gaps, analysis: analysis)
  }

  @Test func addsUpTheDayWithoutAnyAnalysis() {
    // The same person can have another label in another conversation.
    let anaLater = Speaker(label: "A", name: "Ana", isOwner: false, isConfirmed: true)
    let day = DaySummary([
      conversation(hour: 9, [anaLater, someone], [("A", 0, 30_000), ("C", 30_000, 40_000)]),
      conversation(
        hour: 1, [me, ana], [("A", 0, 10_000), ("B", 5_000, 20_000), (nil, 20_000, 21_000)],
        gaps: [AudioGap(startMs: 21_000, endMs: 51_000)]),
    ])
    #expect(day.conversations.map(\.speakers.count) == [2, 2])
    #expect(day.conversations[0].startedAt < day.conversations[1].startedAt)
    #expect(day.people.map(\.name) == ["Ana", "Yo"])
    #expect(day.people.map(\.seconds) == [45, 10])
    #expect(day.people.map(\.conversations) == [2, 1])
    #expect(day.unknownVoices == 1)
    #expect(day.talkSeconds == 61, "people talking at once are not counted twice")
    #expect(day.lostSeconds == 30)
    #expect(day.analyzed == 0)
    #expect(day.topics.isEmpty && day.notes(.tasks).isEmpty && day.fights.isEmpty)
  }

  @Test func bringsTogetherTheFindingsOfEveryConversation() {
    func analysis(_ name: String, fights: [Analysis.Fight] = []) -> Analysis {
      Analysis(
        title: name, topics: [.init(title: name, summary: "", turns: [0])], fights: fights,
        tasks: [.init(text: "Llamar", person: nil, when: nil, turns: [0])])
    }
    let fight = Analysis.Fight(
      trigger: "x", positions: ["A": "y"], keyPoints: ["z"], outcome: "w", analysis: "v", turns: [0])
    let late = conversation(hour: 20, [me], [("A", 0, 1)], analysis: analysis("Cena", fights: [fight]))
    let early = conversation(hour: 8, [me], [("A", 0, 1)], analysis: analysis("Techo"))
    let day = DaySummary([late, early, conversation(hour: 12, [me], [("A", 0, 1)])])
    #expect(day.topics.map(\.item.title) == ["Techo", "Cena"])
    #expect(
      day.notes(.tasks).map(\.conversation.id) == [early.id, late.id], "equal tasks from two conversations stay apart")
    #expect(Set(day.notes(.tasks).map(\.id)).count == 2)
    #expect(day.fights.first?.conversation.id == late.id)
    #expect(day.analyzed == 2)
  }
}

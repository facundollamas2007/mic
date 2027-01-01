import Foundation
import SyncCore
import Testing

@testable import ConversationCore

@Suite struct NameTransferTests {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private func talk(_ speakers: [Speaker], _ turns: [(String?, Int, Int)], after seconds: Double = 0) -> Conversation {
    Conversation(
      id: UUID(), startedAt: start + seconds, updatedAt: start, seconds: 60, speakers: speakers,
      turns: turns.enumerated().map {
        Turn(
          id: $0.offset, speaker: $0.element.0, startMs: $0.element.1, endMs: $0.element.2, text: "x",
          isUncertain: false)
      }, gaps: [])
  }

  private let me = Speaker(label: "A", name: "Yo", isOwner: true, isConfirmed: true)
  private let ana = Speaker(label: "B", name: "Ana", isConfirmed: true)

  @Test func theSamePersonIsWhoTalksAtTheSameTime() {
    // The computer heard the talk from two seconds earlier, and gave the letters the other way round.
    let phone = talk([me, ana], [("A", 0, 5_000), ("B", 5_000, 9_000)], after: 2)
    let computer = talk([Speaker(label: "A"), Speaker(label: "B")], [("B", 2_000, 7_100), ("A", 7_100, 11_000)])
    let found = NameTransfer.labels(from: phone, to: computer)
    #expect(found == ["B": me, "A": ana])
  }

  @Test func whoCannotBeToldApartGetsNoName() {
    let phone = talk([me], [("A", 0, 10_000)])
    let mixed = talk([Speaker(label: "A"), Speaker(label: "B")], [("A", 0, 5_000), ("B", 5_000, 10_000)])
    #expect(NameTransfer.labels(from: phone, to: mixed).isEmpty)
  }

  @Test func guessesAreNotCarriedAndTheComputerIsNotOverruled() {
    let guess = Speaker(label: "A", name: "Ana", isConfirmed: false)
    let computer = talk([Speaker(label: "A")], [("A", 0, 10_000)])
    #expect(NameTransfer.labels(from: talk([guess], [("A", 0, 10_000)]), to: computer).isEmpty)
    let named = talk([Speaker(label: "A", name: "Eva", isConfirmed: true)], [("A", 0, 10_000)])
    #expect(NameTransfer.labels(from: talk([me], [("A", 0, 10_000)]), to: named).isEmpty)
  }

  @Test func twoPeopleOfThePhoneNeverBecomeOneHere() {
    let phone = talk([me, ana], [("A", 0, 6_000), ("B", 6_000, 10_000)])
    let computer = talk([Speaker(label: "A")], [("A", 0, 10_000)])
    #expect(NameTransfer.labels(from: phone, to: computer) == ["A": me])
  }
}

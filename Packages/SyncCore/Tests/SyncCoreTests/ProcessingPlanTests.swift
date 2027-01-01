import Foundation
import Testing

@testable import SyncCore

@Suite struct ProcessingPlanTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func calendar() throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    return calendar
  }

  private func at(_ hour: Int, _ minute: Int = 0) throws -> Date {
    try #require(try calendar().date(from: DateComponents(year: 2027, month: 1, day: 4, hour: hour, minute: minute)))
  }

  private func summary(_ start: Double, _ seconds: Double) -> ConversationSummary {
    Conversation(
      id: UUID(), startedAt: now + start, updatedAt: now, seconds: seconds, speakers: [], turns: [], gaps: []
    ).summary
  }

  @Test func sendsOnceAnHour() {
    #expect(ProcessingPlan.isSendingDue(last: nil, now: now))
    #expect(!ProcessingPlan.isSendingDue(last: now - 3599, now: now))
    #expect(ProcessingPlan.isSendingDue(last: now - 3600, now: now))
    #expect(ProcessingPlan.isSendingDue(last: now + 60, now: now), "the clock was moved back")
  }

  @Test func theNightGoesFromNineToNine() throws {
    let calendar = try calendar()
    for (hour, minute, expected) in [(20, 59, false), (21, 0, true), (0, 5, true), (8, 59, true), (9, 0, false)] {
      #expect(ProcessingPlan.isNight(try at(hour, minute), calendar: calendar) == expected, "\(hour):\(minute)")
    }
    #expect(ProcessingPlan.nextNight(from: try at(14), calendar: calendar) == (try at(21)))
    #expect(ProcessingPlan.nextNight(from: try at(23), calendar: calendar) == (try at(23)))
  }

  @Test func aLateNightBelongsToTheDayBefore() throws {
    let calendar = try calendar()
    let today = calendar.startOfDay(for: try at(12))
    #expect(ProcessingPlan.day(of: try at(5), calendar: calendar) == today)
    #expect(ProcessingPlan.day(of: try at(4, 59), calendar: calendar) == today - 86_400)
  }

  @Test func theComputerReplacesWhatThePhoneDid() {
    let better = summary(0, 600)
    let same = summary(5, 590)
    let halfOutside = summary(400, 600)
    let another = summary(2000, 60)
    let merged = ProcessingPlan.merge(computer: [better], phone: [same, halfOutside, another])
    #expect(merged.map(\.id) == [better.id, halfOutside.id, another.id])
    #expect(ProcessingPlan.merge(computer: [], phone: [same]) == [same])
  }
}

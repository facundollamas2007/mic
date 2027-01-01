import Foundation

/// When recordings become conversations: every hour on the computer if it answers, at night on this phone if not.
public enum ProcessingPlan {
  public static let sendingInterval: TimeInterval = 3600
  static let nightStart = 21
  static let nightEnd = 9
  static let dayStart = 5

  public static func isSendingDue(last: Date?, now: Date = .now) -> Bool {
    guard let last else { return true }
    // If the clock was moved back, waiting for it to catch up could take days.
    return last > now || now.timeIntervalSince(last) >= sendingInterval
  }

  public static func isNight(_ date: Date = .now, calendar: Calendar = .current) -> Bool {
    let hour = calendar.component(.hour, from: date)
    return hour >= nightStart || hour < nightEnd
  }

  /// The day a moment belongs to for the person: until five in the morning it is still the day before. The computer
  /// uses the same hour (`day_starts_at`).
  public static func day(of moment: Date, calendar: Calendar = .current) -> Date {
    calendar.startOfDay(for: calendar.date(byAdding: .hour, value: -dayStart, to: moment) ?? moment)
  }

  /// `date` itself if it is already night.
  public static func nextNight(from date: Date = .now, calendar: Calendar = .current) -> Date {
    if isNight(date, calendar: calendar) { return date }
    return calendar.nextDate(after: date, matching: DateComponents(hour: nightStart), matchingPolicy: .nextTime) ?? date
  }

  /// The computer has bigger models, so its version of a conversation replaces the one made on the phone.
  public static func merge(
    computer: [ConversationSummary], phone: [ConversationSummary]
  ) -> [ConversationSummary] {
    computer + phone.filter { item in !computer.contains { covers($0, item) } }
  }

  /// Both split the day with the same rules but hear slightly different words, so the limits rarely match exactly.
  public static func covers(_ one: ConversationSummary, _ other: ConversationSummary) -> Bool {
    let shared = one.interval.intersection(with: other.interval)?.duration ?? 0
    return shared > 0 && shared >= other.seconds / 2
  }
}

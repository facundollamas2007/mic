import Foundation
import Testing

@testable import CaptureCore

@Suite struct JournalTests {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)
  private func minute(_ value: Double) -> Date { start + value * 60 }
  private func file() -> URL { FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).jsonl") }

  @Test func accountsForEveryMinute() {
    var entries = [JournalEntry(date: start, kind: .started)]
    for value in 1...30 {
      entries.append(JournalEntry(date: minute(Double(value)), kind: .heartbeat, recordedSeconds: 60))
    }
    entries += [
      JournalEntry(date: minute(30), kind: .gapOpened, reason: .interruption),
      JournalEntry(date: minute(40), kind: .gapClosed),
      JournalEntry(date: minute(45), kind: .heartbeat, recordedSeconds: 180),
      JournalEntry(date: minute(45), kind: .paused),
      JournalEntry(date: minute(100), kind: .started),
      JournalEntry(date: minute(110), kind: .heartbeat, recordedSeconds: 600),
      JournalEntry(date: minute(110), kind: .stopped),
    ]
    let report = CaptureReport(entries: entries, from: start, to: minute(200))
    #expect(report.wantedSeconds == 55 * 60)
    #expect(report.recordedSeconds == 43 * 60)
    #expect(report.gaps.map(\.seconds) == [600])
    #expect(report.unexplainedSeconds == 120, "two minutes vanished without a gap and must be visible")
  }

  @Test func clipsToTheRequestedDay() {
    let entries = [
      JournalEntry(date: start, kind: .started),
      JournalEntry(date: minute(50), kind: .gapOpened, reason: .stalledInput),
    ]
    let report = CaptureReport(entries: entries, from: minute(40), to: minute(70))
    #expect(report.wantedSeconds == 30 * 60)
    #expect(report.gaps.map(\.seconds) == [1200])
    #expect(report.gaps.first?.isOngoing == true)
  }

  @Test func measuresBatteryOnlyWhileUnplugged() throws {
    var entries = [JournalEntry(date: start, kind: .started)]
    for value in 0...120 {
      let charging = value > 60
      let level = charging ? 0.5 + Double(value - 60) / 200 : 0.55 - 0.05 * Double(value) / 60
      entries.append(
        JournalEntry(date: minute(Double(value)), kind: .heartbeat, battery: level, isCharging: charging))
    }
    let report = CaptureReport(entries: entries, from: start, to: minute(120))
    #expect(abs(try #require(report.batteryPointsPerHour) - 5) < 0.01)
    #expect(CaptureReport(entries: entries, from: start, to: minute(20)).batteryPointsPerHour == nil)
  }

  @Test func theKernelReportsWhatThisProcessUses() throws {
    let before = try #require(ProcessPower.current())
    var value = 1.0
    let end = Date.now + 0.3
    while Date.now < end { value = (value * 1.000001).squareRoot() }
    let used = try #require(ProcessPower.current()) - before
    #expect(value > 0 && used.cpuSeconds > 0.1)
    #expect(used.joules > 0.01 && used.joules < 100, "\(used.joules) J")
  }

  @Test func reconstructsAProcessThatDied() async throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let first = try CaptureJournal(url: url)
    try await first.append(JournalEntry(date: start, kind: .started))
    try await first.append(JournalEntry(date: minute(5), kind: .heartbeat, recordedSeconds: 300))
    // The process died in the middle of a line.
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"date\":8000".utf8))
    try handle.close()

    let second = try CaptureJournal(url: url)
    #expect(try await second.recoverFromTermination())
    try await second.append(JournalEntry(date: minute(25), kind: .gapClosed))
    try await second.append(JournalEntry(date: minute(30), kind: .paused))

    let third = try CaptureJournal(url: url)
    #expect(try await third.recoverFromTermination() == false)
    let gaps = await third.report(from: start, to: minute(60)).gaps
    #expect(gaps.map(\.reason) == [.processEnded])
    #expect(gaps.map(\.seconds) == [20 * 60])
  }

  @Test func aPauseAfterTheProcessDiedIsNotUndone() async throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let first = try CaptureJournal(url: url)
    try await first.append(JournalEntry(date: start, kind: .started))
    try await first.append(JournalEntry(date: minute(5), kind: .heartbeat, recordedSeconds: 300))
    try await (try CaptureJournal(url: url)).pauseAfterTermination(at: minute(15))

    let next = try CaptureJournal(url: url)
    #expect(try await next.recoverFromTermination() == false, "opening the app must not start recording")
    let report = await next.report(from: start, to: minute(60))
    #expect(report.wantedSeconds == 900)
    #expect(report.gaps.map(\.seconds) == [600])
    #expect(report.gaps.map(\.isOngoing) == [false])
  }

  @Test func pruningKeepsARecordingThatIsStillRunning() async throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let journal = try CaptureJournal(url: url)
    try await journal.append(JournalEntry(date: start, kind: .started))
    try await journal.append(JournalEntry(date: minute(1), kind: .heartbeat, recordedSeconds: 60))
    try await journal.append(JournalEntry(date: minute(900), kind: .heartbeat, recordedSeconds: 60))
    try await journal.deleteEntries(before: minute(800))
    let report = await (try CaptureJournal(url: url)).report(from: minute(800), to: minute(900))
    #expect(report.wantedSeconds == 100 * 60)
    #expect(report.recordedSeconds == 60)
  }
}

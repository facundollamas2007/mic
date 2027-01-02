import ConversationCore
import Foundation
import Observation
import SyncCore
import UIKit

/// Every conversation, whether the PC or this phone processed it. Shows what is on the phone at once and updates it when
/// the PC answers.
@MainActor
@Observable
final class ConversationsController {
  var problem: String?
  private var fromComputer: [ConversationSummary] = []
  private var fromPhone: [ConversationSummary] = []
  private var reports: [DayReport] = []
  private(set) var computer: ComputerStatus?

  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored private let cache: ConversationCache?
  @ObservationIgnored private let sync: SyncController
  @ObservationIgnored private let processing: ProcessingController

  private static let period: TimeInterval = 90 * 86_400
  private static let together = 8
  private static let noticeKey = "lastAnnouncedReport"

  init(sync: SyncController, processing: ProcessingController) {
    self.sync = sync
    self.processing = processing
    cache = try? ConversationCache(folder: .applicationSupportDirectory.appending(path: "Conversations"))
  }

  var summaries: [ConversationSummary] { ProcessingPlan.merge(computer: fromComputer, phone: fromPhone) }

  func loadFromPhone() async {
    fromPhone = await processing.library?.conversations().map(\.summary) ?? []
  }

  /// The first time there are hundreds of conversations to bring, which takes longer than anyone stays on a screen. So
  /// it goes on when the screen closes, and whoever opens it again waits for the same one.
  func load() async {
    await loadFromPhone()
    if fromComputer.isEmpty { fromComputer = await cache?.summaries() ?? [] }
    if reports.isEmpty { reports = await cache?.days() ?? [] }
    guard let client = sync.client else { return }
    if loading == nil {
      loading = Task {
        await update(from: client)
        loading = nil
      }
    }
    await loading?.value
  }

  private func update(from client: ServerClient) async {
    do {
      reports = try await client.days(from: .now - Self.period, to: .now + 86_400)
      try await cache?.storeDays(reports)
      fromComputer = try await client.conversations(from: .now - Self.period, to: .now + 86_400)
      try await cache?.store(fromComputer)
      computer = try await client.status()
      try await download(from: client)
      await handOver(to: client)
    } catch SyncError.unreachable {
      // Expected without a connection; the copy on the phone is still shown.
    } catch is CancellationError {
      // Nobody is waiting for it. It is tried again the next time.
    } catch  where !UIApplication.shared.isProtectedDataAvailable {
      // The phone was locked meanwhile, and conversations are never written while it is.
    } catch { problem = "No se pudieron actualizar las conversaciones." }
  }

  /// Kept on the phone so they can be read without a connection. The newest first, a few at a time.
  private func download(from client: ServerClient) async throws {
    var waiting: [UUID] = []
    for summary in fromComputer where await cache?.conversation(summary.id)?.isCurrent(summary) != true {
      waiting.append(summary.id)
    }
    while !waiting.isEmpty {
      let together = waiting.prefix(Self.together)
      waiting.removeFirst(together.count)
      let found = try await client.conversations(Array(together))
      for conversation in found { try await cache?.store(conversation) }
    }
  }

  /// The computer transcribes again what this phone did while it was away, with bigger models. The names given here are
  /// carried over to its version, and then the phone's is no longer needed.
  private func handOver(to client: ServerClient) async {
    guard let library = processing.library else { return }
    for own in fromPhone {
      guard let better = fromComputer.first(where: { ProcessingPlan.covers($0, own) }),
        let phone = await library.conversation(own.id), let computer = await conversation(better.id)
      else { continue }
      do {
        for (label, speaker) in NameTransfer.labels(from: phone, to: computer) {
          let target = Speaker(label: label)
          let name = speaker.name ?? "Usted"
          do {
            let updated = try await client.name(target, in: computer.id, as: name, isOwner: speaker.isOwner)
            try await cache?.store(updated)
          } catch SyncError.rejected(status: 409) {
            // That person is already someone else there, and the computer knows more.
          }
        }
        _ = try await library.delete(own.id, keepingVoices: true)
      } catch { return }
    }
    await loadFromPhone()
  }

  func report(of day: Date) -> DayReport? {
    let date = day.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    return reports.first { $0.date == date }
  }

  /// After each delivery, even with the phone locked: tells when a summary is ready. It keeps nothing, because what was
  /// said cannot be written to the phone while it is locked. It is downloaded when the app is opened.
  func checkForReport() async {
    guard let found = try? await sync.client?.days(from: .now - 3 * 86_400, to: .now + 86_400),
      let newest = found.map(\.date).max(), newest > UserDefaults.standard.string(forKey: Self.noticeKey) ?? ""
    else { return }
    UserDefaults.standard.set(newest, forKey: Self.noticeKey)
    await CaptureNotices().announceReport()
  }

  func conversation(_ id: UUID) async -> Conversation? {
    if let own = await processing.library?.conversation(id) { return own }
    if let copy = await cache?.conversation(id) { return copy }
    guard let found = try? await sync.client?.conversation(id) else { return nil }
    try? await cache?.store(found)
    return found
  }

  func summary(of day: Date) async -> DaySummary {
    var found: [Conversation] = []
    for summary in summaries where ProcessingPlan.day(of: summary.startedAt) == day {
      if let conversation = await conversation(summary.id) { found.append(conversation) }
    }
    return DaySummary(found)
  }

  func name(_ speaker: Speaker, in id: UUID, as name: String, isOwner: Bool) async -> Conversation? {
    do {
      if let library = processing.library, isFromPhone(id) {
        let updated = try await library.name(speaker.label, in: id, as: name, isOwner: isOwner)
        await loadFromPhone()
        return updated
      }
      guard let client = sync.client else {
        problem = "Esta conversación se procesó en una computadora que ya no está vinculada."
        return nil
      }
      let updated = try await client.name(speaker, in: id, as: name, isOwner: isOwner)
      try? await cache?.store(updated)
      await load()
      return updated
    } catch SyncError.rejected(status: 409), LocalLibrary.LibraryError.nameTaken {
      problem = "Ese nombre ya corresponde a otra persona."
    } catch SyncError.unreachable {
      problem = "La computadora no responde. Compruebe que esté encendida y en la misma red."
    } catch { problem = "No se pudo guardar el nombre." }
    return nil
  }

  func delete(_ conversation: Conversation) async -> Bool {
    do {
      let isFromPhone = isFromPhone(conversation.id)
      if !isFromPhone {
        guard let client = sync.client else {
          problem = "Esta conversación se procesó en una computadora que ya no está vinculada."
          return false
        }
        try await client.delete(conversation.id)
        fromComputer.removeAll { $0.id == conversation.id }
        try await cache?.store(fromComputer)
      }
      // The phone may keep its own version of the same talk, hidden behind the one from the computer.
      let removed = conversation.summary
      for own in fromPhone where own.id == removed.id || ProcessingPlan.covers(removed, own) {
        let recordings = try await processing.library?.delete(own.id) ?? []
        // The computer already erased the audio of its own conversations.
        if isFromPhone { try await sync.eraseFromComputer(recordings) }
      }
      await loadFromPhone()
      // The text about that day may tell what was deleted. The computer writes it again.
      if let report = report(of: ProcessingPlan.day(of: conversation.startedAt)) {
        reports.removeAll { $0.id == report.id }
        try await cache?.storeDays(reports)
      }
      try CaptureController.shared.store?.deleteSegments(overlapping: conversation.interval)
      return true
    } catch SyncError.unreachable {
      problem = "La computadora no responde. La conversación no se eliminó."
    } catch { problem = "No se pudo eliminar la conversación." }
    return false
  }

  private func isFromPhone(_ id: UUID) -> Bool { fromPhone.contains { $0.id == id } }
}

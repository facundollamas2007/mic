import ConversationCore
import Foundation
import Observation
import SyncCore

/// Every conversation, whether the PC or this phone processed it. Shows what is on the phone at once and updates it when
/// the PC answers.
@MainActor
@Observable
final class ConversationsController {
  private(set) var isLoading = false
  var problem: String?
  private var fromComputer: [ConversationSummary] = []
  private var fromPhone: [ConversationSummary] = []

  @ObservationIgnored private let cache: ConversationCache?
  @ObservationIgnored private let sync: SyncController
  @ObservationIgnored private let processing: ProcessingController

  private static let period: TimeInterval = 90 * 86_400

  init(sync: SyncController, processing: ProcessingController) {
    self.sync = sync
    self.processing = processing
    cache = try? ConversationCache(folder: .applicationSupportDirectory.appending(path: "Conversations"))
  }

  var summaries: [ConversationSummary] { ProcessingPlan.merge(computer: fromComputer, phone: fromPhone) }

  func loadFromPhone() async {
    fromPhone = await processing.library?.conversations().map(\.summary) ?? []
  }

  func load() async {
    await loadFromPhone()
    if fromComputer.isEmpty { fromComputer = await cache?.summaries() ?? [] }
    guard let client = sync.client, !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    do {
      fromComputer = try await client.conversations(from: .now - Self.period, to: .now + 86_400)
      try await cache?.store(fromComputer)
      // Kept on the phone so they can be read away from home.
      for summary in fromComputer where await cache?.conversation(summary.id)?.isCurrent(summary) != true {
        try await cache?.store(try await client.conversation(summary.id))
      }
    } catch SyncError.unreachable {
      // Expected away from home; the copy on the phone is still shown.
    } catch { problem = "No se pudieron actualizar las conversaciones." }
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
    for summary in summaries where Calendar.current.isDate(summary.startedAt, inSameDayAs: day) {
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
      try CaptureController.shared.store?.deleteSegments(overlapping: conversation.interval)
      return true
    } catch SyncError.unreachable {
      problem = "La computadora no responde. La conversación no se eliminó."
    } catch { problem = "No se pudo eliminar la conversación." }
    return false
  }

  private func isFromPhone(_ id: UUID) -> Bool { fromPhone.contains { $0.id == id } }
}

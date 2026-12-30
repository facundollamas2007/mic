import Foundation
import Observation
import SyncCore

/// Conversations processed by the PC. Shows the copy on the phone at once and updates it when the PC answers.
@MainActor
@Observable
final class ConversationsController {
  private(set) var summaries: [ConversationSummary] = []
  private(set) var isLoading = false
  var problem: String?

  @ObservationIgnored private let cache: ConversationCache?
  @ObservationIgnored private let sync: SyncController

  private static let period: TimeInterval = 90 * 86_400

  init(sync: SyncController) {
    self.sync = sync
    cache = try? ConversationCache(folder: .applicationSupportDirectory.appending(path: "Conversations"))
  }

  func load() async {
    if summaries.isEmpty { summaries = await cache?.summaries() ?? [] }
    guard let client = sync.client, !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    do {
      summaries = try await client.conversations(from: .now - Self.period, to: .now + 86_400)
      try await cache?.store(summaries)
      // Kept on the phone so they can be read away from home.
      for summary in summaries where await cache?.conversation(summary.id)?.isCurrent(summary) != true {
        try await cache?.store(try await client.conversation(summary.id))
      }
    } catch SyncError.unreachable {
      // Expected away from home; the copy on the phone is still shown.
    } catch { problem = "No se pudieron actualizar las conversaciones." }
  }

  func conversation(_ id: UUID) async -> Conversation? {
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
    guard let client = sync.client else {
      problem = "Para identificar a una persona debe haber una computadora vinculada."
      return nil
    }
    do {
      let updated = try await client.name(speaker, in: id, as: name, isOwner: isOwner)
      try? await cache?.store(updated)
      await load()
      return updated
    } catch SyncError.rejected(status: 409) {
      problem = "Ese nombre ya corresponde a otra persona."
    } catch SyncError.unreachable {
      problem = "La computadora no responde. Compruebe que esté encendida y en la misma red."
    } catch { problem = "No se pudo guardar el nombre." }
    return nil
  }

  func delete(_ conversation: Conversation) async -> Bool {
    guard let client = sync.client else {
      problem = "Para eliminar la conversación debe haber una computadora vinculada."
      return false
    }
    do {
      try await client.delete(conversation.id)
      summaries.removeAll { $0.id == conversation.id }
      try await cache?.store(summaries)
      try CaptureController.shared.store?.deleteSegments(overlapping: conversation.interval)
      return true
    } catch SyncError.unreachable {
      problem = "La computadora no responde. La conversación no se eliminó."
    } catch { problem = "No se pudo eliminar la conversación." }
    return false
  }
}

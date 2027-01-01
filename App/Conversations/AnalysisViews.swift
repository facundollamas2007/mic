import SwiftUI
import SyncCore

extension Analysis.Kind {
  var title: String {
    switch self {
    case .tasks: "Cosas para hacer"
    case .toDiscuss: "Cosas para hablar"
    case .promises: "Lo que otros dijeron que harían"
    case .decisions: "Decisiones y acuerdos"
    case .events: "Fechas"
    case .facts: "Datos para recordar"
    }
  }

  var symbol: String {
    switch self {
    case .tasks: "checklist"
    case .toDiscuss: "bubble.left.and.bubble.right"
    case .promises: "person.badge.clock"
    case .decisions: "checkmark.seal"
    case .events: "calendar"
    case .facts: "bookmark"
    }
  }
}

extension Conversation {
  /// A text written by the computer, with the names known today.
  func shown(_ text: String) -> String { withNames(text, name: \.displayName) }

  /// The person of a note: someone who was there, or a name that was mentioned.
  func person(_ label: String) -> String { speakers.first { $0.label == label }?.displayName ?? shown(label) }
}

/// A task, something to talk about, a date...
struct NoteRow: View {
  let note: Analysis.Note
  let conversation: Conversation

  var body: some View {
    Text(conversation.shown(note.text))
    let details = [note.person.map(conversation.person), note.when.map(Self.readable)].compactMap(\.self)
    if !details.isEmpty {
      Text(details.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
    }
  }

  /// "2027-01-15 21:00" or "2027-01-15T21:00" as the phone writes dates. Anything else is what was said, so it stays as it is.
  static func readable(_ when: String) -> String {
    let parts = when.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "T" })
    let format = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    guard let day = parts.first, let date = try? format.parse(String(day)) else { return when }
    let text = date.formatted(.dateTime.weekday(.wide).day().month(.wide))
    return parts.count > 1 ? "\(text), \(parts[1])" : text
  }
}

/// A fight, with what each person held, how it went and why.
struct FightRow: View {
  let fight: Analysis.Fight
  let conversation: Conversation

  var body: some View {
    Text(conversation.shown(fight.trigger)).font(.headline)
    if let intensity = fight.intensity {
      Text("Intensidad: \(intensity)").font(.footnote).foregroundStyle(.secondary)
    }
    ForEach(conversation.speakers.filter { fight.positions[$0.label] != nil }) { speaker in
      VStack(alignment: .leading, spacing: 2) {
        Text(speaker.displayName).font(.subheadline.bold()).foregroundStyle(conversation.color(of: speaker))
        Text(conversation.shown(fight.positions[speaker.label] ?? ""))
      }
    }
    heading("Puntos clave")
    ForEach(fight.keyPoints, id: \.self) { Text("• \(conversation.shown($0))") }
    heading("Cómo terminó")
    Text(conversation.shown(fight.outcome))
    heading("Análisis")
    Text(conversation.shown(fight.analysis))
  }

  private func heading(_ title: String) -> some View {
    Text(title).font(.subheadline.bold()).foregroundStyle(.secondary)
  }
}

struct TopicRow: View {
  let topic: Analysis.Topic
  let conversation: Conversation

  var body: some View {
    Text(conversation.shown(topic.title)).font(.headline)
    Text(conversation.shown(topic.summary))
  }
}

/// Shown where the findings would be when nobody has read the conversations yet.
struct NotReadYet: View {
  @Environment(SyncController.self) private var sync

  var body: some View {
    Section {
      LabeledContent("Resumen", value: "No disponible todavía")
    } footer: {
      Text(
        sync.server == nil
          ? "El resumen lo prepara la computadora vinculada. Este teléfono no tiene ninguna."
          : "La computadora vinculada lo prepara una vez por día, después de las 6, cuando nadie la está utilizando.")
    }
  }
}

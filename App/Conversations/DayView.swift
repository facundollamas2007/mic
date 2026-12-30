import SwiftUI
import SyncCore

/// The day as a whole: what was talked about, what is left to do and the fights, then people and times.
struct DayView: View {
  @Environment(ConversationsController.self) private var library
  let day: Date
  @State private var summary: DaySummary?

  var body: some View {
    List {
      if let summary {
        findings(summary)
        numbers(summary)
        people(summary)
      }
    }
    .overlay { if summary == nil { ProgressView() } }
    .navigationTitle(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if let summary {
        Button("Copiar el día", systemImage: "doc.on.doc") {
          UIPasteboard.general.string = summary.conversations.map(\.plainText).joined(separator: "\n\n")
        }
      }
    }
    .task(id: library.summaries) { summary = await library.summary(of: day) }
  }

  @ViewBuilder
  private func findings(_ summary: DaySummary) -> some View {
    if summary.analyzed == 0 {
      Section {
        LabeledContent("Temas, pendientes y peleas", value: "Sin analizar")
      } footer: {
        Text("No hay ningún servicio de análisis conectado.")
      }
    } else {
      section("Temas", summary.topics) { topic in
        Text(topic.title).font(.headline)
        Text(topic.summary)
      }
      section("Pendientes", summary.tasks) { task in
        Text(task.text)
        if let due = task.due { Text(due).font(.footnote).foregroundStyle(.secondary) }
      }
      section("Peleas", summary.fights) { fight in
        Text(fight.trigger).font(.headline)
        ForEach(fight.keyPoints, id: \.self) { Label($0, systemImage: "smallcircle.filled.circle") }
        Text(fight.outcome).foregroundStyle(.secondary)
      }
      if summary.analyzed < summary.conversations.count {
        Section {
          LabeledContent("Conversaciones sin analizar", value: "\(summary.conversations.count - summary.analyzed)")
        }
      }
    }
  }

  private func section<Item: Hashable & Sendable, Row: View>(
    _ title: String, _ items: [DaySummary.Finding<Item>], @ViewBuilder row: @escaping (Item) -> Row
  ) -> some View {
    Section(title) {
      if items.isEmpty { Text("Sin resultados").foregroundStyle(.secondary) }
      ForEach(items) { finding in
        NavigationLink(value: finding.conversation) {
          VStack(alignment: .leading, spacing: 6) {
            row(finding.item)
            Text(finding.startedAt.formatted(date: .omitted, time: .shortened))
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }

  private func numbers(_ summary: DaySummary) -> some View {
    Section("Actividad") {
      LabeledContent("Conversaciones", value: summary.conversations.count.formatted())
      LabeledContent("Tiempo con voces", value: CaptureFormat.duration(summary.talkSeconds))
      if summary.lostSeconds > 0 {
        LabeledContent("Audio perdido", value: CaptureFormat.duration(summary.lostSeconds))
      }
    }
  }

  private func people(_ summary: DaySummary) -> some View {
    Section("Personas") {
      ForEach(summary.people) { person in
        LabeledContent {
          Text(CaptureFormat.duration(person.seconds))
        } label: {
          Text(person.isOwner ? "Usted" : person.name)
          Text("\(person.conversations) \(person.conversations == 1 ? "conversación" : "conversaciones")")
        }
      }
      if summary.unknownVoices > 0 {
        LabeledContent("Voces sin identificar", value: summary.unknownVoices.formatted())
      }
    }
  }
}

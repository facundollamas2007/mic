import SwiftUI
import SyncCore

/// The day as a whole: how it went, the fights, what is left to do and to talk about, then people and times.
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
    if let report = library.report(of: day) {
      Section("Resumen") { Text(report.overview).textSelection(.enabled) }
    }
    if summary.analyzed == 0 {
      NotReadYet()
    } else {
      section("Peleas", "bolt", summary.fights) { FightRow(fight: $0, conversation: $1) }
      ForEach(Analysis.Kind.allCases) { kind in
        section(kind.title, kind.symbol, summary.notes(kind)) { NoteRow(note: $0, conversation: $1) }
      }
      section("Temas", "text.alignleft", summary.topics) { TopicRow(topic: $0, conversation: $1) }
      if summary.analyzed < summary.conversations.count {
        Section {
          LabeledContent("Conversaciones sin resumir", value: "\(summary.conversations.count - summary.analyzed)")
        }
      }
    }
  }

  @ViewBuilder
  private func section<Item: Hashable & Sendable, Row: View>(
    _ title: String, _ symbol: String, _ items: [DaySummary.Finding<Item>],
    @ViewBuilder row: @escaping (Item, Conversation) -> Row
  ) -> some View {
    if !items.isEmpty {
      Section {
        ForEach(items) { finding in
          NavigationLink(value: finding.conversation.id) {
            VStack(alignment: .leading, spacing: 6) {
              row(finding.item, finding.conversation)
              Text(finding.conversation.startedAt.formatted(date: .omitted, time: .shortened))
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }
      } header: {
        Label(title, systemImage: symbol)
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

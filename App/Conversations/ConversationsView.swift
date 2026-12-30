import SwiftUI
import SyncCore

struct ConversationsView: View {
  @Environment(ConversationsController.self) private var library

  private var days: [(day: Date, items: [ConversationSummary])] {
    Dictionary(grouping: library.summaries) { Calendar.current.startOfDay(for: $0.startedAt) }
      .map { ($0.key, $0.value.sorted { $0.startedAt > $1.startedAt }) }
      .sorted { $0.day > $1.day }
  }

  var body: some View {
    NavigationStack {
      List(days, id: \.day) { day, items in
        Section(day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
          NavigationLink(value: day) { Label("Resumen del día", systemImage: "calendar.day.timeline.left") }
          ForEach(items) { item in
            NavigationLink(value: item.id) { ConversationRow(summary: item) }
          }
        }
      }
      .overlay {
        if library.summaries.isEmpty {
          ContentUnavailableView(
            "No hay conversaciones", systemImage: "text.bubble",
            description: Text("Aparecerán aquí cuando la computadora vinculada procese las grabaciones."))
        }
      }
      .navigationTitle("Conversaciones")
      .navigationDestination(for: UUID.self) { ConversationView(id: $0) }
      .navigationDestination(for: Date.self) { DayView(day: $0) }
      .refreshable { await library.load() }
      .task { await library.load() }
    }
  }
}

private struct ConversationRow: View {
  let summary: ConversationSummary

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(summary.people).font(.headline).lineLimit(1)
        Spacer()
        if summary.hasGaps {
          Image(systemName: "waveform.slash").foregroundStyle(.secondary).accessibilityLabel("Con audio perdido")
        }
      }
      Text(summary.preview).lineLimit(2).foregroundStyle(.secondary)
      Text(
        "\(summary.startedAt.formatted(date: .omitted, time: .shortened)), \(CaptureFormat.duration(summary.seconds))"
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
    }
  }
}

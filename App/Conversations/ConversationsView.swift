import SwiftUI
import SyncCore

struct ConversationsView: View {
  @Environment(ConversationsController.self) private var library
  @Environment(ProcessingController.self) private var processing

  private var days: [(day: Date, items: [ConversationSummary])] {
    Dictionary(grouping: library.summaries) { ProcessingPlan.day(of: $0.startedAt) }
      .map { ($0.key, $0.value.sorted { $0.startedAt > $1.startedAt }) }
      .sorted { $0.day > $1.day }
  }

  var body: some View {
    NavigationStack {
      List {
        ProcessingSection()
        ForEach(days, id: \.day) { day, items in
          Section(day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
            NavigationLink(value: day) { Label("Resumen del día", systemImage: "calendar.day.timeline.left") }
            ForEach(items) { item in
              NavigationLink(value: item.id) { ConversationRow(summary: item) }
            }
          }
        }
        if library.summaries.isEmpty {
          ContentUnavailableView(
            "No hay conversaciones", systemImage: "text.bubble",
            description: Text("Aparecerán aquí cuando se procesen las grabaciones."))
        }
      }
      .navigationTitle("Conversaciones")
      .navigationDestination(for: UUID.self) { ConversationView(id: $0) }
      .navigationDestination(for: Date.self) { DayView(day: $0) }
      .refreshable { await reload() }
      .task { await reload() }
      .onChange(of: processing.status) { Task { await library.loadFromPhone() } }
    }
  }
}

extension ConversationsView {
  private func reload() async {
    await library.load()
    await processing.refresh()
  }
}

private struct ConversationRow: View {
  let summary: ConversationSummary

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(summary.title ?? summary.people).font(.headline).lineLimit(2)
        Spacer()
        if summary.hasGaps {
          Image(systemName: "waveform.slash").foregroundStyle(.secondary).accessibilityLabel("Con audio perdido")
        }
      }
      Text(summary.title == nil ? summary.preview : summary.people).lineLimit(2).foregroundStyle(.secondary)
      Text(
        "\(summary.startedAt.formatted(date: .omitted, time: .shortened)), \(CaptureFormat.duration(summary.seconds))"
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
    }
  }
}

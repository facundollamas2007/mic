import CaptureCore
import SwiftUI

/// Diagnostic screen of the pilot: is it recording, how much was missed, and why.
struct StatusView: View {
  @Environment(CaptureController.self) private var controller
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack {
      List {
        Section { status }
        if let problem = controller.problem { Section { warning(problem) } }
        if !controller.noticesAllowed {
          Section { warning("Las notificaciones están desactivadas. No se podrá avisar si la grabación se corta.") }
        }
        if let report = controller.today { ReportSections(report: report) }
        SyncSection()
        Section {
          NavigationLink("Grabaciones") { RecordingsView() }
        } footer: {
          Text("El audio se guarda cifrado en este teléfono y se elimina a los 7 días.")
        }
      }
      .navigationTitle("Estado")
      .refreshable { await controller.refresh() }
      .onChange(of: controller.phase) { Task { await controller.refresh() } }
      // The process stays alive while recording, so without this check it would keep refreshing a screen
      // nobody sees and spend battery all day.
      .task(id: scenePhase) {
        while scenePhase == .active, !Task.isCancelled {
          await controller.refresh()
          try? await Task.sleep(for: .seconds(15))
        }
      }
    }
  }

  private var status: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(controller.phase.title, systemImage: controller.phase.symbol)
        .font(.title2.bold())
      Text(controller.phase.detail)
        .foregroundStyle(.secondary)
      Button(buttonTitle) {
        Task { if controller.phase.isWanted { await controller.pause() } else { await controller.start() } }
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
    }
    .padding(.vertical, 8)
  }

  private var buttonTitle: String {
    switch controller.phase {
    case .stopped: "Iniciar grabación"
    case .paused: "Reanudar grabación"
    case .starting, .recording, .recovering: "Pausar grabación"
    }
  }

  private func warning(_ text: String) -> some View {
    Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
  }
}

private struct ReportSections: View {
  let report: CaptureReport

  var body: some View {
    Section("Hoy") {
      LabeledContent("Tiempo de escucha", value: CaptureFormat.duration(report.recordedSeconds))
      LabeledContent("Con voces, guardado", value: CaptureFormat.duration(report.storedSeconds))
      if let coverage = report.coverage {
        LabeledContent("Cobertura", value: CaptureFormat.percent(coverage))
      }
      LabeledContent("Pérdida sin motivo identificado", value: CaptureFormat.duration(report.unexplainedSeconds))
      if let points = report.batteryPointsPerHour {
        LabeledContent(
          "Consumo total del teléfono", value: "\(points.formatted(.number.precision(.fractionLength(1)))) % por hora")
      }
    }
    if !report.gaps.isEmpty {
      Section("Interrupciones") {
        ForEach(report.gaps.reversed()) { gap in
          VStack(alignment: .leading) {
            Text(gap.reason.title)
            Text("\(gap.start.formatted(date: .omitted, time: .shortened)), \(CaptureFormat.duration(gap.seconds))")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }
}

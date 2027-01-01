import SwiftUI
import SyncCore

/// What is left to process, and the button to do it without waiting for the night.
struct ProcessingSection: View {
  @Environment(ProcessingController.self) private var processing
  @Environment(ConversationsController.self) private var library

  var body: some View {
    Section {
      if processing.isRunning {
        progress
        Button("Detener", role: .cancel) { processing.stop() }
      } else {
        LabeledContent("Conversaciones por procesar", value: processing.backlog.ready.formatted())
        Button("Procesar ahora") { processing.processNow() }
      }
      if let computer = library.computer, computer.waitingRecordings > 0 {
        LabeledContent("Grabaciones en espera en la computadora", value: computer.waitingRecordings.formatted())
        if let since = computer.waitingSince {
          Text(
            "La computadora está ocupada desde las \(since.formatted(date: .omitted, time: .shortened)). "
              + "Las grabaciones se acumulan y se procesarán cuando quede libre."
          )
          .foregroundStyle(.secondary)
        }
      }
      if let computer = library.computer, computer.failedRecordings > 0 {
        LabeledContent(
          "Grabaciones que la computadora no pudo procesar", value: computer.failedRecordings.formatted())
      }
      if let text = processing.status.text { Text(text).foregroundStyle(.secondary) }
      if processing.backlog.stuck > 0 {
        Text("Conversaciones que este teléfono no pudo procesar: \(processing.backlog.stuck.formatted()).")
          .foregroundStyle(.secondary)
        if !processing.isRunning { Button("Reintentar") { Task { await processing.retryStuck() } } }
      }
      if processing.isNightSuspended {
        Text(
          "El procesamiento nocturno se desactivó porque la aplicación se cerró durante el último. "
            + "Se desactivó para no interrumpir la grabación.")
        Button("Activar el procesamiento nocturno") { processing.setNightSuspended(false) }
      }
    } footer: {
      Text(
        "La computadora vinculada recibe las grabaciones una vez por hora. Si no está disponible, se procesan en este "
          + "teléfono durante la noche, mientras se carga.")
    }
  }

  @ViewBuilder private var progress: some View {
    switch processing.status {
    case .downloadingModels(let fraction):
      ProgressView("Descargando los modelos de transcripción (634 MB, por única vez)", value: fraction)
    case .processing(let done, let total):
      ProgressView("Procesando \(min(done + 1, total)) de \(total)", value: Double(done), total: Double(max(total, 1)))
    default:
      ProgressView("Preparando el procesamiento", value: nil as Double?).progressViewStyle(.linear)
    }
  }
}

extension ProcessingController.Status {
  fileprivate var text: String? {
    switch self {
    case .idle: nil
    case .preparing, .downloadingModels, .processing:
      "Mantenga la aplicación en pantalla hasta que finalice. La grabación continúa."
    case .finished(let date): "Procesamiento completo a las \(date.formatted(date: .omitted, time: .shortened))."
    case .sentToComputer(let date):
      "Grabaciones enviadas a la computadora a las \(date.formatted(date: .omitted, time: .shortened))."
    case .stopped(let reason), .failed(let reason): reason
    }
  }
}

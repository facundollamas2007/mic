import CaptureCore
import Foundation

extension GapReason {
  var title: String {
    switch self {
    case .interruption: "Llamada u otra aplicación"
    case .stalledInput: "El micrófono dejó de entregar audio"
    case .silentInput: "El micrófono entregó una señal vacía"
    case .engineFailure: "No se pudo iniciar o guardar el audio"
    case .mediaServicesReset: "El sistema reinició los servicios de audio"
    case .processEnded: "La aplicación se cerró"
    }
  }

  var explanation: String { "Motivo: \(title). Abra la aplicación para reanudar la grabación." }
}

extension CapturePhase {
  var title: String {
    switch self {
    case .stopped: "Grabación detenida"
    case .starting: "Iniciando grabación"
    case .recording: "Grabación en curso"
    case .paused: "Grabación en pausa"
    case .recovering: "Grabación interrumpida"
    }
  }

  var detail: String {
    switch self {
    case .stopped: "Presione Iniciar para comenzar a grabar."
    case .starting: "Se está verificando la señal del micrófono."
    case .recording: "Se verificó la señal del micrófono. Puede bloquear el teléfono."
    case .paused: "No se registra audio hasta que se reanude."
    case .recovering(let reason): "\(reason.title). Se intenta reanudar en forma automática."
    }
  }

  var symbol: String {
    switch self {
    case .stopped: "mic.slash"
    case .starting: "hourglass"
    case .recording: "waveform"
    case .paused: "pause"
    case .recovering: "exclamationmark.triangle"
    }
  }
}

enum CaptureFormat {
  static func duration(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds.rounded()).formatted(
      .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
  }

  static func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(1))) }
}

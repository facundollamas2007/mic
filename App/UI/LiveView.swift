import CaptureCore
import SwiftUI

/// What the recorder is doing at this very moment.
struct LiveView: View {
  @Environment(CaptureController.self) private var controller
  @Environment(\.scenePhase) private var scenePhase
  @State private var live = LiveListening()

  var body: some View {
    let state = LiveState(phase: controller.phase, live: live)
    NavigationStack {
      List {
        Section {
          VStack(spacing: 20) {
            Image(systemName: state.symbol)
              .font(.system(.largeTitle, weight: .semibold))
              .imageScale(.large)
              .foregroundStyle(state.color)
              .symbolEffect(.variableColor.iterative, isActive: state == .voice)
              .contentTransition(.symbolEffect(.replace))
            VStack(spacing: 6) {
              Text(state.title).font(.title2.bold())
              Text(state.detail).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            LevelBars(moments: live.moments)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 16)
          .accessibilityElement(children: .combine)
        }
        Section {
          LabeledContent("Última voz detectada") {
            if let date = live.lastVoiceAt {
              TimelineView(.periodic(from: .now, by: 1)) { _ in Text(ago(date)) }
            } else {
              Text("Ninguna desde que se abrió la aplicación")
            }
          }
          LabeledContent("Seguridad de que hay una voz", value: confidence)
        }
        if let today = controller.today {
          Section("Hoy") {
            LabeledContent("Escuchado", value: CaptureFormat.duration(today.recordedSeconds))
            LabeledContent("Guardado con voces", value: CaptureFormat.duration(today.storedSeconds))
          }
        }
      }
      .navigationTitle("Ahora")
      .animation(.default, value: state)
      // Runs only while this screen is visible: the recorder stays alive all day and must not work for nobody.
      .task(id: scenePhase) {
        await controller.refresh()
        while scenePhase == .active, !Task.isCancelled {
          live = await controller.liveListening()
          try? await Task.sleep(for: .milliseconds(250))
        }
      }
    }
  }

  private var confidence: String {
    guard let last = live.moments.last else { return "Sin datos" }
    return last.voice.formatted(.percent.precision(.fractionLength(0)))
  }

  private func ago(_ date: Date) -> String {
    let seconds = Date.now.timeIntervalSince(date)
    return seconds < 2 ? "En este momento" : "Hace \(CaptureFormat.duration(seconds))"
  }
}

private enum LiveState: Equatable {
  case voice
  case tail
  case silence
  case waiting
  case notRecording(CapturePhase)

  init(phase: CapturePhase, live: LiveListening) {
    guard phase == .recording else {
      self = .notRecording(phase)
      return
    }
    // The detector hesitates between words, so a second without voice is still the same sentence.
    let recent = live.moments.suffix(4)
    if recent.isEmpty {
      self = .waiting
    } else if recent.contains(where: \.hasVoice) {
      self = .voice
    } else if recent.last?.isKept == true {
      self = .tail
    } else {
      self = .silence
    }
  }

  var title: String {
    switch self {
    case .voice: "Voces detectadas"
    case .tail: "Sin voces, finalizando"
    case .silence: "Escuchando, sin voces"
    case .waiting: "Iniciando la escucha"
    case .notRecording(let phase): phase.title
    }
  }

  var detail: String {
    switch self {
    case .voice: "El audio se está guardando."
    case .tail: "Se guardan unos segundos más por si continúa la conversación."
    case .silence: "No se guarda audio. Se guardará en cuanto se detecte una voz."
    case .waiting: "Se está recibiendo la señal del micrófono."
    case .notRecording(let phase): phase.detail
    }
  }

  var symbol: String {
    switch self {
    case .voice, .tail: "waveform"
    case .silence, .waiting: "ear"
    case .notRecording(let phase): phase.symbol
    }
  }

  var color: Color {
    switch self {
    case .voice: .red
    case .tail, .silence, .waiting: .secondary
    case .notRecording(let phase): phase.isWanted ? .orange : .secondary
    }
  }
}

/// The last ten seconds, as in the app icon: colored where there was a voice.
private struct LevelBars: View {
  let moments: [LiveListening.Moment]

  var body: some View {
    HStack(spacing: 3) {
      ForEach(0..<LiveListening.momentsShown, id: \.self) { index in
        let moment = moment(at: index)
        Capsule()
          .fill(moment?.hasVoice == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
          .frame(maxWidth: .infinity)
          .frame(height: 4 + 60 * (moment?.level ?? 0))
      }
    }
    .frame(height: 64)
    .animation(.linear(duration: 0.2), value: moments)
    .accessibilityHidden(true)
  }

  /// The newest moment is always at the right edge.
  private func moment(at index: Int) -> LiveListening.Moment? {
    let position = moments.count - LiveListening.momentsShown + index
    return moments.indices.contains(position) ? moments[position] : nil
  }
}

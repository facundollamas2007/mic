import SwiftUI
import SyncCore

/// The paired PC and what is left to send.
struct SyncSection: View {
  @Environment(SyncController.self) private var sync
  @State private var isUnpairing = false

  var body: some View {
    Section("Envío a la computadora") {
      if let server = sync.server {
        LabeledContent("Computadora", value: server.host)
        LabeledContent("Grabaciones pendientes", value: sync.pending.formatted())
        Text(sync.status.text).foregroundStyle(.secondary)
        Button("Enviar ahora") { sync.sync(now: true) }
          .disabled(sync.status.isSending)
        Button("Desvincular", role: .destructive) { isUnpairing = true }
          .confirmationDialog("¿Desvincular la computadora?", isPresented: $isUnpairing, titleVisibility: .visible) {
            Button("Desvincular", role: .destructive) { Task { await sync.unpair() } }
          } message: {
            Text("Las grabaciones ya enviadas permanecerán en la computadora.")
          }
      } else {
        Text(sync.status.text).foregroundStyle(.secondary)
      }
    }
  }
}

/// Asks before pairing. A code can come from anywhere, and accepting it decides who receives the audio.
struct PairingConfirmation: ViewModifier {
  @Environment(SyncController.self) private var sync

  func body(content: Content) -> some View {
    @Bindable var sync = sync
    content.alert("¿Vincular este teléfono?", isPresented: isPresented, presenting: sync.proposal) { link in
      Button("Vincular") { Task { await sync.accept(link) } }
      Button("Cancelar", role: .cancel) {}
    } message: { link in
      Text(
        "Las grabaciones se enviarán a \(link.host) una vez por hora, "
          + (link.worksAnywhere ? "por Wi-Fi o con datos móviles. " : "mientras responda en la red Wi-Fi. ")
          + "Confirme solo si usted generó este código."
          + (sync.server == nil ? "" : " Reemplazará a la computadora vinculada actualmente."))
    }
  }

  private var isPresented: Binding<Bool> {
    Binding(get: { sync.proposal != nil }, set: { if !$0 { sync.proposal = nil } })
  }
}

extension SyncController.Status {
  var isSending: Bool { if case .sending = self { true } else { false } }

  var text: String {
    switch self {
    case .notPaired: "Para vincular una computadora, escanee con la cámara el código QR que esta muestra."
    case .waitingForNetwork: "El envío comenzará cuando haya conexión."
    case .computerUnreachable: "La computadora no responde. Se volverá a intentar en forma automática."
    case .sending(let progress): "Enviando \(progress.sent) de \(progress.total)."
    case .upToDate(let date):
      "Último envío a las \(date.formatted(date: .omitted, time: .shortened)). Se realiza una vez por hora."
    case .failed(let message): message
    }
  }
}

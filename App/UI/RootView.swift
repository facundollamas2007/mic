import SwiftUI

struct RootView: View {
  @Environment(CaptureController.self) private var capture
  @Environment(ConversationsController.self) private var library

  var body: some View {
    @Bindable var library = library
    TabView {
      Tab("Ahora", systemImage: "waveform") { LiveView() }
      Tab("Conversaciones", systemImage: "text.bubble") { ConversationsView() }
      Tab("Grabación", systemImage: "gearshape") { StatusView() }
        .badge(capture.phase == .recording || capture.phase == .starting ? nil : Text("!"))
    }
    .alert("No se pudo completar la operación", isPresented: isPresented, presenting: library.problem) { _ in
      Button("Aceptar") {}
    } message: {
      Text($0)
    }
  }

  private var isPresented: Binding<Bool> {
    Binding(get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })
  }
}

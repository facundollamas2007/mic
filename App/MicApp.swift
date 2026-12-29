import SwiftUI

@main
struct MicApp: App {
  @Environment(\.scenePhase) private var scenePhase
  private let controller = CaptureController.shared

  var body: some Scene {
    WindowGroup {
      StatusView()
        .environment(controller)
        .task {
          // A decrypted copy can survive if the app was closed with the share sheet open.
          ExportedAudio.deleteAll()
          await controller.launch()
        }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await controller.becameActive() } }
    }
  }
}

import SwiftUI

@main
struct MicApp: App {
  @Environment(\.scenePhase) private var scenePhase
  private let controller = CaptureController.shared
  private let sync = SyncController.shared
  @State private var library = ConversationsController(sync: .shared)

  var body: some Scene {
    WindowGroup {
      RootView()
        .modifier(PairingConfirmation())
        .environment(controller)
        .environment(sync)
        .environment(library)
        .onOpenURL { sync.open($0) }
        .task {
          // A decrypted copy can survive if the app was closed with the share sheet open.
          ExportedAudio.deleteAll()
          await controller.launch()
          await sync.launch(store: controller.store)
        }
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active else { return }
      Task {
        await controller.becameActive()
        await sync.launch(store: controller.store)
        await sync.refresh()
      }
    }
  }
}

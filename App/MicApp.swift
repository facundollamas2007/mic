import ProcessingCore
import SwiftUI

@main
struct MicApp: App {
  @Environment(\.scenePhase) private var scenePhase
  private let controller = CaptureController.shared
  private let sync = SyncController.shared
  private let processing = ProcessingController.shared
  @State private var library = ConversationsController(sync: .shared, processing: .shared)

  init() { processing.registerNightRun() }

  var body: some Scene {
    WindowGroup {
      RootView()
        .modifier(PairingConfirmation())
        .environment(controller)
        .environment(sync)
        .environment(processing)
        .environment(library)
        .onOpenURL { sync.open($0) }
        .task {
          // A decrypted copy can survive if the app was closed with the share sheet open.
          ExportedAudio.deleteAll()
          ProcessingBenchmark.deleteResult()
          await controller.launch()
          sync.onDelivery = { await library.checkForReport() }
          await sync.launch(store: controller.store)
          await processing.launch(store: controller.store)
          let minutes = UserDefaults.standard.double(forKey: "benchmark")
          if minutes > 0, let store = controller.store {
            let hardware = UserDefaults.standard.string(forKey: "hardware").flatMap(SpeechEngine.Hardware.init)
            await ProcessingBenchmark.run(minutes: minutes, hardware: hardware ?? .neuralEngine, store: store)
          }
          // Only from a terminal: `devicectl device process launch ... -- -comparePower engine,measurement`
          if let names = UserDefaults.standard.string(forKey: "comparePower") {
            await controller.comparePower(names.split(separator: ",").compactMap { AudioSetup(rawValue: String($0)) })
          }
        }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { processing.leftScreen() }
      guard phase == .active else { return }
      Task {
        await controller.becameActive()
        await sync.launch(store: controller.store)
        await sync.refresh()
        await processing.launch(store: controller.store)
      }
    }
  }
}

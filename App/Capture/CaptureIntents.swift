import AppIntents

/// Lets the Action button, Shortcuts and Siri start the recorder. iOS only allows the microphone to start
/// from the foreground, so this one opens the app.
struct StartCaptureIntent: AppIntent {
  static let title: LocalizedStringResource = "Iniciar grabación"
  static let supportedModes: IntentModes = .foreground(.immediate)

  @MainActor
  func perform() async throws -> some IntentResult {
    await CaptureController.shared.start()
    return .result()
  }
}

struct PauseCaptureIntent: AppIntent {
  static let title: LocalizedStringResource = "Pausar grabación"

  @MainActor
  func perform() async throws -> some IntentResult {
    await CaptureController.shared.pause()
    return .result()
  }
}

struct MicShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: StartCaptureIntent(), phrases: ["Iniciar grabación en \(.applicationName)"],
      shortTitle: "Iniciar grabación", systemImageName: "mic")
    AppShortcut(
      intent: PauseCaptureIntent(), phrases: ["Pausar grabación en \(.applicationName)"],
      shortTitle: "Pausar grabación", systemImageName: "pause")
  }
}

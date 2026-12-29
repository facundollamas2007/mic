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

/// For automations that run many times a day, such as opening another app. Does nothing while recording works,
/// and brings Mic to the front only if iOS closed it.
struct CheckCaptureIntent: AppIntent {
  static let title: LocalizedStringResource = "Comprobar grabación"
  static let description = IntentDescription(
    "Verifica que la grabación siga activa. Solo abre la aplicación si es necesario reanudarla.")
  static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

  @MainActor
  func perform() async throws -> some IntentResult {
    guard await CaptureController.shared.needsForeground() else { return .result() }
    try await continueInForeground(alwaysConfirm: false)
    await CaptureController.shared.launch()
    await CaptureController.shared.becameActive()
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
      intent: CheckCaptureIntent(), phrases: ["Comprobar grabación en \(.applicationName)"],
      shortTitle: "Comprobar grabación", systemImageName: "checkmark.circle")
    AppShortcut(
      intent: PauseCaptureIntent(), phrases: ["Pausar grabación en \(.applicationName)"],
      shortTitle: "Pausar grabación", systemImageName: "pause")
  }
}

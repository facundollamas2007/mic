import UserNotifications

/// Local notifications. They never mention recorded content.
struct CaptureNotices {
  private static let silenceIdentifier = "capture.silence"
  private static let alertIdentifier = "capture.alert"

  static let usualDelay: TimeInterval = 180
  /// iOS never lets an app record during a call, so a call alone is not a reason to warn right away.
  static let interruptionDelay: TimeInterval = 600

  func requestPermission() async -> Bool {
    (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
  }

  /// A dead process cannot warn anyone, so this notice is scheduled ahead and pushed back while recording
  /// works. If the app dies, nothing pushes it back and iOS shows it.
  func armSilenceNotice(after delay: TimeInterval) async {
    await schedule(
      Self.silenceIdentifier, title: "No se pudo verificar la grabación",
      body: "Abra la aplicación para comprobar el estado y reanudar la grabación.", after: delay)
  }

  func disarmSilenceNotice() {
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.silenceIdentifier])
  }

  func showAlert(_ body: String) async {
    await schedule(Self.alertIdentifier, title: "La grabación se interrumpió", body: body, after: 1)
  }

  /// Says nothing about the content: notifications can be read on a locked phone.
  func announceReport() async {
    await schedule(
      "conversations.report", title: "Resumen disponible",
      body: "El resumen del último día está listo en la sección Conversaciones.", after: 1)
  }

  private func schedule(_ identifier: String, title: String, body: String, after delay: TimeInterval) async {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    try? await UNUserNotificationCenter.current().add(request)
  }
}

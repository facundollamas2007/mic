import CaptureCore
import Network
import OSLog
import Observation
import SyncCore
import UIKit

/// Sends recordings to the paired PC once an hour while it answers, or when the person asks.
///
/// The phone is awake all day because it records, and an hour of voices is about ten megabytes, so this does not
/// wait for the charger. Uploads run inside the app instead of in a system background session because the app is already awake
/// all day while it records. If recording is paused, sending waits until the app is opened.
@MainActor
@Observable
final class SyncController {
  static let shared = SyncController()

  enum Status: Equatable {
    case notPaired
    case waitingForNetwork
    case computerUnreachable
    case sending(Uploader.Progress)
    case upToDate(Date)
    case failed(String)
  }

  private(set) var status: Status = .notPaired
  private(set) var server: HomeServer?
  private(set) var pending = 0
  /// A scanned code that the person still has to accept.
  var proposal: PairingLink?

  private static let account = "home-server-v1"
  private static let lastKey = "lastSending"
  /// How often it checks whether an hour has passed, or whether a computer that did not answer is back.
  private static let interval: Duration = .seconds(600)

  @ObservationIgnored private var uploader: Uploader?
  @ObservationIgnored private var run: Task<Void, Never>?
  @ObservationIgnored private var isOnWiFi = false
  @ObservationIgnored private var isOnline = false
  @ObservationIgnored private let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
  @ObservationIgnored private let anyNetwork = NWPathMonitor()
  /// Called after each delivery.
  @ObservationIgnored var onDelivery: @MainActor () async -> Void = {}
  @ObservationIgnored private let log = Logger(subsystem: "com.facundollamas.mic", category: "sync")

  private init() {}

  func launch(store: SegmentStore?) async {
    guard uploader == nil, let store else { return }
    uploader = Uploader(store: store, ledger: store.directory.appending(path: "uploaded.json"))
    do {
      server = try DeviceKeychain.read(Self.account).map { try JSONDecoder().decode(HomeServer.self, from: $0) }
    } catch { fail("No se pudieron leer los datos de la computadora vinculada.", error) }
    observe()
    await refresh()
  }

  /// For reading conversations, which does not follow the sending rules: it only reaches the local network.
  var client: ServerClient? { server.flatMap { try? ServerClient($0) } }

  // MARK: - Pairing

  func open(_ url: URL) {
    guard let link = PairingLink(url) else {
      status = .failed("El código no es válido o no corresponde a una computadora de la red local.")
      return
    }
    proposal = link
  }

  func accept(_ link: PairingLink) async {
    guard let uploader else {
      status = .failed(
        "El almacenamiento de grabaciones no está disponible. Abra la aplicación nuevamente e inténtelo otra vez.")
      return
    }
    do {
      let paired = try await ServerClient.pair(link, deviceName: UIDevice.current.name)
      await stop()
      try DeviceKeychain.delete(Self.account)
      try DeviceKeychain.add(try JSONEncoder().encode(paired), as: Self.account)
      try await uploader.reset()
      lastSent = nil
      server = paired
      await refresh()
      sync()
    } catch SyncError.unreachable {
      status = .failed(
        "No se pudo contactar a la computadora. Compruebe que esté encendida y que ambos dispositivos estén en la misma red, y escanee el código nuevamente."
      )
    } catch { report(error) }
  }

  func unpair() async {
    await stop()
    do {
      try DeviceKeychain.delete(Self.account)
      server = nil
      status = .notPaired
    } catch { fail("No se pudo desvincular la computadora.", error) }
  }

  // MARK: - Sending

  func refresh() async {
    pending = (try? await uploader?.pendingCount()) ?? pending
    if server == nil, case .failed = status { return }
    if server == nil {
      status = .notPaired
    } else if run == nil {
      showWaiting()
    }
  }

  /// Recordings the computer already has. Without a paired computer there is nobody to process them.
  func sentRecordings() async -> Set<UUID> { server == nil ? [] : await uploader?.confirmed ?? [] }

  /// For a conversation deleted on the phone, whose audio the computer may already have.
  func eraseFromComputer(_ recordings: Set<UUID>) async throws {
    guard server != nil, !recordings.isEmpty else { return }
    try await uploader?.erase(recordings)
    sync(now: true)
  }

  /// At home it only uses WiFi. With an address that answers from anywhere it also uses mobile data.
  private var canSend: Bool { server?.worksAnywhere == true ? isOnline : isOnWiFi }

  /// `now` does not wait for the hour, but never skips the network rules.
  func sync(now: Bool = false) {
    guard let server, let uploader, run == nil else { return }
    guard canSend, now || ProcessingPlan.isSendingDue(last: lastSent) else { return showWaiting() }
    run = Task {
      defer { run = nil }
      do {
        let client = try ServerClient(server)
        guard await client.isReachable() else { throw SyncError.unreachable }
        try await uploader.run(
          with: client,
          shouldContinue: { await self.canSend && !Task.isCancelled },
          onProgress: { await self.show($0) })
        if canSend, !Task.isCancelled { lastSent = .now }
        showWaiting()
        await onDelivery()
      } catch is CancellationError {} catch { report(error) }
      pending = (try? await uploader.pendingCount()) ?? pending
    }
  }

  /// False if the computer did not answer, so someone else has to do its work.
  func sendAndWait() async -> Bool {
    let start = Date.now
    // One already going may have started before the last recordings were finished.
    await run?.value
    sync(now: true)
    await run?.value
    return lastSent.map { $0 >= start } ?? false
  }

  private var lastSent: Date? {
    get { UserDefaults.standard.object(forKey: Self.lastKey) as? Date }
    set { UserDefaults.standard.set(newValue, forKey: Self.lastKey) }
  }

  private func showWaiting() {
    if !canSend {
      status = .waitingForNetwork
    } else if let lastSent, !ProcessingPlan.isSendingDue(last: lastSent) {
      status = .upToDate(lastSent)
    }
  }

  private func show(_ progress: Uploader.Progress) {
    status = .sending(progress)
    pending = progress.total - progress.sent
  }

  private func stop() async {
    run?.cancel()
    await run?.value
  }

  private func observe() {
    wifi.pathUpdateHandler = { [weak self] path in
      let connected = path.status == .satisfied
      Task { @MainActor in
        self?.isOnWiFi = connected
        self?.sync()
      }
    }
    anyNetwork.pathUpdateHandler = { [weak self] path in
      let connected = path.status == .satisfied
      Task { @MainActor in
        self?.isOnline = connected
        self?.sync()
      }
    }
    wifi.start(queue: .main)
    anyNetwork.start(queue: .main)
    Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.interval, tolerance: .seconds(60))
        self?.sync()
      }
    }
  }

  // MARK: - Failures

  private func report(_ error: any Error) {
    switch error as? SyncError {
    case .unreachable: status = .computerUnreachable
    case .wrongServer: fail("La computadora que respondió no es la vinculada. No se envió ninguna grabación.", error)
    case .notAuthorized: fail("La computadora ya no acepta este teléfono. Vincúlelo nuevamente.", error)
    case .pairingRejected: fail("El código venció o ya se utilizó. Genere uno nuevo en la computadora.", error)
    case .rejected(status: 507): fail("La computadora no tiene espacio disponible suficiente.", error)
    case .rejected, .invalidResponse, nil: fail("No se pudo completar el envío.", error)
    }
  }

  private func fail(_ message: String, _ error: any Error) {
    status = .failed(message)
    log.error("\(String(describing: type(of: error)), privacy: .public) \((error as NSError).code)")
  }
}

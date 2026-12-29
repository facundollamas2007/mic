import CaptureCore
import Network
import OSLog
import Observation
import SyncCore
import UIKit

/// Decides when recordings travel to the paired PC: on WiFi, while charging, or when the person asks.
///
/// Uploads run inside the app instead of in a system background session because the app is already awake
/// all day while it records. If recording is paused, sending waits until the app is opened.
@MainActor
@Observable
final class SyncController {
  static let shared = SyncController()

  enum Status: Equatable {
    case notPaired
    case waitingForCharger
    case waitingForWiFi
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
  private static let interval: Duration = .seconds(600)

  @ObservationIgnored private var uploader: Uploader?
  @ObservationIgnored private var run: Task<Void, Never>?
  @ObservationIgnored private var isOnWiFi = false
  @ObservationIgnored private let network = NWPathMonitor(requiredInterfaceType: .wifi)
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

  /// For reading conversations, which needs neither charger nor WiFi rules: it only reaches the local network.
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
      server = paired
      await refresh()
      sync()
    } catch SyncError.unreachable {
      status = .failed(
        "No se pudo contactar a la computadora. Compruebe que esté encendida y en la misma red, y escanee el código nuevamente."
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
    } else if run == nil, let reason = waitingReason(manual: false) {
      status = reason
    }
  }

  /// `manual` skips the charger, never the WiFi.
  func sync(manual: Bool = false) {
    guard let server, let uploader, run == nil else { return }
    if let reason = waitingReason(manual: manual) {
      status = reason
      return
    }
    run = Task {
      defer { run = nil }
      do {
        let client = try ServerClient(server)
        guard await client.isReachable() else { throw SyncError.unreachable }
        try await uploader.run(
          with: client,
          shouldContinue: { await self.waitingReason(manual: manual) == nil && !Task.isCancelled },
          onProgress: { await self.show($0) })
        status = waitingReason(manual: manual) ?? .upToDate(.now)
      } catch is CancellationError {} catch { report(error) }
      pending = (try? await uploader.pendingCount()) ?? pending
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

  private func waitingReason(manual: Bool) -> Status? {
    if !isOnWiFi { return .waitingForWiFi }
    let battery = UIDevice.current.batteryState
    return manual || battery == .charging || battery == .full ? nil : .waitingForCharger
  }

  private func observe() {
    network.pathUpdateHandler = { [weak self] path in
      let connected = path.status == .satisfied
      Task { @MainActor in
        self?.isOnWiFi = connected
        self?.sync()
      }
    }
    network.start(queue: .main)
    NotificationCenter.default.addObserver(
      forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.sync() }
    }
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

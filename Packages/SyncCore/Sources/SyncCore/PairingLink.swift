import Foundation
import Network

/// What the QR shown by the PC contains. Anyone can print a QR, so nothing in it is trusted until the
/// person confirms, and it can only point to a computer on the local network.
public struct PairingLink: Equatable, Sendable, Identifiable {
  public static let scheme = "mic-pair"

  public let host: String
  public let port: Int
  /// SHA-256 of the server's certificate, in lowercase hexadecimal.
  public let pin: String
  public let code: String

  public var id: String { code }

  public init?(_ url: URL) {
    guard url.scheme == Self.scheme, url.host() == "v1",
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    func value(_ name: String) -> String? {
      let found = items.filter { $0.name == name }
      return found.count == 1 ? found[0].value : nil
    }
    guard let host = value("host"), LocalNetwork.contains(host),
      let port = value("port").flatMap({ Int($0) }), (1024...65_535).contains(port),
      let pin = value("pin"), pin.wholeMatch(of: /[0-9a-f]{64}/) != nil,
      let code = value("code"), (20...100).contains(code.count)
    else { return nil }
    self.host = host
    self.port = port
    self.pin = pin
    self.code = code
  }
}

enum LocalNetwork {
  /// Private IPv4 addresses and Bonjour names. Recordings must never be sent to the internet.
  static func contains(_ host: String) -> Bool {
    if host.wholeMatch(of: /[A-Za-z0-9-]{1,63}\.local/) != nil { return true }
    // Leading zeros are refused because some code reads them as octal: 010.0.0.1 could mean 8.0.0.1.
    guard host.wholeMatch(of: /(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}/) != nil, let address = IPv4Address(host) else {
      return false
    }
    let bytes = [UInt8](address.rawValue)
    switch (bytes[0], bytes[1]) {
    case (10, _), (192, 168), (172, 16...31), (127, _): return true
    default: return false
    }
  }
}

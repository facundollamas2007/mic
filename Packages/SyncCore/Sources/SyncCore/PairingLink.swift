import Foundation
import Network

/// What the QR shown by the PC contains. Anyone can print a QR, so nothing in it is trusted until the
/// person confirms, and it can only point to a computer on the local network or to the one address built into the app.
public struct PairingLink: Equatable, Sendable, Identifiable {
  public static let scheme = "mic-pair"

  public let host: String
  public let port: Int
  /// SHA-256 of the server's certificate, in lowercase hexadecimal.
  public let pin: String
  public let code: String

  public var id: String { code }
  /// Whether the computer also answers away from home, using mobile data.
  public var worksAnywhere: Bool { AllowedHost.isOutside(host) }

  public init?(_ url: URL) {
    guard url.scheme == Self.scheme, url.host() == "v1",
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    func value(_ name: String) -> String? {
      let found = items.filter { $0.name == name }
      return found.count == 1 ? found[0].value : nil
    }
    guard let host = value("host"), AllowedHost.contains(host),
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

/// Where recordings may be sent. Never to any other place, whatever a code says.
enum AllowedHost {
  /// The one address on the internet this copy of the app accepts, written into it when it is built (`MIC_HOME_HOST`).
  /// It only passes sealed traffic on to the computer at home, whose certificate is pinned.
  static let outside = (Bundle.main.object(forInfoDictionaryKey: "MICHomeHost") as? String).flatMap {
    $0.isEmpty ? nil : $0
  }

  static func contains(_ host: String, outside: String? = outside) -> Bool {
    isLocal(host) || isOutside(host, outside: outside)
  }

  /// Whether it also answers away from home.
  static func isOutside(_ host: String, outside: String? = outside) -> Bool { outside != nil && host == outside }

  /// Private IPv4 addresses and Bonjour names.
  static func isLocal(_ host: String) -> Bool {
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

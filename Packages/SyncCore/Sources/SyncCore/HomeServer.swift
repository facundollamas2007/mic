import Foundation

/// The paired PC and the credential it gave this phone. Stored whole in the Keychain.
public struct HomeServer: Codable, Equatable, Sendable {
  public let host: String
  public let port: Int
  public let pin: String
  public let deviceID: UUID
  let token: String

  /// Whether it also answers away from home, using mobile data.
  public var worksAnywhere: Bool { AllowedHost.isOutside(host) }
}

public enum SyncError: Error, Equatable, Sendable {
  /// The PC did not answer: off, asleep, or the phone is on another network.
  case unreachable
  /// Something answered, but it is not the paired PC.
  case wrongServer
  /// The PC no longer accepts this phone.
  case notAuthorized
  case pairingRejected
  case rejected(status: Int)
  case invalidResponse
}

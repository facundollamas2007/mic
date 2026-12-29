import CryptoKit
import Foundation
import Security

/// Wraps the one-time key of each segment. The PC will get its own implementation when it is paired.
public protocol KeyWrapping: Sendable {
  func wrap(_ key: SymmetricKey, segment: UUID) throws -> Data
  func unwrap(_ wrapped: Data, segment: UUID) throws -> SymmetricKey
}

/// Wraps segment keys with a master key.
public struct MasterKeyWrapper: KeyWrapping {
  private let master: SymmetricKey

  public init(master: SymmetricKey) { self.master = master }

  public func wrap(_ key: SymmetricKey, segment: UUID) throws -> Data {
    let raw = key.withUnsafeBytes { Data($0) }
    guard let sealed = try AES.GCM.seal(raw, using: master, authenticating: segment.data).combined else {
      throw CaptureError.corruptSegment
    }
    return sealed
  }

  public func unwrap(_ wrapped: Data, segment: UUID) throws -> SymmetricKey {
    do {
      let box = try AES.GCM.SealedBox(combined: wrapped)
      return SymmetricKey(data: try AES.GCM.open(box, using: master, authenticating: segment.data))
    } catch { throw CaptureError.corruptSegment }
  }
}

/// Keeps the master key in the Keychain of this device only: never in iCloud, backups or files.
public enum KeyVault {
  private static let service = "com.facundollamas.mic.capture"
  private static let account = "master-key-v1"

  public static func masterKey() throws -> SymmetricKey {
    var query = base
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    switch status {
    case errSecSuccess:
      guard let data = item as? Data, data.count == 32 else { throw CaptureError.keychain(status: status) }
      return SymmetricKey(data: data)
    case errSecItemNotFound:
      return try createKey()
    default:
      // Never create a new key on another error: it would orphan every stored recording.
      throw CaptureError.keychain(status: status)
    }
  }

  private static var base: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  private static func createKey() throws -> SymmetricKey {
    let key = SymmetricKey(size: .bits256)
    var attributes = base
    attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    // Readable while locked, because segments are created with the screen off.
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(attributes as CFDictionary, nil)
    guard status == errSecSuccess else { throw CaptureError.keychain(status: status) }
    return key
  }
}

extension UUID {
  var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}

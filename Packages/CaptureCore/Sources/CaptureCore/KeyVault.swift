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

/// The one place that talks to the Keychain. Items stay on this device: never in iCloud, backups or files.
public enum DeviceKeychain {
  private static let service = "com.facundollamas.mic.capture"

  public static func read(_ account: String) throws -> Data? {
    var query = item(account)
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw CaptureError.keychain(status: status) }
    return data
  }

  public static func add(_ data: Data, as account: String) throws {
    var attributes = item(account)
    attributes[kSecValueData as String] = data
    // Readable while locked, because recording and uploading happen with the screen off.
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(attributes as CFDictionary, nil)
    guard status == errSecSuccess else { throw CaptureError.keychain(status: status) }
  }

  public static func delete(_ account: String) throws {
    let status = SecItemDelete(item(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw CaptureError.keychain(status: status)
    }
  }

  private static func item(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }
}

public enum KeyVault {
  private static let account = "master-key-v1"

  /// Creates the key only when there is none. On any other error it throws: a new key would orphan every
  /// stored recording.
  public static func masterKey() throws -> SymmetricKey {
    if let data = try DeviceKeychain.read(account) {
      guard data.count == 32 else { throw CaptureError.keychain(status: errSecDecode) }
      return SymmetricKey(data: data)
    }
    let key = SymmetricKey(size: .bits256)
    try DeviceKeychain.add(key.withUnsafeBytes { Data($0) }, as: account)
    return key
  }
}

extension UUID {
  var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}

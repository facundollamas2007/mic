import Foundation
import Testing

@testable import SyncCore

@Suite struct PairingLinkTests {
  private let pin = String(repeating: "ab", count: 32)
  private let code = String(repeating: "c", count: 43)

  private func link(
    scheme: String = "mic-pair", host: String = "192.168.1.10", port: String = "8720", pin: String? = nil,
    extra: String = ""
  ) -> PairingLink? {
    URL(string: "\(scheme)://v1?host=\(host)&port=\(port)&pin=\(pin ?? self.pin)&code=\(code)\(extra)")
      .flatMap(PairingLink.init)
  }

  @Test(arguments: [
    "192.168.1.10", "10.0.0.4", "172.16.0.1", "172.31.255.1", "studio.local",
  ])
  func acceptsComputersOnTheLocalNetwork(host: String) {
    #expect(link(host: host)?.host == host)
  }

  @Test(arguments: [
    "8.8.8.8", "100.64.0.1", "172.32.0.1", "192.169.1.1", "example.com", "studio.local.example.com",
    "192.168.1.10.example.com",
    "evil.com%2F.local", "user@studio.local", "0x7f.1", "010.0.0.4", "192.168.01.1", "192.168.1", "", "[::1]",
  ])
  func rejectsAnythingElse(host: String) { #expect(link(host: host) == nil) }

  @Test func onlyOneAddressOfTheInternetIsAccepted() {
    #expect(AllowedHost.contains("203.0.113.7", outside: "203.0.113.7"))
    #expect(AllowedHost.isOutside("203.0.113.7", outside: "203.0.113.7"))
    #expect(!AllowedHost.contains("203.0.113.8", outside: "203.0.113.7"))
    #expect(!AllowedHost.contains("", outside: nil))
    #expect(!AllowedHost.isOutside("192.168.1.10", outside: "203.0.113.7"))
  }

  @Test func rejectsMalformedLinks() {
    #expect(link() != nil)
    #expect(link(scheme: "https") == nil)
    #expect(link(port: "80") == nil)
    #expect(link(port: "99999") == nil)
    #expect(link(pin: "abc") == nil)
    #expect(link(pin: String(repeating: "zz", count: 32)) == nil)
    #expect(link(extra: "&host=10.0.0.9") == nil, "a repeated field is ambiguous")
  }
}

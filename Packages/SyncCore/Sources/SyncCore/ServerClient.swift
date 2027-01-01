import CaptureCore
import CryptoKit
import Foundation

/// Talks to the paired PC over TLS, and only if it presents exactly the certificate seen when pairing.
public final class ServerClient: Sendable {
  private let base: URL
  private let token: String?
  private let session: URLSession
  private let gate: CertificateGate

  public convenience init(_ server: HomeServer) throws {
    try self.init(host: server.host, port: server.port, pin: server.pin, token: server.token)
  }

  private init(host: String, port: Int, pin: String, token: String?) throws {
    guard AllowedHost.contains(host), let base = URL(string: "https://\(host):\(port)") else {
      throw SyncError.invalidResponse
    }
    self.base = base
    self.token = token
    gate = CertificateGate(pin: pin)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.allowsCellularAccess = AllowedHost.isOutside(host)
    configuration.timeoutIntervalForRequest = 20
    configuration.httpMaximumConnectionsPerHost = 8
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
    session = URLSession(configuration: configuration, delegate: gate, delegateQueue: nil)
  }

  deinit { session.finishTasksAndInvalidate() }

  public static func pair(_ link: PairingLink, deviceName: String) async throws -> HomeServer {
    struct Body: Encodable {
      let code: String
      let deviceName: String
      enum CodingKeys: String, CodingKey {
        case code
        case deviceName = "device_name"
      }
    }
    struct Answer: Decodable {
      let deviceId: UUID
      let token: String
    }
    let client = try ServerClient(host: link.host, port: link.port, pin: link.pin, token: nil)
    do {
      let answer: Answer = try await client.post("v1/pair", Body(code: link.code, deviceName: deviceName))
      return HomeServer(
        host: link.host, port: link.port, pin: link.pin, deviceID: answer.deviceId, token: answer.token)
    } catch SyncError.rejected(status: 403) { throw SyncError.pairingRejected }
  }

  public func isReachable() async -> Bool {
    var request = URLRequest(url: base.appending(path: "v1/health"))
    request.timeoutInterval = 5
    return (try? await send(request)) != nil
  }

  func missing(_ ids: [UUID]) async throws -> Set<UUID> {
    struct Question: Encodable {
      let ids: [UUID]
      /// The computer files what was said by the hour of the person.
      let timezone = TimeZone.current.identifier
    }
    struct Answer: Decodable { let missing: [UUID] }
    let answer: Answer = try await post("v1/segments/missing", Question(ids: ids))
    return Set(answer.missing)
  }

  func erase(_ ids: [UUID]) async throws {
    try await perform("POST", "v1/segments/erase", body: try JSONEncoder().encode(["ids": ids]))
  }

  func upload(_ segment: StoredSegment, key: Data) async throws {
    var request = URLRequest(url: base.appending(path: "v1/segments/\(segment.id.uuidString.lowercased())"))
    request.httpMethod = "PUT"
    request.setValue(key.base64EncodedString(), forHTTPHeaderField: "X-Segment-Key")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    _ = try await send(request, file: segment.url)
  }

  /// Tells the PC that nothing older than `moment` is left to send, so it can close the last conversation.
  func reportSent(until moment: Date) async throws {
    // The computer needs to know where the person is to tell which day something was said.
    let body = try JSONEncoder().encode([
      "moment": moment.formatted(.iso8601), "timezone": TimeZone.current.identifier,
    ])
    try await perform("PUT", "v1/sent-until", body: body)
  }

  private func post<Answer: Decodable>(_ path: String, _ body: some Encodable) async throws -> Answer {
    try await call("POST", path, body: try JSONEncoder().encode(body))
  }

  func call<Answer: Decodable>(
    _ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil
  ) async throws -> Answer {
    let data = try await perform(method, path, query: query, body: body)
    guard let answer = try? ContractCoding.decoder.decode(Answer.self, from: data) else {
      throw SyncError.invalidResponse
    }
    return answer
  }

  @discardableResult
  func perform(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil) async throws -> Data {
    let url = base.appending(path: path)
    var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
    request.httpMethod = method
    if let body {
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return try await send(request)
  }

  private func send(_ request: URLRequest, file: URL? = nil) async throws -> Data {
    var request = request
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    let data: Data
    let response: URLResponse
    do {
      (data, response) =
        if let file { try await session.upload(for: request, fromFile: file) } else {
          try await session.data(for: request)
        }
    } catch is CancellationError { throw CancellationError() } catch let error as URLError {
      if error.code == .cancelled, Task.isCancelled { throw CancellationError() }
      throw gate.rejectedServer ? SyncError.wrongServer : SyncError.unreachable
    }
    switch (response as? HTTPURLResponse)?.statusCode {
    case .some(200..<300): return data
    case .some(401): throw SyncError.notAuthorized
    case .some(let status): throw SyncError.rejected(status: status)
    case .none: throw SyncError.invalidResponse
    }
  }
}

/// Accepts one certificate and refuses redirects, so nothing can move the conversation to another server.
private final class CertificateGate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let pin: String
  private let lock = NSLock()
  private var rejected = false

  init(pin: String) { self.pin = pin }

  var rejectedServer: Bool { lock.withLock { rejected } }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
  ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first
    else { return (.cancelAuthenticationChallenge, nil) }
    let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
    let matches = digest.map { String(format: "%02x", $0) }.joined() == pin
    lock.withLock { rejected = !matches }
    return matches ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}

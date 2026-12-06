import Foundation

/// Minimal HTTP client for the nickel-note Worker shim (plan.md §4 + §12/Phase 1).
///
/// Contract (documented, Phase 1 lane owns the server side):
/// - `POST {baseURL}/sync` with header `X-ACTUAL-SYNC-METHOD: simple`
/// - Bearer JWT from sign-in (`Authorization: Bearer <token>`)
/// - Request body: opaque E2E-encrypted payload (server stores blind blobs)
/// - Response: `{ "merkle": <server-head>, "messages": [opaque…] }`
///   plus `since` cursor semantics for incremental fetch.
public struct SyncClient {
  public var baseURL: URL
  public var tokenProvider: () -> String?

  public init(baseURL: URL, tokenProvider: @escaping () -> String? = { nil }) {
    self.baseURL = baseURL
    self.tokenProvider = tokenProvider
  }

  public struct SyncResponse: Decodable {
    public var merkle: String
    public var messages: [Data]
    public var since: Int64

    private enum CodingKeys: String, CodingKey {
      case merkle, messages, since
    }

    public init(merkle: String, messages: [Data], since: Int64) {
      self.merkle = merkle
      self.messages = messages
      self.since = since
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      merkle = try c.decode(String.self, forKey: .merkle)
      // Server sends base64-encoded opaque blobs.
      let encoded = try c.decode([String].self, forKey: .messages)
      messages = encoded.compactMap { Data(base64Encoded: $0) }
      since = try c.decode(Int64.self, forKey: .since)
    }
  }

  public enum SyncError: Error {
    case missingToken
    case http(Int)
    case clockDrift
    case decode
  }

  /// Push `payload` (already E2E-encrypted) and pull messages since `cursor`.
  public func sync(payload: Data, since cursor: Int64) async throws -> SyncResponse {
    guard let token = tokenProvider() else { throw SyncError.missingToken }
    var request = URLRequest(url: baseURL.appendingPathComponent("sync"))
    request.httpMethod = "POST"
    request.setValue(Config.syncMethodHeaderValue, forHTTPHeaderField: "X-ACTUAL-SYNC-METHOD")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    // `since` cursor travels as a query param; body stays an opaque blob.
    request.url = request.url.flatMap {
      var comps = URLComponents(url: $0, resolvingAgainstBaseURL: false)
      comps?.queryItems = [URLQueryItem(name: "since", value: String(cursor))]
      return comps?.url
    }
    request.httpBody = payload

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw SyncError.decode }
    switch http.statusCode {
    case 200..<300: break
    case 401 where (http.value(forHTTPHeaderField: "X-Actual-Reason") == "clock-drift"):
      throw SyncError.clockDrift
    default: throw SyncError.http(http.statusCode)
    }
    guard let decoded = try? JSONDecoder().decode(SyncResponse.self, from: data) else {
      throw SyncError.decode
    }
    return decoded
  }
}

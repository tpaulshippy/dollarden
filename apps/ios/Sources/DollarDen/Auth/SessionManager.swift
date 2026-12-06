import Foundation
import Security

/// Sign-in against the shim + JWT storage in the Keychain.
///
/// The shim issues a JWT at login (bcrypt happens server-side, once); every
/// `/sync` request presents it as `Authorization: Bearer <token>`.
/// The token never touches UserDefaults or disk — Keychain only. The username
/// (a stable per-account identifier, exposed as `accountID` so the app can
/// scope on-disk stores per user) lives in UserDefaults — it is not secret —
/// and is cleared on sign-out.
///
/// `@MainActor`: sign-in resolves on a background `URLSession` callback, so
/// without main-actor isolation the `@Published token` update would publish
/// from a background thread. All state mutation here is main-actor bound.
@MainActor
public final class SessionManager: ObservableObject {
  @Published public private(set) var token: String?
  @Published public private(set) var username: String?
  public var isSignedIn: Bool { token != nil }

  /// Stable per-account identifier used to scope on-disk state (budget and
  /// outbox directories, sync-cursor UserDefaults keys). Nil when signed out.
  public var accountID: String? { username }

  private let baseURL: URL
  private static let service = "den.dollar.session"
  private static let account = "jwt"
  private static let usernameKey = "den.dollar.session.username"

  /// Last signed-in username without needing an instance (used by the app
  /// entry to pick the account-scoped directory before the session exists).
  /// Nonisolated: a plain UserDefaults read, safe from any thread.
  public nonisolated static var storedAccountID: String? {
    UserDefaults.standard.string(forKey: usernameKey)
  }

  /// Keychain-stored JWT without needing an instance (same use as above).
  /// Nonisolated: `readToken` only touches the thread-safe Security API.
  public nonisolated static var storedToken: String? { readToken() }

  public init(baseURL: URL = Config.shimBaseURL) {
    self.baseURL = baseURL
    let storedName = UserDefaults.standard.string(forKey: Self.usernameKey)
    let stored = Self.readToken()
    if stored != nil, (storedName ?? "").isEmpty {
      // Orphan token with no username (e.g. post-reinstall: UserDefaults was
      // wiped but the Keychain entry survived). Drop it so `isSignedIn`
      // (`token != nil`) can never disagree with `accountID` (`username`).
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.service,
        kSecAttrAccount as String: Self.account,
      ]
      SecItemDelete(query as CFDictionary)
      self.token = nil
      self.username = nil
    } else {
      self.token = stored
      self.username = storedName
    }
  }

  public struct LoginResponse: Decodable {
    public var token: String
  }

  public enum SessionError: Error, LocalizedError {
    /// 401/403 from the shim: wrong credentials or forbidden.
    /// The raw HTTP status is kept.
    case authentication(status: Int)
    /// 5xx (or any other unexpected status). The raw HTTP status is kept.
    case server(status: Int)
    /// Transport failure before an HTTP response existed.
    /// The raw URLError is kept.
    case network(URLError)
    /// A 200 whose body did not decode as `LoginResponse` — a contract
    /// violation, not an auth failure. The underlying error is kept.
    case decode(Error)
    /// Keychain read/write/delete failed. The raw OSStatus is kept.
    case keychain(OSStatus)

    /// Human-readable text for UI surfaces (sign-in/sign-out banners). Never
    /// surfaces raw `NSError` text to the user; the underlying values above
    /// stay attached for logs/diagnostics.
    public var errorDescription: String? {
      switch self {
      case .authentication:
        return "Wrong username or password. Try again."
      case .network:
        return
          "Can't reach the server. Check your connection and the server URL, then try again."
      case .server(let status):
        return "The server returned an unexpected response (HTTP \(status)). Try again later."
      case .decode:
        return "The server returned an unexpected response. Try again later."
      case .keychain:
        return "Could not access the device keychain. Try again."
      }
    }
  }

  public func signIn(username: String, password: String) async throws {
    var request = URLRequest(url: baseURL.appendingPathComponent("account/login"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["username": username, "password": password])
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch let urlError as URLError {
      throw SessionError.network(urlError)
    }
    guard let http = response as? HTTPURLResponse else {
      throw SessionError.network(URLError(.badServerResponse))
    }
    switch http.statusCode {
    case 200: break
    case 401, 403: throw SessionError.authentication(status: http.statusCode)
    default: throw SessionError.server(status: http.statusCode)
    }
    let login: LoginResponse
    do {
      login = try JSONDecoder().decode(LoginResponse.self, from: data)
    } catch {
      throw SessionError.decode(error)
    }
    try Self.writeToken(login.token)
    UserDefaults.standard.set(username, forKey: Self.usernameKey)
    token = login.token
    self.username = username
  }

  /// Deletes the Keychain token and clears the in-memory session + stored
  /// username. Throws `SessionError.keychain` (raw OSStatus kept) when the
  /// Keychain delete fails — in that case in-memory state is left untouched
  /// so the app does not desync from the stored credential. Callers
  /// (SettingsView sign-out) must surface the failure; the app root observes
  /// `isSignedIn` and tears down account-scoped stores on success.
  public func signOut() throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: Self.account,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw SessionError.keychain(status)
    }
    UserDefaults.standard.removeObject(forKey: Self.usernameKey)
    token = nil
    username = nil
  }

  // MARK: - Keychain

  private nonisolated static func readToken() -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private static func writeToken(_ token: String) throws {
    let data = Data(token.utf8)
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: Self.account,
    ]
    let attrs: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    SecItemDelete(query as CFDictionary)
    let status = SecItemAdd((query.merging(attrs) { _, new in new }) as CFDictionary, nil)
    guard status == errSecSuccess else { throw SessionError.keychain(status) }
  }
}

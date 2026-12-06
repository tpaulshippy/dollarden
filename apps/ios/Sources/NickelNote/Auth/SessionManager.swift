import Foundation
import Security

/// Sign-in against the shim + JWT storage in the Keychain.
///
/// The shim issues a JWT at login (bcrypt happens server-side, once); every
/// `/sync` request presents it as `Authorization: Bearer <token>`.
/// The token never touches UserDefaults or disk — Keychain only.
public final class SessionManager: ObservableObject {
  @Published public private(set) var token: String?
  public var isSignedIn: Bool { token != nil }

  private let baseURL: URL
  private static let service = "note.nickel.session"
  private static let account = "jwt"

  public init(baseURL: URL = Config.shimBaseURL) {
    self.baseURL = baseURL
    self.token = Self.readToken()
  }

  public struct LoginResponse: Decodable {
    public var token: String
  }

  public func signIn(username: String, password: String) async throws {
    var request = URLRequest(url: baseURL.appendingPathComponent("account/login"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["username": username, "password": password])
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let login = try? JSONDecoder().decode(LoginResponse.self, from: data)
    else {
      throw URLError(.userAuthenticationRequired)
    }
    try Self.writeToken(login.token)
    token = login.token
  }

  public func signOut() {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: Self.account,
    ]
    SecItemDelete(query as CFDictionary)
    token = nil
  }

  // MARK: - Keychain

  private static func readToken() -> String? {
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
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    let attrs: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    SecItemDelete(query as CFDictionary)
    let status = SecItemAdd((query.merging(attrs) { _, new in new }) as CFDictionary, nil)
    guard status == errSecSuccess else { throw URLError(.cannotCreateFile) }
  }
}

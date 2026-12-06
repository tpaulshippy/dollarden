import SwiftUI

public struct SignInView: View {
  @ObservedObject var session: SessionManager
  @State private var username = ""
  @State private var password = ""
  @State private var error: String?
  @State private var busy = false

  public init(session: SessionManager) { self.session = session }

  public var body: some View {
    NavigationStack {
      Form {
        Section("nickel-note server") {
          TextField("Username", text: $username)
            .textContentType(.username)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
          SecureField("Password", text: $password)
            .textContentType(.password)
        }
        if let error {
          Section { Text(error).foregroundStyle(.red) }
        }
        Section {
          Button(busy ? "Signing in…" : "Sign in") {
            Task {
              busy = true
              error = nil
              do {
                try await session.signIn(username: username, password: password)
              } catch {
                self.error = "Sign-in failed. Check the server URL and credentials."
              }
              busy = false
            }
          }
          .disabled(username.isEmpty || password.isEmpty || busy)
        }
        Section {
          Text("Server: \(Config.shimBaseURL.absoluteString)")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Welcome to Nickel Note")
    }
  }
}

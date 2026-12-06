import SwiftUI

/// Dollar Den sign-in: wordmark, "Every dollar has a job" subtitle,
/// server context, credentials, and a clear error state.
/// All semantic colors — safe in light and dark mode.
public struct SignInView: View {
  @ObservedObject var session: SessionManager
  @State private var username = ""
  @State private var password = ""
  @State private var error: String?
  @State private var busy = false

  public init(session: SessionManager) { self.session = session }

  public var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 20) {
          VStack(spacing: 6) {
            Text("Dollar Den")
              .font(.largeTitle.bold())
            Text("Every dollar has a job.")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          .padding(.top, 32)

          VStack(alignment: .leading, spacing: 12) {
            Text("Server")
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(Config.shimBaseURL.absoluteString)
              .font(.footnote)
              .foregroundStyle(.secondary)

            TextField("Username", text: $username)
              .textContentType(.username)
              .autocorrectionDisabled()
              .neverAutocapitalize()
              .textFieldStyle(.roundedBorder)
            SecureField("Password", text: $password)
              .textContentType(.password)

            if let error {
              Label(error, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.red)
            }

            Button {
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
            } label: {
              Text(busy ? "Signing in…" : "Sign in")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(username.isEmpty || password.isEmpty || busy)
          }
          .padding()
          .background(
            RoundedRectangle(cornerRadius: 12)
              .fill(Color.secondary.opacity(0.12))
          )
        }
        .padding()
      }
      .navigationTitle("Welcome")
    }
  }
}

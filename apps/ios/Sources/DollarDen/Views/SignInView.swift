import SwiftUI

/// Dollar Den sign-in: wordmark, "Tuck every dollar into its den" subtitle,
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
    let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
    return NavigationStack {
      ScrollView {
        VStack(spacing: 20) {
          VStack(spacing: 6) {
            Text("Dollar Den")
              .font(.largeTitle.bold())
            Text("Tuck every dollar into its den.")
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
                  try await session.signIn(username: trimmedUsername, password: password)
                } catch let sessionError as SessionManager.SessionError {
                  switch sessionError {
                  case .authentication:
                    self.error = "Wrong username or password. Try again."
                  case .network:
                    self.error =
                      "Can't reach the server. Check your connection and the server URL, then try again."
                  default:
                    self.error = "Sign-in failed. Check the server URL and credentials."
                  }
                } catch let urlError as URLError {
                  switch urlError.code {
                  case .notConnectedToInternet, .timedOut, .cannotFindHost,
                    .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
                    self.error =
                      "Can't reach the server. Check your connection and the server URL, then try again."
                  case .userAuthenticationRequired:
                    self.error = "Wrong username or password. Try again."
                  default:
                    self.error = "Sign-in failed. Check the server URL and credentials."
                  }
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
            .disabled(trimmedUsername.isEmpty || password.isEmpty || busy)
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

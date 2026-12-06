import Foundation

/// Build-time configuration for the Nickel Note iOS client.
///
/// The shim base URL is resolved in order:
/// 1. `NICKEL_NOTE_SHIM_URL` environment variable (Xcode scheme / Test Plan)
/// 2. `NickelNoteShimURL` key in the app's Info.plist
/// 3. `defaultShimURL` below (local dev default)
///
/// Production builds must override this — never hard-code a production URL.
public enum Config {
  public static let defaultShimURL = URL(string: "http://localhost:5006")!

  public static var shimBaseURL: URL {
    if let env = ProcessInfo.processInfo.environment["NICKEL_NOTE_SHIM_URL"],
      let url = URL(string: env)
    {
      return url
    }
    if let plist = Bundle.main.object(forInfoDictionaryKey: "NickelNoteShimURL") as? String,
      let url = URL(string: plist)
    {
      return url
    }
    return defaultShimURL
  }

  /// Header value sent on every `/sync` request (plan.md §4 contract).
  public static let syncMethodHeaderValue = "simple"

  /// Client clock-drift tolerance the shim enforces (plan.md §4).
  public static let clockDriftTolerance: TimeInterval = 5 * 60
}

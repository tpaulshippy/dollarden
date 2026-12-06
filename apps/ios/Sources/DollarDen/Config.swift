import Foundation

/// Build-time configuration for the Dollar Den iOS client.
///
/// The shim base URL is resolved in order:
/// 1. `DOLLAR_DEN_SHIM_URL` environment variable (Xcode scheme / Test Plan)
/// 2. `DollarDenShimURL` key in the app's Info.plist
/// 3. `defaultShimURL` below (local dev default)
///
/// Production builds must override this — never hard-code a production URL.
public enum Config {
  public static let defaultShimURL = URL(string: "http://localhost:5006")!

  public static var shimBaseURL: URL {
    if let env = ProcessInfo.processInfo.environment["DOLLAR_DEN_SHIM_URL"],
      let url = URL(string: env)
    {
      return url
    }
    if let plist = Bundle.main.object(forInfoDictionaryKey: "DollarDenShimURL") as? String,
      let url = URL(string: plist)
    {
      return url
    }
#if DEBUG
    return defaultShimURL
#else
    preconditionFailure(
      "Missing shim URL: set the DOLLAR_DEN_SHIM_URL environment variable or the "
        + "DollarDenShimURL Info.plist key to your sync-server URL. "
        + "The localhost fallback is DEBUG-only and must never ship in Release."
    )
#endif
  }

  /// Header value sent on every `/sync` request (plan.md §4 contract).
  public static let syncMethodHeaderValue = "simple"

  /// Client clock-drift tolerance the shim enforces (plan.md §4).
  public static let clockDriftTolerance: TimeInterval = 5 * 60
}

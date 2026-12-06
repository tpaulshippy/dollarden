import SwiftUI

/// App entry. Works in light + dark mode via system color scheme (no custom
/// appearance code — all views use semantic colors).
@main
public struct NickelNoteApp: App {
  @StateObject private var session = SessionManager()
  @StateObject private var outbox: OutboxStore
  @StateObject private var store: BudgetStore

  public init() {
    let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let box = OutboxStore(directory: directory)
    _outbox = StateObject(wrappedValue: box)
    _store = StateObject(
      wrappedValue: BudgetStore(monthKey: MonthKey.current, directory: directory, outbox: box))
  }

  public var body: some Scene {
    WindowGroup {
      if session.isSignedIn {
        MonthlyPlanView(store: store, outbox: outbox, session: session)
      } else {
        SignInView(session: session)
      }
    }
  }
}

public enum MonthKey {
  public static var current: String {
    let parts = Calendar.current.dateComponents([.year, .month], from: Date())
    return String(format: "%04d-%02d", parts.year ?? 2000, parts.month ?? 1)
  }
}

public enum Money {
  public static func string(cents: Int) -> String {
    let f = NumberFormatter()
    f.numberStyle = .currency
    f.currencyCode = Locale.current.currency?.identifier ?? "USD"
    return f.string(from: NSNumber(value: Double(cents) / 100.0)) ?? "\(cents)"
  }
}

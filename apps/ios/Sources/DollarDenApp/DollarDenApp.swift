import DollarDen
import SwiftUI

/// App entry. Works in light + dark mode via system color scheme (no custom
/// appearance code — all views use semantic colors).
@main
public struct DollarDenApp: App {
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

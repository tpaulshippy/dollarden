import SwiftUI

/// EveryDollar-style zero-based monthly plan:
/// income → assign every dollar → track → cover overspending.
public struct MonthlyPlanView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager

  public init(store: BudgetStore, outbox: OutboxStore, session: SessionManager) {
    self.store = store
    self.outbox = outbox
    self.session = session
  }

  public var body: some View {
    TabView {
      IncomeStepView(store: store)
        .tabItem { Label("Income", systemImage: "dollarsign.circle") }
      AssignStepView(store: store)
        .tabItem { Label("Assign", systemImage: "list.bullet.rectangle") }
      TransactionsView(store: store)
        .tabItem { Label("Track", systemImage: "arrow.left.arrow.right") }
      CoverStepView(store: store)
        .tabItem { Label("Cover", systemImage: "scalemass") }
      SettingsView(store: store, outbox: outbox, session: session)
        .tabItem { Label("Settings", systemImage: "gear") }
    }
  }
}

/// Step 1 — planned income for the month.
public struct IncomeStepView: View {
  @ObservedObject var store: BudgetStore
  @State private var draft: String = ""

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    Form {
      Section("Planned income") {
        TextField("e.g. 4500.00", text: $draft)
          .keyboardType(.decimalPad)
          .onAppear { draft = String(format: "%.2f", Double(store.month.plannedIncome) / 100.0) }
        Button("Save") {
          let cents = Int((Double(draft) ?? 0) * 100)
          store.setPlannedIncome(cents)
        }
      }
      Section {
        LabeledContent("Left to assign", value: Money.string(cents: EnvelopeMath.leftToAssign(store.month)))
          .foregroundStyle(EnvelopeMath.leftToAssign(store.month) == 0 ? .green : .primary)
      }
    }
    .navigationTitle("Income")
  }
}

/// Step 2 — assign every dollar to a category.
public struct AssignStepView: View {
  @ObservedObject var store: BudgetStore

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    List {
      Section {
        HStack {
          Text("Left to assign")
          Spacer()
          Text(Money.string(cents: EnvelopeMath.leftToAssign(store.month)))
            .bold()
            .foregroundStyle(EnvelopeMath.leftToAssign(store.month) == 0 ? .green : .orange)
        }
      }
      ForEach(store.month.groups) { group in
        Section(group.name) {
          ForEach(group.categories) { category in
            HStack {
              Text(category.name)
              Spacer()
              Text(Money.string(cents: category.planned))
                .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    .navigationTitle("Assign every dollar")
  }
}

/// Step 4 — cover overspending by moving planned money between categories.
public struct CoverStepView: View {
  @ObservedObject var store: BudgetStore

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    List {
      let overspent = EnvelopeMath.overspentCategories(store.month)
      if overspent.isEmpty {
        Section {
          Label("Nothing overspent — every dollar has a job.", systemImage: "checkmark.circle")
            .foregroundStyle(.green)
        }
      } else {
        Section("Overspent") {
          ForEach(overspent) { category in
            VStack(alignment: .leading) {
              Text(category.name).bold()
              Text("Over by \(Money.string(cents: category.spent - category.planned))")
                .foregroundStyle(.red)
            }
          }
        }
        Section("How covering works") {
          Text("Move planned money from a category with room into the overspent one. Use the category editor to adjust planned amounts.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
    }
    .navigationTitle("Cover overspending")
  }
}

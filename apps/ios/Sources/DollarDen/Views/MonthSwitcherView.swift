import SwiftUI

/// Minimal month switcher (plan 10 §2; the full switcher UX is plan 11's
/// lane): previous/next chevrons across addressable months with a state
/// badge (Draft / Locked). Selection pre-opens the month (deferred replay
/// runs on first open); the coordinator owns the snapshots.
public struct MonthSwitcherView: View {
  @ObservedObject var coordinator: MonthStore
  @Binding var monthKey: String

  public init(coordinator: MonthStore, monthKey: Binding<String>) {
    self.coordinator = coordinator
    self._monthKey = monthKey
  }

  private var state: MonthState? {
    coordinator.descriptor(for: monthKey)?.state
  }

  public var body: some View {
    HStack(spacing: 12) {
      Button {
        select(MonthKeys.previous(monthKey))
      } label: {
        Image(systemName: "chevron.left")
      }
      .disabled(MonthKeys.previous(monthKey) == nil)
      .accessibilityLabel("Previous month")
      Spacer()
      VStack(spacing: 2) {
        Text(monthTitle(monthKey))
          .font(.headline)
        stateBadge
      }
      Spacer()
      Button {
        select(MonthKeys.next(monthKey))
      } label: {
        Image(systemName: "chevron.right")
      }
      .disabled(MonthKeys.next(monthKey) == nil)
      .accessibilityLabel("Next month")
    }
    .padding(.horizontal)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(monthTitle(monthKey)), \(stateText)")
  }

  private func select(_ key: String?) {
    guard let key else { return }
    monthKey = key
    // Future unknowns route through rollover (P1-4): the preview card is
    // reachable from this real path (draft state), not just tests.
    Task { _ = try? await coordinator.openForNavigation(key) }
  }

  @ViewBuilder
  private var stateBadge: some View {
    switch state {
    case .draft:
      Text("Draft")
        .font(.caption.bold())
        .foregroundStyle(.orange)
        .accessibilityLabel("Draft month")
    case .closed:
      Label("Locked", systemImage: "lock.fill")
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Closed month, locked")
    default:
      Text("Open")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private var stateText: String {
    switch state {
    case .draft: return "draft"
    case .closed: return "closed, locked"
    default: return "open"
    }
  }
}

/// Rollover preview card (plan 10 §2): carried leftovers by category, held
/// income moving in, and the new month's planned income — the reviewable
/// step before the month goes live. Confirm wires to
/// `MonthStore.confirmDraft` (the harness passes a closure).
public struct RolloverPreviewCard: View {
  public var preview: RolloverPreview
  public var onConfirm: () -> Void

  public init(preview: RolloverPreview, onConfirm: @escaping () -> Void = {}) {
    self.preview = preview
    self.onConfirm = onConfirm
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Rollover preview")
        .font(.headline)
      if preview.carried.isEmpty {
        Text("No carryover — every category starts fresh.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      } else {
        ForEach(preview.carried, id: \.categoryID) { row in
          HStack {
            Text(row.name)
            Spacer()
            Text(Money.string(cents: row.amount))
              .monospacedDigit()
          }
          .font(.subheadline)
        }
      }
      Divider()
      HStack {
        Text("Held income moving in")
        Spacer()
        Text(Money.string(cents: preview.heldIncomeTotal))
          .monospacedDigit()
      }
      .font(.subheadline)
      HStack {
        Text("New planned income")
        Spacer()
        Text(Money.string(cents: preview.newPlannedIncome))
          .monospacedDigit()
      }
      .font(.subheadline.bold())
      Button {
        onConfirm()
      } label: {
        Text("Start \(monthTitle(preview.newMonthKey))")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
    }
    .padding()
    .background(.quaternary.opacity(0.4))
    .clipShape(RoundedRectangle(cornerRadius: 12))
    .padding(.horizontal)
  }
}

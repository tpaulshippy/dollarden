import SwiftUI

/// Month switcher (plan 11 §4.1): dropdown jump across created months +
/// create-next-month draft entry, wired to `MonthStore`. Previous/next
/// chevrons stay for one-thumb stepping; the title menu lists every
/// addressable month with its state badge. Without a coordinator (previews,
/// single-month contexts) it degrades to the title + optional state badge.
///
/// Selection pre-opens the month (deferred replay runs on first open); the
/// coordinator owns the snapshots, so this view never touches files.
public struct MonthSwitcherView: View {
  @ObservedObject var coordinator: MonthStore
  @Binding var monthKey: String
  public var onSelect: ((String) -> Void)?

  public init(
    coordinator: MonthStore, monthKey: Binding<String>,
    onSelect: ((String) -> Void)? = nil
  ) {
    self.coordinator = coordinator
    self._monthKey = monthKey
    self.onSelect = onSelect
  }

  private var state: MonthState? {
    coordinator.descriptor(for: monthKey)?.state
  }

  private var sortedKeys: [String] {
    coordinator.sortedMonthKeys
  }

  private var nextKey: String? {
    MonthKeys.next(monthKey)
  }

  private var canCreateNext: Bool {
    guard let next = nextKey else { return false }
    return coordinator.descriptor(for: next) == nil
  }

  private var canGoPrevious: Bool {
    // Bounds are the CREATED months (sortedKeys), not MonthKeys arithmetic:
    // `MonthKeys.previous` is never nil for a valid key, so gating on it
    // would leave the chevron live at the oldest month and fabricate
    // history stepping into months that were never created.
    guard let first = sortedKeys.min() else { return false }
    return monthKey > first
  }

  private var canGoNext: Bool {
    // Same bound rule forward: the newest created month has nowhere to go
    // (the next month is born explicitly via "Start <month>" below, never
    // by chevron-stepping into the void).
    guard let last = sortedKeys.max() else { return false }
    return monthKey < last
  }

  public var body: some View {
    HStack(spacing: 12) {
      Button {
        select(MonthKeys.previous(monthKey))
      } label: {
        Image(systemName: "chevron.left")
      }
      .disabled(!canGoPrevious)
      .accessibilityLabel("Previous month")
      Spacer()
      Menu {
        ForEach(sortedKeys, id: \.self) { key in
          Button {
            select(key)
          } label: {
            Label {
              Text(monthTitle(key))
            } icon: {
              if key == monthKey {
                Image(systemName: "checkmark")
              } else if let state = coordinator.descriptor(for: key)?.state {
                Image(systemName: stateIcon(state))
              }
            }
          }
        }
        if canCreateNext, let next = nextKey {
          Divider()
          Button {
            createNext()
          } label: {
            Label(
              "Start \(monthTitle(next))",
              systemImage: "plus.circle")
          }
        }
      } label: {
        VStack(spacing: 2) {
          HStack(spacing: 4) {
            Text(monthTitle(monthKey))
              .font(.headline)
            Image(systemName: "chevron.up.chevron.down")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          stateBadge
        }
      }
      .accessibilityLabel("Month, \(monthTitle(monthKey)), \(stateText)")
      .accessibilityHint("Change month or start the next one")
      Spacer()
      Button {
        select(MonthKeys.next(monthKey))
      } label: {
        Image(systemName: "chevron.right")
      }
      .disabled(!canGoNext)
      .accessibilityLabel("Next month")
    }
    .padding(.horizontal)
  }

  private func select(_ key: String?) {
    guard let key else { return }
    // The binding (and the parent's visible month) updates only after the
    // coordinator actually lands there: a failed open (malformed key,
    // failed draft creation) must not leave the title pointing at a month
    // the store never switched to.
    Task {
      guard (try? await coordinator.openForNavigation(key)) != nil else { return }
      monthKey = key
      onSelect?(key)
    }
  }

  private func createNext() {
    Task { @MainActor in
      guard let created = try? await coordinator.createNextMonth(from: monthKey) else {
        return
      }
      monthKey = created.month.monthKey
      onSelect?(created.month.monthKey)
    }
  }

  private func stateIcon(_ state: MonthState) -> String {
    switch state {
    case .draft: return "pencil.circle"
    case .closed: return "lock.fill"
    case .open: return "circle"
    }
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

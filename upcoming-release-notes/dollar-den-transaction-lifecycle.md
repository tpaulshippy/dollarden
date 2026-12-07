---
category: Enhancements
authors: [tpaulshippy]
---

DollarDen iOS completes the transaction lifecycle: split a transaction across up to 20 budget items (children sum to the parent, enforced at the store boundary; spent fans out per child), transfer pairs with atomic linked edits, bulk trash/restore (one batch + one snapshot), and empty-trash batch tombstones. All mutations ride the existing transaction envelopes whole-row LWW — races converge to one winner, never a half-split or orphan leg; concurrent edit/split and transfer/transfer races are covered by tests, as are fuzz invariants (category spent + unassigned == transaction amounts, pairs sum to zero). No new sync cases, no UI changes. Follow-ups: cross-month date moves (rows stay in their month file; the entry UI clamps dates), reconciled-amount edit warnings with the reconcile lane.

---
category: Enhancements
authors: [tpaulshippy]
---

DollarDen iOS gains the local query engine: instant full-text search (payee, imported name, notes, check number — exact match, so `000123` and `123` are distinct — and locale-aware amount strings) over a tokenized in-memory index, composable account/category/payee/cleared/date/amount/flag filters, stable sorts, and day/payee/category/account sections with per-day totals — all offline, no server index. Bulk selection survives filter changes and sync pages, with chunked bulk delete/restore/clear/recategorize/reassign (200-row batches, one outbox batch per chunk, one snapshot write) plus matching chunked undo, all routed through the existing transaction store methods. Recent searches persist per device (cap 10, never synced) and are recorded on search commit. Equivalence with a naive linear scan is fuzz-tested, with a CI-stable perf harness (10k rows) and selection-stability coverage. No new sync envelopes. Follow-ups: saved views sync as household entities, full filter UI (search field is wired with debounced queries; the filter/sort/switcher UX is later lanes).

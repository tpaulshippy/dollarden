---
category: Enhancements
authors: [tpaulshippy]
---

DollarDen iOS grows multi-month history: every month is addressable through a coordinator with an LRU snapshot cache, deferred-queue replay on first open, and an explicit rollover flow — the new month starts as a reviewable draft (structure, planned amounts, fund flags, and expectations cloned; actuals zeroed; carryover and held income applied per the envelope rules) that the user confirms before it goes live. Closed months are immutable (edits rejected with a typed error; reopen is audited), and month descriptors sync as a blind envelope with last-writer-wins plus closed-wins-on-tie, so two devices creating the same month offline converge. Validation covers create→roll→close→reopen round-trips, the Σ-spent invariant with carryover no-double-count fuzz, deferred-replay idempotence, close-vs-edit races, and multi-store page application. A minimal month switcher (prev/next + Draft/Locked badges, rollover preview card) ships as the seed for the full Budget-tab switcher UX. Follow-ups: full switcher UX in the Budget tab lane; the web-client three-month parity check at release time.

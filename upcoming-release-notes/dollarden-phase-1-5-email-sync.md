---
category: Maintenance
authors: [tpaulshippy]
---

Add opt-in email-alert bank sync to the Worker shim (`api/`): hourly cron, Fidelity parser library, staged D1 transactions with dedup, delivered through a separate per-file sync group for the envelope-aware client. Backend only, no user-visible change yet.

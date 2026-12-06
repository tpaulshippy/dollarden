---
category: Features
authors: [nickel-note]
---

Add opt-in email-alert bank sync to the Worker shim (`api/`): an hourly cron fetches transaction-alert emails (Gmail REST, Worker env secrets), parses them with the ported Fidelity regex-parser library, stages results in new D1 tables with idempotency-key + ±2d dedup, and inserts confirmed transactions through the shim's own sync changelog path. Backend/cron only — no user-visible change yet; LLM parser wizard and aggregators remain follow-ups.

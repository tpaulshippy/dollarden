---
category: Enhancements
authors: [tpaulshippy]
---

Dollar Den iOS adds planned income: per-paycheck line items with expected vs received tracking, an Add Income sheet (name + amount + income category + optional in-month date), a hold-for-next-month toggle per item, and a paycheck detail with activity and a remaining footer. Legacy months with a scalar income migrate to one synthesized paycheck when an income category exists (category-free months stay on the scalar path until one is added). Planned income is now derived (sum of non-held expectations) once line items exist. Each expectation links its own income category (one category backs one live row). Syncs via month-scoped income-expectation envelopes (LWW, in-row tombstones, off-month deferral). Follow-ups: schedule linkage (no schedule machinery exists yet — scheduleID is stored forward-compatible), cross-month hold pickup, and income group/category sync (web owns groups).

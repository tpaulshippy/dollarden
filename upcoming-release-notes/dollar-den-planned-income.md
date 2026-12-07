---
category: Enhancements
authors: [tpaulshippy]
---

Dollar Den iOS adds planned income: per-paycheck line items with expected vs received tracking, an Add Income sheet (name + amount + optional date), a hold-for-next-month toggle per item, and a paycheck detail with activity and a remaining footer. Legacy months with only a scalar income migrate to one synthesized paycheck so math is unchanged. Planned income is now derived (sum of non-held expectations) once line items exist. Syncs via month-scoped income-expectation envelopes (LWW, soft-delete). Follow-ups: schedule linkage (no schedule machinery exists yet), cross-month hold pickup, and income-vs-spent summary separation.

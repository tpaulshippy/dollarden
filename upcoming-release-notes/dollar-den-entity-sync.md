---
category: Enhancements
authors: [tpaulshippy]
---

Dollar Den iOS sync internals were generalized (one blind envelope path for every data type, with tombstone handling). Transactions, pending state, and trash sync continue as before, with stale deletes no longer overwriting newer edits; older app versions keep working.

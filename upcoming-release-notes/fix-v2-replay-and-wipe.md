---
category: Bugfix
authors: [tpaulshippy]
---

Fix two blind-sync security issues: close a device-timestamp replay window (the server no longer caps the stored timestamp, so a consumed timestamp can't be reused) and remove the one-call household wipe (deleting now requires per-item tombstones instead of letting any enrolled device clear any household it knows). The iOS client retries a rejected sync write once with a fresh timestamp and replaces the removed wipe with per-item deletes. Sync cursors now also see edited envelopes, deferred offline changes are never dropped, and skipped-change warnings survive multi-page syncs.

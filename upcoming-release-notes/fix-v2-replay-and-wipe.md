---
category: Bugfix
authors: [tpaulshippy]
---

Fix blind-sync security and reliability issues: close a device-timestamp replay window (the server no longer caps the stored timestamp, so a consumed timestamp can't be reused) and remove the one-call household wipe (deleting now takes one tombstone per item instead of a single request). The iOS client retries rejected sync writes with a fresh timestamp and replaces the removed wipe with per-item deletes. Sync cursors now also see edited envelopes, deferred offline changes are never dropped, and skipped-change warnings survive multi-page syncs.

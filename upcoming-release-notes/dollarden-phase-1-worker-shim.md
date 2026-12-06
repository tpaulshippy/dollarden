---
category: Maintenance
authors: [tpaulshippy]
---

Add a Cloudflare Worker shim (`api/`) that replaces `actual-server` on the free tier: D1-backed sync changelog + JWT sessions, R2 file blobs, and protobuf-compatible `POST /sync` so the unmodified web client keeps syncing. Backend only, no user-visible change yet.

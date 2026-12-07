---
category: Maintenance
authors: [tpaulshippy]
---

Bind blind-sync (`api/` v2) devices to households with invite-code enrollment: the first device claims a household openly, later joins and household switches consume a single-use server invite, and writes from any other household are rejected. Hash disclosure is now read access only. Backend only, no user-visible change yet.

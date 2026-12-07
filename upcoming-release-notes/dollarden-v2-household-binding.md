---
category: Maintenance
authors: [tpaulshippy]
---

Bind blind-sync (`api/` v2) devices to households with invite-code enrollment: the first device claims a household openly, later joins and household switches consume a single-use server invite minted on an already-bound device (Devices → Show server code), and writes from any other household are rejected — hash disclosure is now read access only. Breaking change: older app versions enroll without a household binding and are rejected (400 on enroll, 403 on writes), so update the app alongside the server deploy.

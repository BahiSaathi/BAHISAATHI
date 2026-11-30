# BahiSaathi — Permissions, Intents and Policy

Status: **proposed, awaiting approval**. The matrix below is the spec's table plus three additions
I believe it needs. Those are marked **NEW** and need your decision.

---

## 1. How enforcement works

One declarative source of truth, `policy/permissions.yaml`, generates two implementations:

- `backend/policy/_generated.py` — enforced server-side on every request.
- `app/lib/policy/_generated.dart` — enforced on the device, which is what makes offline
  enforcement possible.

Hand-writing the same rules twice guarantees they drift, and a drift between the device and the
server in a permissions system is a security bug that only shows up offline. So: generate both,
and prove they agree.

Three tests hold the line:

| Test | Asserts |
|---|---|
| Parity | the same fixture table through both generated implementations yields identical decisions, row for row |
| Completeness | every member of the `Action` enum has a policy rule; a missing rule fails the build rather than defaulting to allow |
| Denial | every forbidden role-action pair and every blocked voice intent is actually refused, through the real API and the real app |

**Default deny.** An action absent from the policy is refused.

**The client's claim of its own role is never trusted.** Role comes from the server-verified
token; the device's copy exists only so that offline decisions match what the server will later
conclude.

### Rule shape

```yaml
- action: SALE_CREDIT_WITHIN_LIMIT
  roles: [OWNER, HELPER]
  channels: [VOICE, APP]
  confirmation: T1          # T0 none | T1 read-back+tap | T2 +PIN | T3 owner approval
  reauth: false
  conditions: [within_credit_limit]
  offline: allowed          # allowed | allowed_advisory | server_only
```

`offline: allowed_advisory` is the honest label for a rule the device checks against possibly
stale data — credit limits above all. See §4.

---

## 2. Permission matrix

### Shop operations

| Action | Helper | Owner | Channels | Confirmation | Offline |
|---|---|---|---|---|---|
| Check stock | Yes | Yes | voice, app | T0 | allowed |
| Check one customer's balance | Yes | Yes | voice, app | T0 | allowed |
| Create bill / record cash sale | Yes | Yes | voice, app | T1 | allowed |
| Record payment received | Yes | Yes | voice, app | T1 | allowed |
| Credit sale within customer's limit | Yes | Yes | voice, app | T1 | allowed_advisory |
| Credit sale above limit | No | Yes | app only | T3 → T2 | server_only |
| Record purchase / stock received | Yes | Yes | voice, app | T1 | allowed |
| **NEW (F3)** Add an item to Items | Yes | Yes | app | T0; T1 with opening stock | allowed |
| **NEW (F3)** Change an item's details or price, or archive it | No | Yes | app only | T0 | server_only |
| **NEW (F3)** Correct stock (damage / physical count) | No | Yes | app only | T1 | server_only |
| **NEW (F4)** Add a supplier | Yes | Yes | app | T0; T1 with opening dues | allowed |
| **NEW (F4)** Pay a supplier's dues (Payment Out) | No | Yes | app only | T1 | server_only |
| Record expense (**F5, built**) | No | Yes | voice, app | T1 | allowed |
| **NEW (F5)** View expenses / expense totals | No | Yes | app | T0 | server_only |
| **NEW (F5)** Add an expense category | No | Yes | app | T0 | server_only |
| **NEW (F6)** View business details (printed on invoices) | Yes | Yes | app | T0 | allowed |
| **NEW (F6)** Change business details | No | Yes | app only | T0 | server_only |
| Draft customer reminder / dealer order | Draft only | Yes | voice, app | T1 draft | allowed |
| Send customer reminder / dealer order | No | Yes | app only | T3 | server_only |
| **NEW** Request correction of an entry | Yes | Yes | app only | T1 | allowed |
| **NEW** Approve a pending action | No | Yes | app only | T2 | server_only |
| **NEW** View own-shift entries (**F7.4, built:** a helper's own entries of today) | Yes | Yes | app only | T0 | allowed |
| **NEW (F7.4)** Customer list without balances; one customer's balance | Yes | Yes | app | T0 | allowed |
| **NEW (F7.4)** A customer's history, all-customer dues, shop totals, supplier dues | No | Yes | app | T0 | server_only |
| **NEW (F7.4)** See the shop's phones | No | Yes | app only | T0 | server_only |
| **NEW (Voice V1)** Get a voice ticket (`POST /v1/voice/ticket`, device-signed; 60 s, single use) | Yes | Yes | app | T0 | server_only |
| **NEW (Voice V1)** Stream speech for a transcript (`WS /v1/voice/stream`; transcript only, nothing parsed or saved) | Yes | Yes | app | T0 | server_only |
| **NEW (Voice V1)** Biasing vocabulary (`GET /v1/voice/vocabulary`; customer and product names only, never balances) | Yes | Yes | app | T0 | server_only |

### Owner's authenticated app only — never by voice

| Action | Helper | Owner | Confirmation |
|---|---|---|---|
| View revenue / profit reports | No | Yes | T2 + reauth |
| Void or reverse a saved transaction | No | Yes | T2 + reauth |
| Change a customer credit limit | No | Yes | T2 + reauth |
| Add or remove an authorised user | No | Yes | T2 + reauth |
| Change security settings | No | Yes | T2 + reauth |
| Enrol or delete a voice profile | No | Yes | T2 + reauth + consent |
| Export or delete shop data (DPDP) | No | Yes | T2 + reauth |

**F7.4 (D-058), built:** adding a helper and removing a phone need the owner role and a
PIN check within the window; the database itself refuses a helper's owner-only writes
(migration `0012`), behind the API check.

Re-authentication uses a 5-minute window, so an owner reviewing reports is not re-entering a PIN
for every tap, but a phone left on the counter does not stay unlocked into the reports.

---

## 3. The three additions, and why

**1. Correction requests for helpers.** The spec gives helpers no way to fix anything, and voids
are owner-only. Helpers will mis-enter — a wrong customer, a wrong amount — and with no path the
two realistic outcomes are both bad: the error stays in the khata, or the helper starts using the
owner's phone. A `CORRECTION_REQUEST` pending action lets the helper flag the entry with a reason;
the owner approves, and the approval posts the reversing transaction. The ledger stays append-only
and owner-controlled, and the error gets fixed the same day.

**2. Over-limit credit sale needs a path when the owner is absent.** The spec requires owner
approval in the app, which is correct, but a helper is standing at the counter with a customer
waiting and the owner at the wholesaler. So: a `pending_action` holds the request, nothing posts
to the ledger, the owner gets a notification and approves or rejects from anywhere, and it expires
after 24 hours. Meanwhile the screen offers the two things that actually work in a shop — take
cash instead, or sell the amount that fits inside the limit. Offline, the helper cannot create the
pending request at all, and the screen says so and offers the same two alternatives.

**3. Helper dashboard scope.** The Dashboard module shows sales, expenses, outstanding and stock,
while revenue and profit are owner-only. Those overlap, and an unresolved overlap becomes whatever
the first developer assumes. Proposal: helpers see **stock and their own shift's entries, nothing
else**. No totals, no outstanding across customers, no expenses. A single customer's balance is
already allowed because they need it to sell — but a list of everyone who owes money is a different
thing, and it is the sort of list that walks out of a shop.

---

## 4. Credit limits offline — a limitation, stated plainly

Two devices, both offline, each sell ₹400 of credit to a customer with ₹500 of headroom. Neither
can see the other. The limit ends up breached by ₹300. No design avoids this without refusing
offline credit sales entirely, which would break the core use case.

What we do instead:

1. The device checks against the last synced balance and limit, and shows how stale that figure is
   when it matters.
2. The server re-checks on arrival. If the limit was breached it **accepts the entry** — the sale
   happened, the goods are gone — and raises `CREDIT_LIMIT_BREACHED` on the transaction.
3. The owner sees breaches in a review list with the customer, amount and which device.
4. A shop-level setting can tighten the device-side check to a fraction of the remaining headroom
   (default 100%) for owners who want a safety margin.

Rejecting a sale the shopkeeper already made would put the app's record and the shop's reality out
of step, which is worse than an exceeded limit the owner can see and act on.

---

## 5. Voice intents

### Allowed — the proposal allow-list

The LLM or classifier may propose **only** these, and only as a typed command with string slots
that code re-parses:

| Intent | Slots |
|---|---|
| `SALE_CASH` | items[] or amount, customer? |
| `SALE_CREDIT` | customer, items[] or amount |
| `PAYMENT_RECEIVED` | customer, amount, method |
| `BALANCE_QUERY` | customer |
| `STOCK_QUERY` | product |
| `PURCHASE_RECORD` | supplier?, items[] or amount, settlement |
| `EXPENSE_RECORD` (owner) | category, amount |
| `REMINDER_DRAFT` | customer |
| `DEALER_ORDER_DRAFT` | supplier, items[] |
| `OUT_OF_SCOPE` | — |

### Recognised, then refused — deliberately

These are real intents in the classifier **so that they can be refused with an explanation**. If
they were simply absent, they would fall through to "samajh nahin aaya", which teaches the
shopkeeper the product is broken rather than that the action is protected.

| Intent | Spoken reply (Hindi) |
|---|---|
| `REVENUE_QUERY` — "aaj kitna becha?" | "Ye jaankari sirf app mein, aapke PIN ke baad." |
| `PROFIT_QUERY` | same |
| `VOID_TXN` — "woh entry hata do" | "Entry hataane ke liye app mein jaayein — hisaab surakshit rehta hai." |
| `CREDIT_LIMIT_CHANGE` | "Udhaar ki limit app mein badlein." |
| `USER_MANAGEMENT` | "Naya user app mein jodein." |
| `SECURITY_SETTINGS` | "Security settings app mein." |

Each refusal is spoken *and* shown, is logged to the audit trail with `decision = DENY`, and has
a test asserting nothing was written.

### Out of scope

Music, jokes, weather, general chat: one short line, spoken and on screen —
"Main sirf dukaan ka hisaab dekhti hoon." No LLM free-text reply; a fixed string, because a
general-purpose answer here is both a cost and an invitation to keep trying.

---

## 6. Speaker identification

| Situation | Result |
|---|---|
| Disabled (the default) | Identity is the session plus PIN. No hint recorded. |
| Hint matches the session user | Proceed under the session's permissions. |
| Hint names a *lower*-privileged enrolled user | Anything above T0 requires re-authentication. |
| Hint names a *higher*-privileged user | **Ignored.** Permissions never widen. |
| Unknown speaker, or low confidence | T0 proceeds; anything above T0 requires app unlock. |

The hint and its score are written to `txn` and `audit_log` on every voice command, so "who
probably spoke" is answerable after the fact without ever having been trusted at the time.

Primary plan for Milestone 5 is **tap a profile plus PIN**. Speaker ID ships off by default as an
opt-in experiment behind `SpeakerIdPort`, because Azure's retirement on 30 September 2025 removed
the obvious managed option and an on-device engine's real-world reliability with three speakers in
a noisy shop is unknown until we measure it.

## 7. Authentication and shop membership

Google verifies a person's identity; it does not grant membership in a shop. The backend
verifies the ID token signature, issuer, expiry, verified email and configured audience. A
known Google subject signs into its linked user. A verified invited email may bind to the
owner-created helper account. An unlinked account may create its own shop, or a legacy owner
may claim a shop using its recovery code. Phone OTP and phone-based shop provisioning are
test-only.

| Endpoint | Access rule |
|---|---|
| `POST /v1/auth/google` | Verified Google account; session only for linked user or invitation |
| `POST /v1/shops/google` | Verified Google account; creates a new shop and owner session |
| `POST /v1/auth/google/claim` | Verified Google account plus legacy owner phone and recovery code |
| `POST /v1/auth/google/link` | Existing device session, device signature and fresh PIN re-check |
| `POST /v1/users/google-invite` | Owner session, device signature and fresh PIN re-check |

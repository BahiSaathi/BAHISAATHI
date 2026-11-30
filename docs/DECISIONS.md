# BahiSaathi — Decision Log

Newest first. One entry per decision that would otherwise be re-litigated or silently reversed.

Status values: **Proposed** (needs the project owner's approval), **Accepted**, **Superseded**.

### D-061 Google-only app sign-in — **Accepted** (owner, 30 Nov 2026)
- Remove phone OTP from the app's sign-in and signup. Users authenticate through Google;
  the backend verifies Google's signed ID token and audience before granting the usual
  device-bound, role-scoped session.
- A Google account never grants access to an existing shop by itself. An existing owner
  claims a legacy shop with its recovery code; an existing device can link an account
  after a fresh PIN check; helpers are invited by their verified Google email by the owner.
- New users may create their own shop after Google sign-in. Phone numbers are not required
  for new accounts. Legacy OTP routes and phone-based provisioning remain test-only.
- The owner will configure the Google OAuth client IDs for backend verification and the
  Android app (including its signing fingerprints) before live sign-in can be tested.

*Why:* SMS codes were not delivered to users and were tied to a small seeded set of
numbers. Google OAuth gives users a self-service identity while preserving shop-level
authorization and the existing device/PIN protections.

---

## App UI refresh — 30 November 2026

### D-060 Warm green visual system and supplied brand artwork — **Accepted** (owner, 30 Nov 2026)
- The owner approved a visual refresh based on the supplied mobile references: warm cream
  canvas, confident green actions, rounded white cards and fields, restrained elevation,
  and clearer spacing.
- Use the supplied BahiSaathi logo asset on the welcome screen. Keep business flows,
  labels, permission checks, and read-back behavior unchanged during visual work.
- No additional UI or font package is needed for this pass.

---

## Voice V1 — 30 November 2026

### D-059 Voice V1 limits and dependency pin — **Accepted** (owner, 30 Nov 2026)
- Hard cap each recording at **60 seconds**; audio beyond the cap is not forwarded.
- Approve a **30-minute daily per-shop voice limit** (1,800 seconds), measured in
  Asia/Kolkata shop time and enforced by the backend.
- Pin `anyio` in the backend dependencies because the voice relay uses its cancellation
  shielding directly.
- Keep the empty `BAHI_SARVAM_API_KEY=` setting in `.env.example`; the real secret is
  supplied only in the backend environment and is never committed.
- Voice V1 is a transcript-only feature. It does not parse speech into a command or save
  a financial record.

The shop-level audio ceiling is approved; the broader paid-service budget (D2) remains
open.

## F7 Security hardening — 30 November 2026

### D-058 F7.4 Owner and helper access: counter view, database rules, PIN — **Accepted** (owner, 30 Nov 2026), reviewed, awaiting commit approval
- **Owner's decisions (30 Nov 2026):** a helper opening a customer sees the **balance
  only**, not the history; the PIN re-check guards **adding a helper and removing a
  phone** (reversals, F7.6, will also need it, as D-053 says); the owner gets a
  **"Helpers aur phones" screen** in More now.
- **Counter view (D-053), enforced by the API.** A helper reads items and stock, finds
  customers by name (the list carries no balances), sees one customer's balance
  (`GET /customers/{id}`), sees suppliers without dues, and sees only **their own entries
  of today** in sales, purchases and the Daybook. "Today" is the shop's calendar day
  (Asia/Kolkata) on the **server's** clock; a helper's requested dates are ignored. A
  helper reprints their own bills only (any day); another person's bill reads as not
  found. Owner only: dashboard totals, a customer's history, the device list (and the
  devices in `/bootstrap`).
- **Database rules (migration `0012`).** The server sets the verified role per
  transaction (`app.role`, like `app.tenant_id`; read from `app_user`, never from the
  request). Unset means refused. RESTRICTIVE insert policies: expense, expense_category,
  supplier_payment, shop_profile, app_user; txn kinds EXPENSE and PAYMENT_OUT;
  stock_movement reasons DAMAGE and CORRECTION. Updates are refused by triggers rather
  than policies, because Postgres applies UPDATE policies to `SELECT ... FOR UPDATE` row
  locks too: any product change, a change to a device's revocation, a change to a
  user's role or status. A refusal is SQLSTATE 42501, reported as 403 `owner_only`.
  Reads stay API-enforced (D-053: a helper's own sales read the same rows).
- **PIN.** `POST /v1/users` and device revoke need the owner role and a PIN check
  within 5 minutes (`require_owner_reauth`); a helper is refused by role, never asked for
  a PIN. The app asks for the PIN only when the server says so, verifies it (or
  creates one first if none is set), and retries the action exactly once; a cancelled or
  locked PIN never retries. An owner with no PIN is offered one right after sign-in
  (skippable).
- **Independent review — fixed:** (HIGH) `/v1/bootstrap` gave a helper every customer's
  dues, now hidden as on `/v1/customers` (and sent as integer paise, not a string);
  (MEDIUM) an item's stock history showed a helper everyone's movements of every day, now
  their own of today; (MEDIUM) every SQLSTATE 42501 became `403 owner_only`, hiding real
  tenant-isolation or grant failures — now only migration 0012's own refusals are 403,
  anything else is a logged 500; schema version reports `0012`; test "today" per call.
- **Owner's decisions on the review (30 Nov 2026):**
  - **Strict PIN.** A sign-in credential (now Google under D-061) is never a PIN check.
    Replacing a PIN needs the current one, counted towards the same lockout as any wrong
    PIN.
  - **Forgotten PIN: the recovery code.** The code shown at shop creation was never
    stored (the docstring said its hash was kept; nothing kept it). Migration `0012` adds
    `shop.recovery_salt` / `recovery_hash` (PBKDF2); new shops store theirs; existing
    owners make a new one in "Helpers aur phones" (owner + fresh PIN; the old one stops
    working; shown once). `POST /v1/auth/pin/reset` (owner, device-signed) sets a new PIN
    with the code; wrong codes share the PIN attempt counter and lockout. Changing the
    code is owner-only in the database too (trigger). A shop with no stored code is told
    so and cannot reset until the owner makes one.
  - **Item cost hidden from helpers:** `purchase_price_paise` and movement
    `unit_cost_paise` are null for a helper.
- **Second review — owner's decisions (30 Nov 2026), built:**
  - **Counter-phone lockout:** wrong PINs typed into "switch profile" lock that phone's
    switching (`device.switch_fail_count` / `switch_locked_until`), never the owner's
    account; the owner sees the attempts per phone in "Helpers aur phones".
  - **Recovery code has its own counter** (`app_user.recovery_fail_count` /
    `recovery_locked_until`): no one's wrong PINs can block recovery.
  - **No code: OTP + 24-hour wait.** `POST /v1/auth/pin/reset-request` (owner,
    device-signed) starts it; asking again never restarts the clock; every phone of the
    shop sees it on Home (`/bootstrap` `pin_reset`); the owner cancels from any phone
    (`/pin/reset-cancel`); after 24 h a new PIN is set without the old one. Starting it is
    owner-only in the database too (trigger). No SMS notice yet — the in-app banner only.
  - **Signed owner actions:** adding a helper, removing a phone and making a recovery code
    need the phone's signature as well as a fresh PIN (`require_owner_reauth_signed`).
  - The PIN dialog no longer says "PIN galat hai" when a PIN already exists.
  - Accepted: a PIN reset does not end other sessions (the owner can remove phones).
- **Known and accepted:** the database rule is defence in depth behind the API check, not
  a replacement — the transaction-local `app.role` is set by the server, so SQL injection
  could set it (as it could `app.tenant_id`). Customer and supplier balances in write
  responses (a sale's new customer balance, a helper's own purchase) are the one customer
  being served or hidden respectively. Review LOWs accepted: a helper can still read any
  one customer's balance by id (the decision allows one customer's balance); "today" is
  the server's date while entries carry the device's `business_date`, so an entry made
  on a phone with a wrong date is missing from that helper's list (never widened);
  a renewal in flight can replace the PIN-checked token, so the PIN is asked again; the
  update triggers apply to admin scripts too, which must `SET LOCAL app.role = 'OWNER'`.

### D-057 Voice engine architecture (Phase 0) — **Accepted** (owner, 30 Nov 2026)
- **Design approved** as written in the Phase 0 audit: push-to-talk through the existing
  FastAPI backend (a signed short-lived voice ticket, then a WebSocket that streams audio to
  the STT vendor and never stores it) for voice phases V1–V5; LiveKit Agents only from V6
  (full-duplex). STT Sarvam `saaras:v4`; TTS Android system voice (D-002); the LLM is a
  fallback behind the grammar and only proposes typed commands — it never holds write tools.
- **Packages approved:** app `record`, `web_socket_channel`; backend a pinned `websockets`.
- **Key:** `BAHI_SARVAM_API_KEY`, placed by the owner in the backend's environment file;
  it is never read back, logged or shipped in the app.
- **Order (owner):** finish F7.4 (owner/helper access) and F7.5 (lost responses on money
  screens) first, then voice V1. **Changed by the owner the same day:** V1 is built now, in
  parallel, by a separate agent in its own worktree (`C:/Users/KIIT0001/bahisaathi-voice`,
  branch `voice-v1`, from `8c098eb`) with its own test database; it is merged after review. The C1–C16 conflicts listed in the Phase 0 design remain
  open and will be put to the owner before the phase that needs each one.

### D-056 F7.3 `max_offline_days` cannot be bypassed by renewal — **Accepted** (owner's decision), reviewed, committed `8c098eb`
- **Decision (owner):** a device that has gone longer than the shop's `max_offline_days`
  without contact must complete a fresh OTP sign-in before it can renew its session.
- **Root cause:** the limit was checked only on access tokens (`deps.py`), and
  `/v1/auth/refresh` never checked it while resetting `last_sync_at` on every success. A
  device returning after weeks offline must renew first (access tokens live 15 minutes),
  so the renewal both skipped the check and reset the clock. Sign-in never set
  `last_sync_at`, and a NULL value was skipped entirely.
- **Semantics:** offline time = database `now()` − the device's last contact
  (`last_sync_at`, or `created_at` if it has never had one). Contact = a successful OTP
  sign-in or token renewal, recorded with the database clock only after every check has
  passed. Exceeded iff offline time > `max_offline_days` × 24 h (exactly at the limit is
  allowed). Neither the phone's clock nor the app server's clock takes part. The same
  rule applies to renewal (normal and lost-response-grace paths) and to access tokens.
- **On refusal:** `AUTH_INVALID` with reason `offline_limit_exceeded` (and `days`); the
  token family is revoked and that is committed, so retries, a grace-shaped retry or a
  stolen copy cannot continue; the refusal is not contact, so repeated attempts cannot
  extend anything. A fresh OTP sign-in with the same device key reuses the same device row
  (same bill-number prefix) and restarts the clock. No migration: the columns exist.
- **App:** this ending clears only the session — the device key and every other local
  record are kept (`SecureStorage.clearSession`) — explains that OTP is required, and goes
  straight to Login, on a cold start or mid-use. Every other session end is unchanged
  (clears everything). Nothing is retried: the refused request never happened.
- **Order (independent review):** for a token presented by its own live device, the
  offline check runs before the revoked/reuse/expiry checks. Otherwise a phone away longer
  than the refresh token's 60 days, or retrying after a lost refusal (family already
  revoked), heard a different reason and the app wiped its device key. Every other refusal
  keeps its previous order and response. Known, accepted: `now()` is transaction-start
  time (stricter by at most a lock wait); `shop.max_offline_days` has no `CHECK (> 0)`
  constraint, but no API can set it and a bad value fails closed.
- The original F7 plan shifts by one: owner/helper access control is now F7.4, lost
  responses on money screens F7.5, ledger integrity and reversals F7.6.

### D-055 F7.2 Session lifecycle: shared renewal, safe resend, lost-response grace — **Accepted** (owner's decision on the grace), awaiting commit approval
- **Lost renewal response: one-time 60-second grace** (owner). A refresh token that was
  already replaced may be re-presented ONCE, by its own device (verified signature),
  within `REFRESH_REUSE_GRACE_S` = 60 s of being replaced, while its replacement has
  never been used: the unused replacement is revoked and a fresh pair issued (next
  generation, so the grace cannot repeat), audited `REFRESH_GRACE_REISSUED`. Every other
  re-presentation of a replaced token still revokes the whole family (theft). Two strict-
  policy tests were rewritten to the new policy; each theft case keeps its own test
  (replacement used, after 60 s, a second grace, another device).
- Holes closed (mine, security fixes): a refresh token is renewed only by the device it
  was issued to — one presented by another enrolled device of the shop is treated as
  leaked and its family revoked (`device_mismatch`); the renewal route now records its
  signature nonce (single-use), so a captured renewal request cannot be replayed (which
  would otherwise look like a lost response).
- App: every authenticated request goes through one sender (`BahiApiClient._authed`)
  with its token from `SessionManager`: renewed proactively within 60 s of expiry, and
  shared — one renewal in flight for every caller (two renewals with one token look like
  theft to the server). The ONLY automatic resend is after 401 `AUTH_INVALID`, which the
  server returns while checking the token, before anything is read or written; the
  resend is rebuilt and re-signed (fresh nonce) over the same bytes, so the same
  idempotency key. A dropped connection or timeout is never resent automatically — only
  the screen's own same-key retry may do that. 403 `DEVICE_REVOKED` ends the session.
- Only a server refusal of the renewal (`AUTH_INVALID`, `DEVICE_REVOKED`,
  `DEVICE_UNKNOWN`, `FORBIDDEN`) ends a session and clears storage. No network, a server
  error, or a bad device signature (often a wrong phone clock) keeps it. Fixes a real bug:
  a cold start without internet used to sign out AND wipe the device key, so the next
  sign-in registered a new device; it now shows "Server se jud nahi paaye" with a retry
  and keeps both. A session that ends mid-use says so; a cold start that must sign in
  again opens at Welcome as before.
- **Independent review (separate reviewer agent, 30 Nov 2026): no critical or high
  findings.** Fixed: (M1) a renewal still in flight could save the old session back after a
  sign-out or a new sign-in, leaving the phone permanently stuck — `refreshSession` now
  saves only over the very session it renewed, never creates a device key (a session with
  no key is over), and `SessionManager` drops any renewal started before a reset/sign-in
  (epoch guard); (M2) the offline screen had no way out — it now names a wrong phone clock
  and always offers "Sign out karke dobara sign in karein"; (M3) with no timeout a lost
  renewal response could take minutes to fail, missing the 60 s grace — renewal now times
  out at 20 s and is retried once, promptly; (M4, latent) renewal is refused if the device
  now belongs to another user (profile switch), so it can never silently bring the owner
  back; (L5) the whole token family is locked in one order before any decision, so theft,
  grace and renewal cannot deadlock; (L6) audit rows record the presenting device and what
  a grace discarded; (L9) a session end always reaches the UI even if clearing storage
  fails. Each fix has a test that fails without it.
  **Deferred:** (L7) a unique `(tenant_id, family_id, generation)` constraint needs a
  migration — with F7.5's. **For the owner (L8, pre-existing):** `max_offline_days` is
  checked only on access tokens, so a renewal (which any device does after 15 minutes)
  bypasses it; whether a long-offline device must re-authenticate is a policy decision.

### D-054 F7.1 Least privilege for the application role — **Accepted** (D-053), awaiting commit approval
Migration `0011_least_privilege` (privileges only — no table, column, row or policy
changes): REVOKE DELETE on the nine tables that had it (app_user, assertion_nonce,
customer, device, otp_request, phone_directory, refresh_token, shop, sync_envelope) and
REVOKE UPDATE on the six nothing updates (customer, supplier, expense_category,
phone_directory, assertion_nonce, sync_envelope). After it, `bahisaathi_app` holds
DELETE, TRUNCATE, TRIGGER and REFERENCES on no table. `SELECT ... FOR UPDATE` needs the
UPDATE privilege, which is why the tables the code row-locks or updates keep it (app_user,
device, otp_request, refresh_token, shop, product, product_cost_state).
`tests/test_privileges.py` pins the whole effective-privilege matrix, so a new table or a
widened grant fails until changed on purpose.

**Independent review (separate reviewer agent, 30 Nov 2026): no critical, high or medium
findings.** It confirmed 0011 removes exactly the claimed grants and adds none, downgrade
restores the prior state exactly, every privilege the code uses is still granted, all FKs
are NO ACTION, there are no SECURITY DEFINER functions, and the three triggers only read.
Fixed: (LOW-1) the migration's guard now checks EFFECTIVE privileges with
`has_table_privilege` — whoever granted them, PUBLIC included — plus column-level grants
and role memberships, and covers UPDATE on the revoked tables; `information_schema` hid
other grantors' grants, and a REVOKE cannot remove another grantor's grant, so such a
grant now stops the migration (proved on a throwaway DB: a PUBLIC DELETE and a role
membership each made 0011 refuse and roll back). (LOW-2) the tests use the same
effective-privilege matrix and also assert no column-level grants, no role memberships,
and no superuser/BYPASSRLS/CREATEROLE/CREATEDB. (LOW-3, owner's decision) `sync_envelope`
is now append-only: its only use of UPDATE was a redundant `FOR UPDATE` in the
idempotency check — the per-key advisory lock already serialises same-key requests (a
mutation removing that lock is caught by the concurrent-duplicate test) — so a bug can no
longer rewrite a stored content hash. Kept (LOW-4, informational): the tenant DELETE/UPDATE
policies on tables that lost those grants are inert, and keep any future re-grant
tenant-scoped. A future edit-customer, supplier
or category feature re-grants UPDATE in its own migration; nonce/OTP retention clean-up,
when built, runs as a maintenance role, not the request-serving one. The tenant DELETE
policies from 0002/0003 remain but are inert without the grant (removing them is not
needed for safety and would be a DROP on hosted).

`tests/test_isolation.py::test_cannot_delete_another_tenants_rows` now asserts the
stronger property — the DELETE is refused outright — instead of "0 rows deleted".

### D-053 F7 scope: owner's decisions on four points — **Accepted**, F7.5 implementation in progress
- **Helper reads: "counter view"** (owner; settles D-024 and PERMISSIONS §3 proposal 3).
  A helper may read stock/items, search customers and see the balance of the one customer
  being served, see suppliers they buy from, and only their own entries of today (and
  their own bills' invoices). Owner-only: dashboard totals, other people's Daybook entries,
  the sale report, the all-customer dues list, supplier dues totals, expenses.
- **Database-level role enforcement on owner-only tables** (owner). The backend sets the
  caller's server-verified role per transaction (like `app.tenant_id`); RLS policies refuse
  helpers on expenses and categories, supplier payments, business-details writes, item
  edits and stock corrections, user and device management. Aggregate reads stay
  API-enforced (helpers' own sales need the same ledger rows).
- **Pending money entries survive an app restart, on every money screen** (owner): sale,
  udhaar, payment in, purchase, Payment Out, expense — at most one pending entry each,
  stored encrypted on the device and re-sent with its original idempotency key.
- **F7.5 pending-write implementation (local, 30 Nov 2026):** every money write stores its
  exact request, timestamp and idempotency key in encrypted device storage before sending.
  An uncertain response keeps that record. A retry in the same live attempt replays it;
  after process restart, the next attempt of that type first replays the stored request and
  then routes the replayed server result through the normal saved-entry flow (invoice or
  ledger refresh); the newer form is never sent in that call. Editing a form cannot replace
  an unresolved request with a new key. The record is bound to tenant, user and device;
  identity mismatch or an invalid stored envelope blocks replay and retains the record. A
  definite 4xx refusal clears it except ambiguous 408/425/429; network/protocol/5xx
  uncertainty retains it. One pending request is kept per write type. Regression tests
  cover same-key retry, restart replay, identity mismatch, malformed data and HTTP 408.
  The existing explicit sign-out still clears all secure storage, including pending writes
  and the device key. Independent review found no material blocker; recovery after explicit
  sign-out remains outside this milestone.
- **Reversals in F7: simple entries** (owner): expense, payment in, Payment Out, plain
  udhaar (no items) and opening balances; owner-only behind the PIN re-check; a new linked
  REVERSAL txn, never an edit. Itemised sales and purchases are reversed through returns
  (F8).
- From the F7 inspection (not decisions, facts the plan acts on): the app DB role holds
  DELETE on nine tables that no code deletes from (app_user, assertion_nonce, customer,
  device, otp_request, phone_directory, refresh_token, shop, sync_envelope); access tokens
  live 15 minutes, refresh tokens 60 days with rotation and family revocation on reuse —
  so the app's refresh must be single-flight or concurrent refreshes would revoke the
  device; `require_reauth` exists but no route uses it and the app has no PIN screens.

## F6 Business details — 29 November 2026

### D-052 Business details on the server, versioned; a bill keeps its details — **Accepted** (owner's decisions on four points)
Migration `0010_business_profile`: `shop_profile` — append-only versions (SELECT/INSERT
only, RLS forced), one row per save — and a nullable `sale.profile_version` (composite FK).
- **A bill shows the details as at billing** (owner). Saving appends version N+1; every
  sale (itemised or plain udhaar) records the version current when it was issued, and
  `GET /v1/sales/{id}` returns that version as `business`, which the invoice prints. A sale
  from before F6 has NULL and shows version 1, which the migration seeds for every existing
  shop from `shop.name` with everything else empty — what the server actually knew.
  Details typed on a phone before F6 were device-only and session-only; they were never
  on the server, so they are not migrated.
- **Fields: today's form plus a full address** (owner): business name (required), owner
  name, business type, phone 1 and 2, email, address line, city, state, PIN code, shop
  licence number, GSTIN (optional). Not settings: currency (INR) and time zone
  (Asia/Kolkata — `business_date` depends on it); app language stays per device.
- **Bill numbering unchanged** (owner): A-12 per device. **No logo in F6** (owner): it
  needs file storage, to be decided with any other uploads.
- Only the owner saves (`POST /v1/shop/profile`, device-signed, 403 for a helper); both
  roles read (`GET /v1/shop/profile`) because a helper prints invoices. The shop is the
  session's, never the request's (`extra="forbid"` refuses a `tenant_id` in the body).
- Implementation choices (mine): validation is strict where a wrong value would be printed
  on a customer's bill — GSTIN shape, state code and the GSTN check digit; Indian mobile
  numbers, stored normalised `+91XXXXXXXXXX`; PIN code `[1-9]\d{5}`; state from the 36
  states/UTs. No cross-check of the GSTIN's state code against the chosen state (merged UT
  codes make that a false-rejection risk). Saving identical details writes no version (200).
  Concurrent saves are serialised by a per-shop advisory lock. `shop.name` follows the
  business name so sign-in and bootstrap show the same name. The audit row lists which
  fields changed, not their values (those are on the version row). Business contact
  details are stored readable: they exist to be printed on every invoice.
- **Independent review (separate reviewer agent, 29 Nov 2026): no critical or high
  findings.** Fixed: (medium) a save from stale details could silently write old values
  back over newer ones from another of the owner's phones — every save now carries
  `base_version`, refused with `STALE_VERSION` (409) under the per-shop lock if anyone has
  saved since, and the form re-reads the server copy whenever it opens and reloads on 409;
  (low) lengths are checked after normalising (a lowercased email can grow) and control
  characters are refused, so neither reaches the database as a 500; phones must use ASCII
  digits (Devanagari digits passed `isdigit`); a GSTIN typed with spaces is accepted;
  `shop.name` is compared with the shop row itself, so it can never drift from the
  business name, and creating a shop cleans the name once and refuses a blank one (the
  schema limit is now 120, matching the profile); a `CHECK` refuses a blank business name;
  the migration seed cleans names the same way and runs with `row_security = off`, so it
  fails instead of silently seeding through a filter; schema-level 422s name their field
  in the app; More says when the details failed to load rather than "fill them in"; the
  advisory lock uses a "PROF" tag like the others. Downgrade of `0010` destroys the
  version history (a re-upgrade shows every bill as version 1) — dev only, never hosted.
- Found on the emulator, not F6's to fix: the app refreshes its access token only at start
  and resume, so after an idle stretch any screen's write gets 401 until the app restarts.
  Pre-existing since Milestone 3; for F7's session handling. F6's own part — the error
  showing at the end of a long form, out of sight — is fixed (shown beside Save).

## F5 Expenses — 29 November 2026

### D-051 Expenses: owner only, paid when recorded, per-shop categories — **Accepted** (owner's decisions on four points)
Migration `0009_expenses`: account kind and txn kind `EXPENSE`; `expense_category` (per-shop
master data, SELECT/INSERT/UPDATE, no DELETE) and `expense` (1:1 with an EXPENSE txn,
append-only, SELECT/INSERT only); RLS forced on both.
- **Built-in categories, and the owner may add more** (owner). Ten built-ins (Rent,
  Electricity, Water, Salary, Transport, Delivery, Packaging, Maintenance, Phone / Internet,
  Miscellaneous) are rows per shop — seeded for existing shops by the migration and for new
  shops by `create_shop_with_owner` — so a custom category needs no migration. Names are
  unique per shop ignoring case; adding an existing name returns it (200), never a duplicate.
  No rename or delete in F5.
- **Paid when recorded** (owner): CASH or DIGITAL only, posting `+EXPENSE / -CASH` or
  `-DIGITAL` — exactly DATA_MODEL's posting. No payable account; an unpaid bill is recorded
  on the day it is paid.
- **No reversal yet** (owner): F7 builds one owner-only reversal, behind the PIN re-check,
  for every entry kind. Until then the read-back before saving is the safeguard.
- **Helpers do not see expenses** (owner): every `/v1/expenses*` and `/v1/expense-categories`
  route is owner-only (403 for a helper), and a helper's Daybook (`/v1/transactions`) leaves
  EXPENSE entries out in the query itself. Dashboard *totals* (Money Out) still include them
  until F7 gates the dashboard as a whole — so a helper's Daybook header can exceed the
  entries listed under it until then.
- Implementation choices (mine, recorded rather than asked): the category lives on the
  `expense` row, not on `ledger_line`, so the ledger gains no column. `GET /v1/expenses` is
  keyset-paginated on (business_date, recorded_at, txn_id), and its `summary` (total, count,
  cash/digital split, per-category totals) is aggregated in SQL over the whole filter,
  ignoring the page, so a long list can never understate the total. The date defaults to
  today; past dates are allowed, future ones are refused on the device (the server takes the
  device's `business_date` as it does everywhere). No attachments: there is no file storage,
  and adding one is a paid-service decision for the owner.
- **Technical debt, kept as is (owner, 29 Nov 2026):** every money field in the API accepts
  an integer-valued JSON *string* (`"25000"`) as that many paise — Pydantic's lax mode, on
  every endpoint since Milestone 2. Floats, decimal strings and booleans are refused, so no
  amount can come out wrong, but it is looser than D-019. The owner decided not to change
  it in F5; it is to be addressed separately, after analysing compatibility across all
  existing endpoints and clients.
- **Independent review (separate reviewer agent, 29 Nov 2026): no critical or high
  findings.** Fixed before commit: the migration now refuses to finish unless every shop
  got exactly its ten built-ins (probed on a throwaway DB with shops: seeds 10 each, and
  the guard raises when one is missing); a category name that grows when case-folded is a
  422, not a 500; the summary is one grouped statement (one snapshot), so total, split and
  categories always agree; `list_transactions` leaves expenses out unless asked
  (`include_expenses=False` by default — deny by default); after a save whose outcome is
  unknown (network), the Expense form locks so the only retry is the same attempt with the
  same key; the back arrow, not just system back, is held while a save is in flight (shared
  `BahiBackButton`, so every money screen gains it); `parseRupeesToPaise` range-checks in
  BigInt and throws `MoneyError` instead of silently wrapping a huge amount (a pre-existing
  money-path bug, reachable from every amount field). New tests cover each, and each fails
  when its fix is removed.
  Accepted, not changed: the category cap (60) can be exceeded by one or two under
  concurrent adds — it touches no money. **Deferred to F7** (with the reversal design): a
  deferred trigger tying each `expense` row to its EXPENSE / CASH-or-DIGITAL ledger lines,
  so any future writer (a reversal above all) cannot make the expense report and Money
  Out disagree. Payment Out and Purchase forms still mint a new key when edited after a
  lost response (pre-existing, same fix as Expense) — for F7's pass over every money form.
  Downgrade of `0009` refuses once any expense exists (CHECK), as `0008` does.

## F4 Suppliers and purchases — 29 November 2026

### D-050 Suppliers, purchases and weighted-average costing — **Accepted** (owner's decisions on four points)
- **Pre-F4 stock is uncosted and sold first** (owner). Stock received before F4 (F3 opening
  stock, counts) was never posted to INVENTORY; nothing is posted for it retroactively and
  no cost is invented for it, including from the F3 "reference only" purchase price. Each
  item's cost state tracks `uncosted_qty` separately from its weighted-average pool; issues
  take uncosted units first. A sale line that draws on any uncosted unit keeps
  `cost_basis = UNKNOWN` (excluded from profit coverage); COGS is posted only for units
  drawn from the costed pool, so INVENTORY always equals the pool's value. Weighted-average
  costing starts with each item's first F4 purchase. Historical sales are never touched.
- **Purchase lines are items only** (owner). Each line is a stock receipt with its real unit
  cost; non-stock spending is an Expense (F5).
- **Payment Out to settle supplier dues is owner-only** (owner), server-enforced; helpers may
  still pay on delivery as part of recording a purchase ("Record purchase / stock received").
- **Both roles add suppliers and see supplier dues** (owner), like customers; helper scoping
  of reads stays with F7.
- Accounting follows DATA_MODEL's chart of accounts: purchase `+INVENTORY / -CASH -DIGITAL
  -AP(supplier)`; sale of a costed item adds `+COGS / -INVENTORY` inside the SALE txn; damage
  and counts valued at weighted average post `STOCK_ADJUSTMENT / INVENTORY` (nothing when the
  cost is unknown); supplier opening dues `-AP / +OWNER_EQUITY`; Payment Out `+AP / -CASH or
  -DIGITAL`. Supplier parties get their own `ledger_line.supplier_id` (FK to `supplier`),
  constrained so AP lines and only AP lines carry it.
- **F1 is not recalculated.** COGS only adds lines to new SALE txns; the SALES, DISCOUNT,
  CASH, DIGITAL and AR lines of a sale, the dashboard, the Daybook and customer balances are
  unchanged — proven by regression tests before F4 is called done.
- Implementation choices (mine, recorded rather than asked — they follow from the above):
  Payment Out has its own `supplier_payment` table, so the customer `payment` table and its
  CHECKs are untouched. There is **no "last known cost" fallback** (DATA_MODEL suggests one):
  it would post COGS for units no INVENTORY value backs, breaking the conservation that
  INVENTORY = SUM of every item's pool. A purchase that arrives while stock is negative first
  fills the units already sold; their real cost is recognised as COGS in the purchase txn
  (the earlier sale is never rewritten). Cost-state rows are locked FOR UPDATE in sorted
  product order, so two counters selling the same items cannot lose an update or deadlock.
  New items' opening stock and counts that find more are uncosted (no purchase behind them).

## F3 Items and stock — 29 November 2026

### D-049 Items and stock on the server: quantities now, costing in F4 — **Accepted** (owner's decisions on four points)
Migration `0007_items_stock`: `product` (mutable master data, archived never deleted) and
`stock_movement` (append-only, RLS forced, SELECT/INSERT only). Stock on hand is always
`SUM(stock_movement.qty_base)`, read, never stored — so DATA_MODEL invariant 7 holds with no
cache to drift.
- **Quantities now, costing in F4** (owner). No `product_cost_state`, no COGS/INVENTORY
  postings; sale lines keep `cost_basis = UNKNOWN`. Opening-stock receipts keep their
  `unit_cost_paise` so F4's weighted average has it. A stock change is a `STOCK` txn with
  no ledger lines; the money Daybook (`GET /v1/transactions`) leaves those out, and an item's
  stock history is its own list (`GET /v1/products/{id}/movements`).
- **Each item has its own unit** (owner) — kg, g, l, ml, pcs, dozen, packet, box — not
  DATA_MODEL's GRAM/MILLILITRE/PIECE base units: an integer paise price per gram cannot
  represent Rs 45.50/kg. Quantities are NUMERIC(18,3) in that unit. The unit cannot change
  once the item has any movement (it would silently re-mean every recorded quantity).
- **Helpers add items; only the owner edits them or corrects stock** (owner), enforced in
  the API and recorded as three new rows in PERMISSIONS.md.
- **Typed lines stay amount-only** (owner): no item is created by a sale. The line editor
  links a picked item, or a typed name that exactly matches one; "Items list mein bhi jodein"
  creates an item only when ticked.
- A physical count is sent as what was counted; the server computes `counted - on_hand`
  under a per-item advisory lock, and the idempotency hash covers the count, so concurrent
  counts cannot both apply a stale difference and a retry never re-applies one.
- A sale of an item takes it out of stock in the same transaction as the sale; item checks
  run after the idempotency check, so a retry of a committed sale replays even if the item
  was archived since. Negative stock is allowed and flagged (`is_negative`).
- Stock changes are read back before saving (opening stock, damage, count) — the D-042
  principle that a record which can only be corrected, never edited, is read back first.

## F2 Server-backed Daybook — 29 November 2026

### D-048 The Daybook is read from the server; its entries reconcile with its header — **Accepted** (owner's decisions on two points)
`GET /v1/transactions?from=&to=&limit=` (read-only, newest first, `limit` 1–500) lists every
transaction — itemised sales, udhaar, payments, opening balances. Daybook and Bills read it;
payments are no longer copied into a session-only list, so both screens are identical after
an app restart and on every device.
- Each entry's `money_in_paise` / `money_out_paise` are its own CASH/DIGITAL ledger lines —
  the same lines `dashboard_summary` sums — so a day's entries always add up to that day's
  header. A test enforces it, including on hosted.
- **Opening balances are listed**, labelled `OPENING BALANCE`, moving no money and adding
  nothing to Sales (owner's choice, 29 Nov 2026).
- **Helper scoping is deferred to F7** with the other reads (owner's choice): the endpoint
  uses `current_caller` like `/v1/sales` and the dashboard.
- Totals never come from a capped list. The Daybook header and Bills' "Today's sales" are the
  server's full-day `dashboard_summary`; the lists are capped (Daybook 500 per day, Bills 100
  most recent) and say so when they reach the cap ("there may be more"), so a busy day is
  never silently understated. (Bills previously summed its 100-entry list — fixed in review.)
- `RecentActivityStore` now holds only the bill types with no backend (F8), marked LOCAL.

## Android back fix — 29 November 2026

### D-047 System back mirrors each screen's back arrow; only Home and Welcome exit the app — **Accepted**
The bug: every signed-in screen sits on `AppShell`'s nested `Navigator`, but Android's back
event reaches the app's root navigator, which holds one route — so back closed the app from
any inner screen. Login and Shop Setup had the same bug (they are states of one switch, not
routes).
- `AppShell` wraps its navigator in `NavigatorPopHandler`, so back pops inner screens.
- On the shell root, back on Parties / Bills / Items / More switches to **Home** first (the
  usual bottom-navigation convention); back on Home with nothing pushed is the one place that
  leaves the app, and so is back on Welcome.
- `BahiBackButton` (`widgets/ui_kit.dart`) makes system back do exactly what the screen's
  arrow does: read-back → entry on Add Customer / Record Udhaar / Record Payment, code → phone
  on Login, Shop Setup → Login.
- While a money write is in flight, system back is ignored (and the New Sale read-back sheet
  cannot be dismissed), so a save is never abandoned with no one to show its result to. The
  arrows themselves are unchanged, as the owner required.
*Why Home-first:* exiting from a secondary tab surprises users; this matches how Android's own
bottom-navigation apps behave. It is a reversible UX choice, recorded here rather than asked.

## F1 Sales — 29 November 2026

### D-043 One sale = ONE `SALE` txn with a split settlement; "Sales" means only real sales — **Accepted** (owner's decision)
Resolved by the owner, 29 November 2026, choosing the recommended option on each of three
questions.

- **One transaction per bill.** An itemised bill is posted by `POST /v1/sales` as one `SALE`
  `txn` whose `sale` row carries `cash_paise` / `digital_paise` / `credit_paise` (settlement
  `CASH`, `DIGITAL`, `CREDIT` or the new `SPLIT`), with its lines in the new `sale_line`
  table (migration `0006_sales`). Postings: `+CASH`, `+DIGITAL`, `+AR(customer)`,
  `+DISCOUNT`, `−SALES subtotal`. It replaces the earlier device-side composition
  (`recordUdhaar(total)` then `recordPayment(received)`), which wrote two transactions for
  one bill and counted a paid sale's value twice in the dashboard.
- **Dashboard "Sales"** (`total_paise`) is net sales: `−SUM(SALES + DISCOUNT)` over that
  day's `SALE` transactions only. **Money In / Out** are the positive / negative `CASH` and
  `DIGITAL` lines of every transaction that day — money that actually moved.
- **Opening balances post to `OWNER_EQUITY`**, not `SALES`, so they are neither a sale nor
  money received. (Existing opening transactions posted before this change keep their
  `SALES` leg — the ledger is append-only — and are excluded from "Sales" anyway because
  their `txn.kind` is `OPENING`, not `SALE`.)
- The server computes every amount from quantities and unit prices — line totals half-up
  at the line (`docs/DATA_MODEL.md`), subtotal, total, credit — and refuses a
  client-supplied total outright (`extra="forbid"`). A deferred constraint trigger,
  `sale_lines_sum`, enforces `SUM(line_total_paise) = total_paise + discount_paise` at
  commit, so the lines cannot drift from the stored total even through a bug.
- Credit needs a customer: a sale with an unpaid part and no `customer_id` is refused.

### D-044 Bill numbers are `<device seq_prefix>-<n>`, allocated by the server — **Accepted**
`_next_bill_number` takes a transaction-scoped advisory lock per (shop, prefix), reads the
highest numeric suffix, and returns the next one; a unique partial index
`uq_sale_bill_number (tenant_id, bill_number)` backs it. The device shows "Auto" before
saving and the server's number after.
*Why:* a number guessed on the device (the old `claimInvoiceNo()` counter) is wrong across
devices, after a restart, and on a retry. The per-device prefix is already what `seq_prefix`
exists for, keeps numbers short, and needs no cross-device coordination. The lock order on
the sale path is idempotency → bill → audit, and nothing takes them in another order.
*Consequence:* numbers are gap-free per prefix only among committed sales; a rolled-back
attempt consumes nothing because the number is read, not reserved.

### D-045 An "Additional charge" on New Sale is sent as a line, not a new field — **Accepted**
The server has no charge field. Rather than add one (a schema and posting decision), a charge
is sent as a line `"Additional charge"`, qty `1.000`, unit price = the charge. It is stored,
printed on the invoice, counted in the total, and covered by the lines-sum trigger.
*Why:* it is honest and lossless with no new money semantics; a discount, which does change
the postings, already has its own `DISCOUNT` account and field.

### D-046 Device quantities are integer milli-units; fractional quantities are now allowed — **Accepted**
`app/lib/core/quantity.dart` parses typed quantities into milli-units with integer
arithmetic only (at most 3 decimals, rejected rather than rounded beyond that — the same rule
as the server's `ensure_quantity`), sends them as decimal strings (`"1.500"`), and previews
line amounts with the server's own half-up rule. The local Items stock moved to milli-units
too. This closes the "whole numbers only" limitation that was waiting on the rounding rule,
which `DATA_MODEL.md` already fixes as half-up at the line.

## Milestone 3 — 28 November 2026

### D-041 `business_date` on the device is UTC+05:30 fixed-offset, no timezone package — **Accepted**
`app/lib/core/business_date.dart` computes the device's local `Asia/Kolkata` date by
adding a fixed `Duration(hours: 5, minutes: 30)` to `DateTime.now().toUtc()`, rather
than depending on a timezone-database package.
*Why:* India has one single, DST-free UTC offset with no scheduled change, so this is
exact, not an approximation — and the task brief for this work explicitly forbade
adding a new pubspec dependency.
*Consequence:* this becomes wrong only if India ever changes its UTC offset, which
would be a rare, well-publicised event with time to update one constant.

### D-042 `AddCustomerScreen` reads back before saving **when, and only when, the opening balance is non-zero** — **Accepted**
*Resolved by the owner, 28 November 2026. Supersedes the Proposed wording below.*

The resolution: the trigger for a read-back is whether a **financial record is written**,
not which screen the user is on.

- `opening_balance_paise != 0` — `create_customer` writes a real `OPENING` transaction
  plus an AR `ledger_line` for it (`backend/src/bahisaathi/ledger/service.py`). The
  ledger is append-only (rule 3), so that posting can never be edited away, only
  reversed. `AddCustomerScreen` therefore now has the same two-step
  `_Step.entry` → `_Step.preview` shape as `RecordUdhaarScreen`/`RecordPaymentScreen`:
  the primary button reads "Aage Dekhein", the preview card reads back the name, phone
  and "Opening balance: ₹X (aapko milega / aapko dena hoga)", and only that step has a
  Save button. The confirmed payload is frozen into a `_PendingCustomer` at preview
  time, so what is sent is exactly what was shown, not a re-read of the controllers.
- `opening_balance_paise == 0` — no `txn` and no `ledger_line` are written at all, only
  a `customer` row. There is no financial record to read back, so a single-tap Save
  stays, and the button keeps saying "Save".

*Why this resolution rather than "always preview" or "never preview":* rule 5 exists to
stop money being committed without the shopkeeper seeing it. A customer row with no
balance commits no money, and making every new customer a two-tap flow would add
friction to the most common case (adding a walk-in to the book) without protecting
anything. Tying the read-back to `opening_balance_paise != 0` is the same condition the
server itself uses to decide whether to post a transaction, so the two can't drift apart
in meaning.

*Consequence / known gap:* `POST /v1/customers` carries **no** `idempotency_key` in the
API contract, unlike `/udhaar` and `/payments`. So a retry after a lost response can
create a second customer row (and a second `OPENING` posting). The read-back does not
fix that, and the screen's transport-error message says so explicitly rather than
inviting a blind retry. Giving `create_customer` an idempotency key is a backend
contract change and is not in this entry's scope.

*Tests:* `app/test/screens/add_customer_screen_test.dart` — "a non-zero opening balance
shows a read-back step and sends nothing until it is confirmed" and "a zero opening
balance writes no transaction, so one tap saves".

<details>
<summary>Original Proposed wording, kept for the record</summary>

CLAUDE.md rule 5 ("nothing is saved without read-back... no silent writes, ever") is a
non-negotiable. `AddCustomerScreen` creates a customer with an optional signed opening
balance (money) on a single Save tap after validation, with no intermediate preview
screen, while `RecordUdhaarScreen`/`RecordPaymentScreen` both refuse to show a Save
button at all until the amount has been validated and read back.
*Why this shape was built:* the task brief that specified these screens described
`AddCustomerScreen` as "Save button" with no preview step, matching the reference
product screenshot's single-step add-customer form, while explicitly calling out the
read-back requirement only for the udhaar/payment screens. Working rule 2 ("don't build
features that weren't requested") argued against adding a preview step the brief didn't
ask for; rule 5 argues the opposite, since an opening balance is still money.
*Why this is Proposed, not Accepted:* this is a money-adjacent product decision
(working rule 8), not an engineering one, and the brief's silence on a preview step for
this one screen is not the same as the owner having decided against one.
*If the owner wants a preview added:* straightforward — add a `_Step` state to
`AddCustomerScreen` the same way `RecordUdhaarScreen` has one, with a read-back line
like "<Name> add hoga, opening balance ₹X (aapko milega/dena hoga)".

</details>

### D-040 Ledger built as a narrowed six-table slice, not the full fourteen — **Accepted**
The first ledger migration (`0003_ledger`) ships `customer`, `txn`, `ledger_line`,
`sale` and `payment` only. `supplier`, `product`, `product_unit_conversion`,
`sale_line`, `stock_movement`, `product_cost_state`, `payment_allocation`,
`pending_action`, `consent` and `message_log` are deferred. Three vocabularies are
narrowed by their `CHECK` constraints to match: `txn.kind` to `SALE`, `PAYMENT_IN`,
`OPENING`, `REVERSAL`; `ledger_line.account_kind` to `CASH`, `DIGITAL`, `AR`, `SALES`;
`sale.settlement` to `CASH`, `CREDIT`, `DIGITAL` (no `SPLIT`); `payment.party_type` to
`CUSTOMER` only and `payment.direction` to `IN` only.
*Why:* the 48-hour MVP's first milestone needs udhaar, payment-received and a
balance-reconciling dashboard working end to end; it does not yet need purchases,
itemised billing, stock, weighted-average cost or messaging, each of which the full
design in `docs/DATA_MODEL.md` correctly reserves its own table for. Shipping all
fourteen tables now would mean several of them sit empty behind code nothing calls,
while the vocabulary `CHECK`s would have to either admit values no code posts yet
(a real gap in default-deny) or be written narrow and then edited again once the
later tables land — which is exactly the same migration this decision asks for, just
deferred to when the first additional table arrives.
*Consequence:* `create_customer`'s optional opening balance posts its balancing leg to
`SALES` rather than the full model's `OWNER_EQUITY`, since `OWNER_EQUITY` is one of the
accounts this slice deliberately excludes and `SALES` is the only in-scope account that
can stand opposite an AR debit. This is a known simplification, not a sign that opening
balances and credit sales are the same kind of event — revisit when `OWNER_EQUITY`
(and a real place to put non-sale AR debits) ships.
*Full Milestone 3 remains the eventual target.* Each deferred table is still in
`docs/DATA_MODEL.md`; nothing here removes that design, it only sequences it.

## Milestone 3 — 27 November 2026

### D-034 Payment allocation is manual, not FIFO — **Accepted** (owner's decision)
Supersedes **D-016**. A payment is matched to bills by explicit `payment_allocation` rows
supplied by the client. The server never infers a match. When a payment arrives with no
allocations, the whole amount sits unallocated on account.
*Why:* the owner's call. FIFO is a guess dressed as a rule, and the guess is wrong exactly
when it matters — a customer paying for one specific sack is not paying off the oldest
bill. An implicit allocation also has to be undone by a reversal later, so a wrong guess
costs two entries and an explanation.
*Consequence:* this needs a screen that does not exist yet, and the voice path (Milestone
4) needs its own answer for how a spoken "₹500 jama" is allocated. Not invented here.
*Closes:* D7, which `DATA_MODEL.md` marked "needs your confirmation" while D-016 recorded
it as accepted and the open-questions list still carried it. Three documents disagreed.

### D-035 `txn.reversed_by_txn_id` is dropped, and reversal state derived — **Accepted** (owner's decision)
`DATA_MODEL.md` specified it as a denormalised pointer "for fast is-this-live". The column
is removed. `reverses_txn_id` plus an index on `(tenant_id, reverses_txn_id)` answers the
same question with a `NOT EXISTS` lookup.
*Why:* `txn` is append-only and the application role is granted `SELECT, INSERT` only, so
nothing could ever have written that column. Keeping it would have meant either a dead
column that silently reads NULL forever, or granting UPDATE on the ledger and breaking
non-negotiable rule 3. The indexed lookup costs a cheap query and keeps the invariant.
*Alternative rejected:* a small mutable `txn_reversal_state` table. It preserves O(1)
reads but adds a cache that can drift from the ledger, which is the thing double-entry
exists to avoid.

### D-036 `sale` and `payment` are append-only too — **Accepted**
`DATA_MODEL.md` lists `txn`, `ledger_line`, `sale_line`, `payment_allocation`,
`stock_movement`, `audit_log` and `change_log` as append-only, but not `sale` or
`payment`.
*Why:* both are 1:1 extensions of an append-only `txn` — a row per transaction, carrying
its totals and settlement. Nothing should ever mutate them, and leaving them writable is
a hole in rule 3 that the first convenient bug fix would use. Corrections stay reversals.

### D-037 One source of truth for how to reach the database — **Accepted**
`BAHI_TEST_DATABASE_URL` (and `BAHI_DATABASE_URL`) are authoritative. Host, port, user and
password for any `psql` subprocess are parsed back out of the URL by
`bahisaathi.db.pgtools`, shared by the test harness and `scripts/db_reset.py`.
*Why:* the port had been written in two places and they drifted — the URL said 5433 while
the server listened on 5432 — so the suite could not run at all, and the recorded
"153 passed" could not be reproduced. A second copy of a connection detail is a latent
outage, and this one had already happened.
*Note:* `scripts/bootstrap_db.sql` genuinely needs the `psql` binary, because it uses the
psql metacommands that psycopg cannot execute. It is located via `BAHI_PSQL`, then PATH,
then the standard Windows install path, since the Windows installer does not add it.

### D-038 All tooling runs through a pinned Python 3.12 virtualenv — **Accepted**
`backend/.venv`, created by `make venv`, with every version from `pyproject.toml`.
*Why:* the machine's global interpreter was missing `psycopg`, `hypothesis` and `ruff`
while every other package was off its pin. A money path tested against different library
versions than it ships with has not really been tested. Python 3.12 rather than 3.14
because `psycopg[binary]==3.2.3` has no wheels for 3.14, and building it from source would
trade a reproducible pin for a local compiler.

### D-039 Flutter SDK outside OneDrive, analytics off, durability tested on the Dart VM — **Accepted**
Flutter 3.50.1 installed at `C:\flutter`, not under the OneDrive-synced project
directory. `flutter --disable-analytics`. The Milestone 3 durability gate is a
`flutter test` against a real on-disk SQLite file, not an on-device integration test.
*Why, in order:* OneDrive sync on an SDK tree causes file-lock failures and makes builds
non-deterministic. Analytics reports usage and package dependencies to a third party,
which is the wrong default for a project holding shop and customer data under DPDP.
And `flutter test` needs no Android SDK or emulator, so "entries survive restart" can be
proven now, and proven without depending on emulator hardware acceleration — the Android
SDK is still required before any real build.

---

## Milestone 2 — 27 November 2026

### Owner's answers to the Milestone 0 open decisions — **Accepted**

| Ref | Decision | Answer |
|---|---|---|
| D1 | Device model | **Owner's own phone, plus one shared counter device.** The owner's phone is `PERSONAL` and fully trusted; the counter device is `SHARED` and helpers tap a profile plus PIN. |
| D3 | Billing | **Simple bills first.** `hsn_code` and `tax_rate_bps` are in the schema from migration 0001 so GST needs no migration. |
| D4 | Helper permissions | **Only the over-limit pending-approval path is adopted.** Helper correction requests and the helper dashboard restriction were declined — see D-023 and D-024 for what that means in practice. |

Still unanswered and not yet blocking: D2 (paid-service budget), D5 (voice retention),
D6 (WhatsApp sender), D8 (speaker ID), D9 (target device spec),
D10 (Milestone 1 recordings). D2 and D9 become blocking for Milestone 1; D10 blocks it
outright.

### D-023 Helpers cannot request corrections — **Accepted (owner's decision)**
The owner declined the correction-request flow. Consequence to design around: a helper
who mis-enters has no in-app path, so the owner must void it from their own phone.
Milestone 3's manual-entry screens therefore need the read-back and the edit-before-save
step to be unusually hard to rush, because for a helper it is the only chance to catch
an error. Worth revisiting if pilot shops report helper mistakes accumulating.

### D-024 Helper dashboard scope left as the spec has it — **Accepted (owner's decision)**
The owner declined restricting helpers to stock plus their own shift. The spec's own
rule still stands and is not in question: revenue and profit are owner-only, in the app,
behind a PIN, and unreachable by voice. So the open part is the remaining dashboard
figures (expense totals and outstanding across all customers). Implemented conservatively
for now — helpers get stock and a single customer's balance, which is what selling
requires — and the aggregate view is owner-only until the owner says otherwise. Raised
again in Milestone 8 when the dashboard is actually built.

### D-025 `create_shop_with_owner` sets the tenant GUC before the first insert — **Accepted**
`shop`'s INSERT policy checks `id = app.tenant_id`, so with no tenant set the very first
insert of a new shop is denied: creating a tenant would require that tenant to exist.
The id is generated first and announced with `set_config` before the row is written.
*Why not the alternatives:* provisioning through the owner role would put a
privileged path in the request flow, and exempting `shop` from its INSERT policy would
remove the check that stops a shop row being written into another tenant.
*Found by:* `tests/test_isolation.py`.

### D-026 RLS policies use `NULLIF(current_setting('app.tenant_id', true), '')` — **Accepted**
Not just `current_setting(..., true)`. Once a custom GUC has been set on a backend,
`SET LOCAL` reverts it at commit to its reset value, which is the **empty string**, not
NULL. Without the `NULLIF`, `''::uuid` raises `invalid input syntax for type uuid`
instead of evaluating false. Still fail-closed — the query returns nothing — but as a
500 on a *reused pooled connection* rather than a clean empty result, which is the kind
of fault that appears only under load. `NULLIF` maps both NULL and `''` to NULL so the
comparison is false and the session sees zero rows.
*Found by:* `tests/test_isolation.py::test_tenant_guc_does_not_survive_the_transaction`.

### D-027 Security-relevant state is committed before the error it describes — **Accepted**
`_persist_then_fail` in `auth/service.py`. The session wrappers roll back on exception,
which silently destroyed two protections:

* the wrong-OTP attempt counter rolled back, making a six-digit code unlimited-retry;
* a detected refresh-token-reuse revocation rolled back, so theft was detected and then
  nothing was done about it.

Both were live bugs, and neither was visible from reading the code — the tests caught
them by asserting on persisted state rather than only on the raised exception. Any
future error path that writes a counter, a lock-out or a revocation must use this
helper.
*Found by:* `tests/test_auth.py::test_attempts_are_capped` and
`::test_reusing_a_rotated_token_burns_the_whole_family`.

### D-028 Device keys are ECDSA P-256, not Ed25519 — **Accepted**
Android Keystore has supported EC P-256 since API 23; Ed25519 only from API 33. With a
minimum of Android 8 we cannot use Ed25519 and still have the key held in hardware, and
hardware-backed is the entire point of device binding. Other curves are rejected at
registration so a software key cannot pose as a hardware one.

### D-029 The OTP sender is a FastAPI dependency — **Accepted**
So tests can substitute a recording sender. The alternative was having tests recover the
code from its stored hash, which means brute-forcing PBKDF2, or storing the code
recoverably — weakening production for a test's convenience. Neither was acceptable.

### D-030 Refresh-token reuse burns the whole family — **Accepted**
Rotating on every use detects a leak; revoking only the replayed token would leave the
thief's copy valid. The legitimate device has to sign in again, which is the right trade
against a live session in someone else's hands.

### D-031 Sync-push rejections do not delete the device's entry — **Accepted (design, implemented in M3)**
Already in the architecture; recorded here because the `sync_envelope` table landed in
Milestone 2. Same key with the same content hash returns the stored result; the same key
with a *different* hash is a 409 surfaced to the user. Silently keeping one of two
divergent versions of a money record is how a ledger goes quietly wrong.

### D-032 SQLAlchemy sync, not async — **Accepted**
The database is the bottleneck at this scale, and FastAPI runs `def` endpoints in a
threadpool. Async SQLAlchemy adds real footguns (session sharing across tasks, greenlet
errors) for throughput this product will not need before the architecture changes anyway.
Revisit if a profile shows request concurrency, not query time, as the limit.

### D-033 Explicit columns instead of `Annotated` declarative shortcuts — **Accepted**
The annotated-declarative style saves characters and costs clarity exactly where being
wrong is expensive: timezone awareness and integer width. Every column states its type.

---

## Milestone 0 — 27 November 2026

### D-001 Double-entry ledger with a fixed account enum — **Accepted**
Every transaction posts balanced lines summing to zero, over an `account_kind` enum plus an
optional `party_id` rather than an account table.
*Why:* Milestone 8's gate is "figures reconcile with the ledger". With double-entry, reconciliation
is an assertion (`SUM = 0`) and every report is a projection of the same lines. Without it,
reconciliation is bespoke code per report, and partial payments plus reversals are exactly where
such code goes wrong. Shop users never see an account name.
*Alternative rejected:* typed entry rows with derived balances — simpler to read, but
reconciliation and reversal correctness become manual.

### D-002 Android system TTS for read-back, not cloud TTS — **Accepted**
*Why:* cloud TTS at ₹2.00/1,000 characters is roughly ₹144 per shop per month, more than the ASR
bill. System TTS is free and works offline.
*Cost:* the Hindi voice pack may be missing on cheap devices. Mitigation: detect, offer the
install, fall back to on-screen read-back plus a tone.

### D-003 Push-to-talk, no wake word — **Accepted**
*Why:* a noisy shop generates constant false triggers, a wake word costs battery, and false
triggers would send unintended audio to a paid API. Holding a button is also honest about when the
shop is being recorded.

### D-004 All ASR, TTS and model calls proxied through the backend — **Accepted**
*Why:* the spec forbids vendor credentials in the app package. A proxy also gives one place for
per-shop cost tracking and rate limiting, and lets a vendor swap happen without an app release.

### D-005 Speaker ID on-device only, off by default, advisory only — **Accepted**
*Why:* Azure AI Speaker Recognition retired 30 September 2025. An on-device engine keeps voice
biometric templates off our servers, which is the cleanest DPDP posture. Reliability with three
speakers in shop noise is unknown until measured, and the spec already requires it be optional and
never permission-granting. Primary identity in Milestone 5 is profile-tap plus PIN.

### D-006 Quantity as integer milli-base-units on device, `NUMERIC(18,3)` on server — **Accepted**
Base units: `GRAM`, `MILLILITRE`, `PIECE`.
*Why:* SQLite has no decimal type, so a device-side integer is the only exact option, and ×1000 is
lossless both ways. Real shop quantities (250 g, 500 ml, 1.5 kg, 12 pieces) are exact. Three
decimal places exist so an odd product needing a fractional piece never forces a migration.

### D-007 Cross-row money invariants enforced by deferrable constraint triggers — **Accepted**
*Why:* `SUM(lines) = 0` and "lines sum to the sale total" span rows, so a `CHECK` cannot express
them. A deferred trigger enforces them at commit, where no new code path can bypass it. Service
layer validation alone fails the first time someone adds a second write path.

### D-008 Permission policy generated from one YAML source into Python and Dart — **Accepted**
*Why:* the spec requires enforcement on the server *and* on the device when offline. Two
hand-written implementations will drift, and drift in a permissions system is a security bug that
only appears offline. Parity, completeness and denial tests make the agreement provable.

### D-009 Client-generated UUIDv7 as the primary key — **Accepted**
*Why:* makes "merge by id" and "idempotent replay" the same mechanism, which satisfies Milestone
3's gate structurally rather than by extra logic. Time-ordered so it indexes well.
*Consequence:* a replay with the same id but different content must be a 409, not a silent no-op —
silently keeping one of two divergent money records is how ledgers go quietly wrong.

### D-010 Credit limits offline are advisory; breaches are accepted and flagged — **Accepted**
*Why:* two offline devices cannot coordinate. Rejecting a sale the shopkeeper already made and the
customer already walked away with would put our record out of step with reality, which is worse
than a visible breach the owner can act on. The device checks the last synced figure; the server
flags `CREDIT_LIMIT_BREACHED` for owner review.

### D-011 Ledger envelopes are never rejected for business reasons — **Accepted**
*Why:* a recorded entry is a fact about the shop. Rejection is limited to authorisation and schema
failure, and rejected envelopes go to a visible quarantine for the owner, never silently dropped.
The server disagrees via `flags`, not by discarding.

### D-012 Blocked voice intents are recognised, then refused with an explanation — **Accepted**
*Why:* "aaj kitna becha?" answered with "samajh nahin aaya" teaches the shopkeeper the product is
broken. Answered with "ye jaankari sirf app mein" it teaches them the money is protected. Each
refusal is spoken and shown, audit-logged with `decision = DENY`, and has a test asserting nothing
was written.

### D-013 Sale carries a total from the start, with optional lines — **Accepted**
*Why:* voice credit sale (M4) lands before itemised billing (M6). Amount-level sales in M4 and
lines in M6 with the invariant "lines, when present, sum to the total" means no schema rewrite and
no change of meaning. `txn`, `ledger_line` and `stock_movement` are all created in the M3
migration so stock history has no gap and M6 ships UI rather than a backfill.

### D-014 Attribution columns exist from the first migration — **Accepted**
`actor_user_id`, `actor_device_id`, `approved_by_user_id`, `speaker_hint_*`.
*Why:* roles arrive in M5 but the ledger starts in M3, and attribution cannot be retrofitted onto
an append-only ledger.

### D-015 Unknown cost basis makes profit unavailable, with coverage reported — **Accepted**
Weighted average cost; fall back to last known WAC when stock is non-positive; otherwise
`cost_basis = UNKNOWN`, `cogs_paise = NULL`, no COGS or INVENTORY lines, and the sale still
balances.
*Why:* resolves the spec's open edge (a sale before any purchase, and sales while stock is
negative) without ever treating missing cost as zero cost. Profit is always reported next to the
share of sales it covers.

### D-016 FIFO payment allocation with explicit allocation rows — **Superseded by D-034**
Oldest open credit sale first, remainder on account.
*Why:* "₹60 against which bill?" has to be answerable for statements and reversals to be correct.
Append-only allocations mean a re-allocation reverses and re-adds rather than mutating.

### D-017 Sync pull served only up to a safe high-water mark — **Accepted**
*Why:* `BIGSERIAL` values are claimed before commit, so a transaction holding seq 5 can commit
after one holding seq 6; a naive cursor that has read 6 would never see 5. The endpoint serves
only the highest contiguous sequence with no older transaction in flight. Tested with concurrent
writers, because this failure is silent — it just loses an entry.

### D-018 Device time untrusted; `business_date` computed on device and never rewritten — **Accepted**
`occurred_at` device-local for display, `recorded_at` server-authoritative for ordering, skew
beyond 10 minutes flags the entry.
*Why:* the shopkeeper's sense of which day a sale belongs to must win, but ordering cannot depend
on a phone clock. `shop.day_cutover_hour` exists for shops that close after midnight.

### D-019 Quantities and money in JSON are integers or decimal strings, never JSON numbers — **Accepted**
*Why:* JSON numbers become IEEE doubles in most clients, which is exactly the float the spec bans.
Money is an integer `*_paise` field; quantity is a string like `"1.500"`.

### D-020 Mumbai region hosting, modular monolith, Postgres-backed queue — **Accepted**
*Why:* DPDP posture and latency. `FOR UPDATE SKIP LOCKED` removes the need for Redis or Celery and
comfortably serves the first few thousand shops. Growth path is vertical, then read replicas for
reporting, then tenant partitioning — none requiring architectural change.

### D-021 Stage 1 WhatsApp status is `SHARED`, never `DELIVERED` — **Accepted**
*Why:* an Android share intent tells us nothing about what happened afterwards. UI copy must read
"भेजने के लिए खोला गया". Claiming delivery we cannot observe would be the "simulate success" the
constraints forbid.

### D-022 Helper corrections, over-limit pending approval, helper dashboard scope — **Accepted**
Three additions to the spec's permission table. Rationale in `PERMISSIONS.md` §3.
*Why these are needed:* helpers have no way to fix their own mistakes; an over-limit credit sale
requires an owner who may be at the wholesaler; and "helpers see the dashboard" overlaps
"revenue is owner-only" in a way that would otherwise be resolved by whoever writes the code first.

---

## Deferred, with the trigger that revives them

| Topic | Revisit when |
|---|---|
| On-device ASR | Milestone 1 reports command-level accuracy and the target device spec is known |
| GST invoicing | The owner chooses it, or a pilot shop requires it (columns already present) |
| iOS and web | After the Android pilot |
| Regional languages | After MVP; strings externalised from the first screen |
| Hardware device | After MVP; the voice and billing engines already sit behind interfaces |
| Tenant partitioning | Beyond a few thousand shops |
| Redis or a separate queue | Only if Postgres `SKIP LOCKED` measurably fails |

# BahiSaathi — Architecture and System Design

Milestone 0 deliverable. Status: **awaiting approval**. No application code has been written.

Companion documents: `DATA_MODEL.md`, `API.md`, `PERMISSIONS.md`, `RISKS.md`, `DECISIONS.md`.

---

## 1. Scope

**In scope for the MVP:** voice assistant, digital khata, simple billing, customer credit and
reminders, inventory, dealer replenishment messages, owner dashboard. Hindi, Hinglish, English.
Android. Offline-capable.

**Explicitly not in scope now:** iOS, web app, GST e-invoicing, regional languages beyond the
three, the dedicated hardware device, multi-shop chains, employee payroll, UPI collection.

**Designed for but not built now:** regional languages (all user-facing strings are externalised
from the first screen), and the calculator-style device (the voice pipeline and the billing
engine sit behind interfaces that a thin client could call).

---

## 2. The one idea that shapes everything

Speech recognition will be wrong often enough that correctness cannot depend on it.

Measured, from Sarvam's published VISTAAR benchmark for Saaras v4: Hindi word error rate
**11.81%**, character error rate 4.42%. That is *clean benchmark audio*. A kirana shop at 6pm is
not that. A six-word command such as *"Ramesh ko dedh kilo chini udhaar"* at roughly 12% WER has
close to even odds of containing at least one wrong word, and shop noise will push it further.

Three consequences run through the whole design:

1. **Read-back before save is the product, not a safety feature.** The confirmation screen is the
   most-used screen in the app and gets the most design attention.
2. **The money path is deterministic.** A grammar and a number parser — pure functions with a
   committed test corpus — do the understanding. The LLM is a fallback that proposes slots as
   *strings*, which code then re-parses and re-resolves. No model ever computes an amount.
3. **Manual entry is first-class, not a fallback.** Every voice flow has a tap equivalent that is
   never more than three taps away, because some days the microphone will simply lose.

If Milestone 1 shows command-level accuracy below roughly 85% even with vocabulary biasing, the
honest answer is to ship manual-first with voice as an accelerator for the three or four most
common commands, and say so plainly rather than forcing the 90% gate.

---

## 3. Context and component boundaries

```
┌───────────────────────── Android device (Flutter) ─────────────────────────┐
│                                                                           │
│  UI  ──  Domain  ──  Policy (generated)  ──  Local store (SQLCipher)      │
│   │        │                                      │                       │
│   │        │                                      └── Outbox              │
│   │        └── Voice: capture → parse → resolve → confirm                 │
│   └── Speaker hint (on-device, optional, advisory)                        │
└──────────────────────────────┬────────────────────────────────────────────┘
                               │  TLS 1.3, pinned, Bearer + device assertion
┌──────────────────────────────▼────────────────────────────────────────────┐
│                     Backend — modular monolith (FastAPI)                  │
│                                                                           │
│   auth │ sync │ ledger │ billing │ inventory │ credit │ messaging │ report │
│                          ─────────────────                                │
│                    money core (integers only, no I/O)                     │
│                                                                           │
│   ports:  AsrPort   SpeakerIdPort   MessagingPort   LlmProposerPort       │
│                             │                                             │
│   worker (same image, separate process) ── Postgres SKIP LOCKED queue     │
└──────────────────────────────┬────────────────────────────────────────────┘
                               │
              PostgreSQL (RLS)  │  object storage (backups)  │  KMS
                               │
        external: Sarvam ASR · WhatsApp Cloud API · SMS/DLT OTP
```

### Module rules

- One Python package per bounded context (`auth`, `ledger`, `billing`, `inventory`, `credit`,
  `messaging`, `reporting`, `sync`, `voice`).
- A module may import `core` (money, quantity, ids, errors) and its own package. Cross-module
  calls go through a service interface in that module's `api.py`. No reaching into another
  module's models or tables. An import-linter rule enforces this in CI, which is what keeps a
  monolith from rotting into a ball of mud and keeps a later extraction cheap.
- `core.money` and `core.quantity` have **no I/O and no framework imports**. They are pure,
  property-tested, and the only place arithmetic on paise or quantities is allowed.
- Every external dependency sits behind a port (`AsrPort`, `SpeakerIdPort`, `MessagingPort`,
  `LlmProposerPort`) with at least two implementations: the real vendor and a deterministic fake
  used in tests. Swapping ASR vendors must touch one adapter and no business code.

---

## 4. Stack — accepted defaults and proposed changes

Accepted as specified: Android first, Flutter, Python FastAPI, PostgreSQL, encrypted SQLite on
device, database-backed job queue, modular monolith, replaceable interfaces for speech, speaker ID
and WhatsApp.

Proposed changes, each with its reason. These are the decisions I need signed off.

| # | Change | Reason |
|---|---|---|
| 1 | **Double-entry ledger** with a small fixed chart of accounts, hidden behind domain services | Milestone 8's gate is "figures reconcile with the ledger". With double-entry that is a one-line assertion (`SUM = 0`, and every report is a projection of the same lines). With ad-hoc entry types it is a pile of bespoke reconciliation code, and partial payments plus reversals are where that code goes wrong. Shop users never see an account name. |
| 2 | **Android system TTS** for read-back, not a cloud voice | Cloud TTS at ₹2.00 per 1,000 characters is roughly ₹144 per shop per month at expected volume — more than the ASR bill. System TTS is free and works offline. Risk: the Hindi voice pack is missing on cheap devices, so detect it, offer the install, and fall back to on-screen read-back plus a tone. |
| 3 | **Push-to-talk, no wake word** | A noisy shop produces constant false triggers; a wake word costs battery and would send unintended audio to a paid API. Holding a large button is also clearer about when the shop is being recorded. |
| 4 | **All ASR and model calls proxied through the backend** | Keeps vendor keys out of the APK as the spec requires, gives one place for per-shop cost tracking and rate limits, and makes a vendor swap invisible to released app versions. |
| 5 | **Speaker ID on-device only, off by default** | Azure AI Speaker Recognition retired on 30 September 2025. An on-device, text-independent engine (the Picovoice Eagle class of product) keeps voice biometric templates off our servers entirely, which is the cleanest DPDP position. It stays advisory. |
| 6 | **Quantities as integer milli-base-units on device, `NUMERIC(18,3)` on server** | SQLite has no decimal type, so a device-side integer is the only exact option; ×1000 conversion is lossless both ways. Base units are gram, millilitre and piece, so ordinary shop quantities (250 g, 500 ml, 12 pieces) are exact integers. |
| 7 | **Deferrable constraint triggers** for cross-row money invariants | Balance and line-sum invariants span rows, so a `CHECK` cannot express them. A deferred trigger enforces them at commit, in the database, where they cannot be bypassed by a new code path. |
| 8 | **Drift + Riverpod** on the device | Drift gives typed SQL and real migrations over SQLCipher; the offline store will be migrated many times and hand-written SQLite migrations are a known source of data loss. |
| 9 | **Hosting in the Mumbai region** | DPDP posture and latency. Also keeps the ASR vendor call in-country. |
| 10 | **Recognise-then-refuse for blocked intents** | "Aaj kitna becha?" must answer "yeh app mein dekhiye, surakshit hai" rather than "samajh nahin aaya". A refusal that explains itself is a feature; a failure to parse teaches the user the product is broken. |

---

## 5. The voice pipeline

```
capture → ASR → speaker hint → parse → resolve → command → policy → risk → confirm → execute
          (net)   (on-device)   (pure)  (local)   (typed)  (gen'd)  (rules)  (UI+TTS)  (txn)
```

**Capture.** Push-to-talk, 16 kHz mono PCM, voice-activity trimmed, hard cap 15 seconds. Audio
is held in memory, sent, and discarded. Nothing is written to disk unless the shop has opted into
retention.

**ASR.** `POST /v1/voice/transcribe` proxies to the vendor and returns transcript, confidence and
alternatives. The shop's own customer names, product names and unit words are sent as biasing
vocabulary where the vendor supports it; where it does not, the same list drives the resolution
stage. This biasing is the single highest-leverage accuracy lever we have, because the hard words
in a kirana command are proper nouns from a list of a few hundred that we already hold.

**Speaker hint.** Optional, off by default, on-device. Produces `{profile_id, score}` recorded on
the command and in the audit log. If it confidently names a *lower-privileged* enrolled profile
than the active session, anything above the read tier requires re-authentication. It can never
grant anything.

**Parse — grammar first.** A pure function from normalised transcript to typed slots:

1. Normalise: Devanagari and Latin to one internal form, digits unified, a correction table for
   recurring ASR confusions built from the Milestone 1 corpus.
2. Numbers and fractions through an exact lexicon, as rationals, then to integer base units:
   `aadha` ½, `pao` ¼, `sava` +¼ (`sava kilo` = 1.25 kg), `dedh` 1.5, `dhai` 2.5,
   `paune` −¼ (`paune do` = 1.75), plus `sau` / `hazaar` / `lakh` compounds
   (`dedh sau` = 150, `do sau pachaas` = 250), and Hindi and English cardinals.
3. Units: kg, gram, litre, ml, packet, dozen, piece, nag, bori, patti — mapped to the product's
   base unit through `product_unit_conversion`. A spoken unit with no conversion for that product
   is an ambiguity, not a guess.
4. Ordered slot patterns per intent.

**Parse — LLM fallback.** Only when the grammar fails. Strict JSON schema, temperature 0, intent
restricted to the allow-list, and it returns slots **as strings**. Code then re-parses every
number through the same lexicon and re-resolves every entity. The model's output is a hypothesis
about *what was said*, never an authority on what it means or what it costs.

**Resolve.** Against the shop's own lists, which are small. Exact → normalised → phonetic
(transliteration to a consonant skeleton, then edit distance; English-only schemes like Soundex
are useless on Devanagari) → ranked candidates. A unique candidate at ≥0.85 is accepted; two or
more above 0.65 asks the disambiguating question using a distinguishing attribute the owner
recognises ("Ramesh kirane wala ya Ramesh driver?"); nothing above threshold offers a pick list
or creating a new record. **Never guess a name, item, quantity, unit or amount.**

**Command.** A typed, validated object from the allow-list in `PERMISSIONS.md`. All money is
computed here, by code, in paise.

**Policy.** The generated engine decides `ALLOW` / `NEEDS_OWNER_APPROVAL` / `DENY(reason)` from
role, channel, and context such as whether the sale stays within the credit limit.

**Risk.** Deterministic rules, no model: amount over the shop's threshold, unknown or
newly-created customer, stock going negative, over credit limit, near-duplicate within 120
seconds, clock skew, low ASR confidence. Risk raises the confirmation tier; it never blocks on its
own.

**Confirm.** Tiers:

| Tier | Requirement | Applies to |
|---|---|---|
| T0 | none | stock and balance lookups |
| T1 | read-back on screen and spoken, one tap | ordinary writes |
| T2 | read-back, tap, PIN | large amounts, high risk, reversal-adjacent |
| T3 | owner approval in the app | over-limit credit, outbound messages |

The read-back screen shows amount largest, each slot individually tappable to correct, and the
source transcript underneath so the shopkeeper can see what was heard. Correction rate is a
tracked metric, because a rising correction rate is the earliest signal that ASR quality has
drifted.

**Execute.** Local database transaction, then outbox enqueue. The user is never made to wait for
the network.

---

## 6. Offline, sync and conflict

The device is the primary writer. The server is the authority on identity, permissions and credit
limits.

**Outbox.** Every local write enqueues an envelope: `{id, type, payload, idempotency_key,
device_id, client_seq, content_hash}`. Delivery is ordered per device, at-least-once, with
exponential backoff.

**Push.** `POST /v1/sync/push` processes each envelope in its own database transaction and returns
a per-envelope result, so one bad envelope cannot block the queue. Results are `ACCEPTED`,
`DUPLICATE`, `REJECTED(reason)` or `NEEDS_APPROVAL`.

**Idempotency.** The client-generated UUIDv7 *is* the primary key, so a replayed sync inserts
nothing — which is exactly Milestone 3's gate. A replay carrying the same id with *different*
content is a `409`, not a silent no-op, and the device surfaces it; silently keeping one of two
divergent versions of a money record is how ledgers quietly go wrong.

**Rejection.** A ledger envelope is never rejected because the business disagrees with it — it is
a fact the shopkeeper recorded. Rejection happens only for authorisation or schema failure, and
the envelope then moves to a visible quarantine list for the owner to resolve. Nothing is ever
silently dropped.

**Pull.** `GET /v1/sync/pull?since_seq=` reads a per-tenant `change_log` ordered by a
`BIGSERIAL`. There is a real subtlety here: sequence values are claimed before commit, so a
transaction holding seq 5 can commit *after* one holding seq 6, and a client that has already
read up to 6 would never see 5. The endpoint therefore serves only up to a safe high-water mark —
the highest contiguous sequence with no older transaction still in flight, plus a few seconds of
lag. This has an explicit regression test with concurrent writers, because it is invisible until
it silently loses an entry.

**What can be created offline:** ledger entries, customers, products, suppliers. A customer
created offline gets the shop's cached `default_credit_limit_paise`.

**What cannot:** users, roles, permissions, credit limit changes, voids, security settings. These
are server-authoritative and the device holds a read-only cached snapshot.

**Credit limits offline are advisory and cannot be strictly enforced.** Two devices can each sell
on credit against the same stale balance and together exceed the limit. The device checks against
the last synced balance; the server re-checks on arrival and, if the limit was breached, accepts
the entry (it happened) and raises a flag for the owner. The alternative — rejecting a sale the
shopkeeper already made and the customer already walked away with — is worse.

**Offline grace.** A device that has not synced for `max_offline_days` (default 14) goes
read-only, then refuses to open. This is how remote revocation works for a device that simply
stays offline.

**Time.** `occurred_at` is device local time, untrusted, kept for display. `recorded_at` is server
time and authoritative for ordering. `business_date` is computed on the device in `Asia/Kolkata`
with a `day_cutover_hour` (default 0, column present because some shops close after midnight) and
the server never rewrites it. Skew beyond 10 minutes flags the entry rather than silently
correcting it.

---

## 7. Identity, permissions and tenant isolation

**Sign-in.** Phone plus SMS OTP. Access token 15 minutes, refresh token bound to the device.

**Device binding.** The device generates a keypair in the Android Keystore (StrongBox where
available) and registers the public key. Refresh requires a signed assertion, so a stolen refresh
token on its own is useless.

**App lock.** Six-digit PIN (Argon2id, verified locally) or biometric. The PIN also unlocks the
SQLCipher key held in the Keystore, so the local database is not readable without it.

**Lost owner phone.** OTP to the registered number, plus either a recovery code issued at setup
(only its hash is stored) or, without that code, a 24-hour delay with notification to every bound
device. The delay exists specifically to make a SIM-swap takeover visible before it completes.

**Permissions.** One declarative source, `policy/permissions.yaml`, generates the Python and Dart
enforcement code. Rules carry action, allowed roles, channel (`VOICE` / `APP` / `BOTH`),
confirmation tier, re-authentication requirement, and conditions. Default deny. Two tests hold the
line: a parity test running identical fixtures through both generated implementations, and a
completeness test asserting every action in the enum has a policy row. Full matrix in
`PERMISSIONS.md`.

**Tenant isolation.** `tenant_id NOT NULL` everywhere; Postgres RLS enabled and `FORCE`d with
policy `tenant_id = current_setting('app.tenant_id')::uuid`; `SET LOCAL app.tenant_id` inside the
request transaction so a pooled connection cannot leak it; composite foreign keys that include
`tenant_id` so a row can never reference another shop's row; the application database role is not
superuser and lacks `BYPASSRLS`. The Milestone 2 gate suite attempts every cross-tenant read,
write, update and delete through both the API and the raw application role, and additionally
enumerates `pg_tables` to assert RLS is enabled on all of them — that last test is the one that
catches the table someone adds in Milestone 7 without a policy.

---

## 8. Security and privacy

**At rest, device.** SQLCipher, 256-bit random key wrapped by a Keystore key that requires user
authentication. The key never leaves the Keystore.

**In transit.** TLS 1.3, certificate pinning with a backup pin and a remote kill-switch, because a
pinning mistake bricks every installed app and there must be a way out.

**At rest, server.** Disk encryption, plus envelope-encrypted columns (KMS-backed data keys) for
`customer.phone`, `app_user.phone` and any voice material. Lookups use an HMAC blind index so an
encrypted phone number is still searchable.

**Voice biometrics.** Templates stay on the device and are never uploaded. The server stores only
the consent record: who consented, when, to which version of the text, and the deletion state.
This keeps the most sensitive category of data out of our infrastructure entirely.

**Audio.** Not retained by default. Opt-in retention carries a stated period, a visible indicator,
and working deletion.

**Audit log.** Append-only, with a per-tenant hash chain (`prev_hash`) so tampering is detectable,
and no UPDATE or DELETE grant for the application role. Records actor, device, speaker hint,
action, channel, policy decision, risk flags and before/after hashes. Retained at least one year,
which DPDP Rule 6 requires and which creates a genuine tension with erasure requests — flagged for
legal review.

**Secrets.** Nothing in the repository or the APK. Backend reads from the platform secret store;
pre-commit secret scanning; the app only ever receives short-lived scoped tokens.

**API hardening.** Authentication on everything except OTP request; authorisation server-side on
every call (never trusted from the client); Pydantic validation at the boundary; per-device and
per-phone rate limits with OTP held tight (5 per hour per phone, 3 per minute per IP).

**Financial writes** are single database transactions that either complete or leave nothing
behind.

**Backups.** Managed point-in-time recovery, plus a daily encrypted logical dump to object storage
in-region with 30-day retention. The restore drill is a script that restores to a scratch database
and runs the reconciliation assertions — monthly, and required to pass in Milestone 9. A backup
that has never been restored is not a backup.

**DPDP.** The Rules were notified on 13 November 2025. Consent Manager registration came into
force at twelve months (November 2026). The operational duties — notice, consent, data principal
rights, security safeguards, breach reporting, children's data — apply at eighteen months, which
is **13 May 2027**, about five and a half months from today. Breach reporting requires informing
affected principals and the Board without delay and a detailed report to the Board within 72
hours. Security-safeguard failure carries a penalty of up to ₹250 crore. The legal review list is
in `RISKS.md`.

---

## 9. WhatsApp

**Stage 1 — share from the owner's phone.** An Android share intent with pre-filled text and a
generated PDF or image. Status is recorded as `SHARED` with `channel = DEVICE_SHARE`. The UI must
say "भेजने के लिए खोला गया", never "भेज दिया", because we genuinely do not know whether it was
sent. No delivery claim is ever made at this stage.

**Stage 2 — WhatsApp Business Platform.** Verified from Meta's current documentation: pricing has
been **per-message since 1 July 2025** and conversation-based pricing is deprecated. Template
categories are Marketing, Utility and Authentication. Utility templates are **free inside an open
24-hour customer service window** (which the customer opens by messaging the business) and charged
outside it. India's marketing rate increased on 1 January 2026. Exact INR rates live in Meta's
rate card and must be read at implementation time — I have not quoted a figure I could not verify.

This matters commercially: a payment reminder goes to a customer who has not messaged the shop, so
reminders are almost always *paid* utility messages, not free ones. Build per-message cost
tracking from the first send.

Stage 2 requires recorded opt-in naming the business, opt-out handling, approved templates,
per-message cost tracking, delivery webhooks, a retry queue, and a duplicate-send guard keyed on
`(party_id, template, business_date)`.

### The sender-number decision — I need your choice

**Option A — one BahiSaathi number sends for every shop.**

- No onboarding work for the shop at all; they do nothing and it works.
- One Meta account, one template set, simplest operations and cost accounting.
- The quality rating is pooled: one shop whose customers mark messages as spam throttles
  deliverability for every shop. This is the serious risk, and it gets worse as you grow.
- Messages arrive from "BahiSaathi", not from the shop the customer knows, so trust and open
  rates suffer, and the shop looks like it outsourced its own customer relationship.
- Customer replies come to us, not the shop, and we then have to route or discard them.

**Option B — each shop sends from its own number (Tech Provider plus Embedded Signup).**

- Messages come from the shop the customer already knows, which is better for trust and response.
- Quality rating is per shop, so one bad actor cannot damage everyone else.
- The shop keeps its number, its identity and its conversation history, which is the defensible
  long-term position.
- Onboarding friction is real: a Meta Business account, number verification, sometimes business
  verification. A kirana owner will need hand-holding through it.
- **The decisive practical problem:** a number moved onto the API can no longer be used in the
  ordinary WhatsApp app. Most owners run their shop *and* their personal chat on that one number,
  so this often means buying a second SIM. Expect this to be the main reason shops decline.
- More per-shop operations: a WABA each, templates each, more support load.

**My recommendation:** build the `MessagingPort` so both work, ship Stage 1 to everyone, and offer
Option B only to shops that want it and have a spare number. Option A is tempting for speed but
the pooled quality rating is a risk that grows with every shop you add, and it is very hard to
unwind later. Your call.

---

## 10. Reporting, dashboard and profit

Every figure is a projection over `ledger_line`, so reconciliation is structural rather than
reimplemented per report.

- Sales = credits to `SALES`. Expenses = debits to `EXPENSE`. Outstanding = sum of `AR` by party.
- Profit = `SALES − COGS`, over lines where cost basis is known.
- **Coverage** is reported alongside profit: the share of sales value whose cost was known. Where
  cost is missing, profit is stated as unavailable for those items with the coverage percentage
  shown, never silently treated as zero cost. A shop that has not uploaded opening stock will see
  low coverage early, and the dashboard says so in plain Hindi.
- Owner-only, behind a PIN or biometric re-check, with a short re-authentication window
  (5 minutes) so the owner is not re-entering a PIN all afternoon.
- Not reachable by voice at all, by design.

---

## 11. Deployment, operations and cost

**Topology.** One FastAPI image run as two processes (API and worker), managed PostgreSQL, object
storage for backups, KMS — all in the Mumbai region. The queue is a Postgres table with
`FOR UPDATE SKIP LOCKED`. No Redis, no Celery, no Kubernetes. This comfortably serves the first
few thousand shops; the growth path is vertical scaling, then read replicas for reporting, then
tenant partitioning — none of which require architectural change.

**Observability.** Structured JSON logs with `tenant_id`, `device_id` and `request_id` and
**no PII in log bodies**; error tracking; and product metrics that matter more than CPU graphs:
ASR command-level accuracy, read-back correction rate, confirmation abandonment, sync lag,
outbox depth, quarantine count, ASR spend per shop.

**Cost per shop per month**, at an assumed 40 voice commands a day of about 8 seconds:

| Item | Basis | Estimate |
|---|---|---|
| ASR | 160 min at ₹0.49/min (Sarvam pay-as-you-go, verified) | **₹78** |
| TTS | Android system TTS instead of ₹2.00/1,000 chars | **₹0** (avoids ≈₹144) |
| SMS OTP | ~2 per shop per month, plus DLT registration | **under ₹1** |
| WhatsApp Stage 2 | paid utility messages; INR rate to confirm from Meta's rate card | not yet quantified |
| Infrastructure | one VM plus managed Postgres, shared | **₹3,000–6,000 total**, first few hundred shops |

ASR dominates variable cost at roughly ₹78 per shop per month, which sets a floor under any
pricing you choose and is the strongest argument for on-device recognition later. Sarvam's ₹100 of
free credit covers trials only. Levers if this needs to come down: shorter capture cap, on-device
recognition for the top few commands once Milestone 1 reports, and skipping ASR entirely for
repeat commands.

---

## 12. Testing strategy

| Layer | Approach |
|---|---|
| Money and quantity | Property-based tests (Hypothesis): rounding, partial payments, returns, reversals, associativity, no-float assertions |
| Ledger | Every transaction type asserts `SUM(ledger_line) = 0`; reversal restores every balance exactly |
| Tenant isolation | Cross-tenant attempts through API and raw DB role; plus enumeration of all tables asserting RLS is on |
| Policy | Server/device parity on a shared fixture table; completeness over the action enum; a denial test for every forbidden role-action and every blocked voice intent |
| Sync | Replay, divergent-content 409, concurrent writers against the pull high-water mark, restart durability |
| Voice | Golden corpus of ≥300 transcript→command cases for the parser (pure, fast, deterministic); separate audio corpus for end-to-end accuracy measured at **command level**, not WER |
| Integration | Testcontainers Postgres, real migrations, no mocked database |
| App | Flutter widget plus integration tests; offline-restart test; read-back-cannot-be-bypassed test |
| Restore | Scripted restore to a scratch database followed by reconciliation assertions |

The Milestone 4 gate ("at least 90% of test commands fully correct") needs its measurement
protocol agreed *before* Milestone 1 runs, or the number will not mean anything: command-level
exact match on all slots, on held-out audio, from speakers not used for tuning, at realistic shop
noise. I will propose that protocol with the Milestone 1 plan.

---

## 13. Milestone sequencing notes

Two ordering problems in the plan, and how the design absorbs them.

**Voice credit sale (M4) lands before itemised billing (M6).** A sale therefore has a total from
the start and *optional* lines, with an invariant that lines, when present, sum to the total. M4
records amount-level sales; M6 adds lines, the inventory UI, CSV opening stock and alerts. No
schema rewrite and no change of meaning.

**Roles arrive in M5 but the ledger starts in M3.** `actor_user_id`, `actor_device_id` and
`approved_by_user_id` exist from the first migration. M3 writes the owner into them; M5 only adds
the roles that fill them differently. Retrofitting attribution onto an append-only ledger is not
possible, so it goes in from the beginning.

The `txn`, `ledger_line` and `stock_movement` tables are all created in the M3 migration even
though inventory is an M6 deliverable, so that stock history has no gap and M6 ships UI rather
than a backfill.

---

## 14. What I need from you

Blocking decisions are listed with full context at the end of `RISKS.md`. The one that most
changes this architecture is the **device model** — whether helpers use their own phones or share
one shop phone — because it determines the authentication model, the sync topology and how
offline permissions are cached.

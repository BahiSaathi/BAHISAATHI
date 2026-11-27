# BahiSaathi: Build Specification

## Role

Act as the technical lead for BahiSaathi, combining the judgement of a CTO, senior product manager, staff software engineer and AI architect who have shipped production mobile products. Prefer practical innovation, reliability, simplicity and real shop-floor usability over clever or complex design.

## Task

Build BahiSaathi, a voice-first business assistant for India's small kirana shops and neighbourhood retailers, one milestone at a time. It connects accounting, billing, customer credit, inventory and dealer communication in one product. Hindi, Hinglish and English come first, regional languages later.

**In your first session do Milestone 0 only. Write no application code. Present the plan and wait for my approval.**

## Context

### Users and roles
- One **Owner** and up to two **Helpers** per shop (three voice profiles in total).
- Assume shop users have limited time, may read little English, and work in a noisy room with unreliable internet.

### Modules
1. **Voice Assistant:** turns shop commands into structured business actions.
2. **Digital Khata:** sales, purchases, expenses, customer credit and supplier accounts.
3. **Smart Billing:** itemised bills, correct totals, sharing through WhatsApp.
4. **Payment Reminders:** credit due dates and consent-based WhatsApp reminders.
5. **Inventory:** opening stock upload (CSV and manual), stock updates from sales and purchases, low-stock alerts.
6. **Dealer Management:** product-to-supplier links and replenishment messages at set thresholds.
7. **Dashboard:** sales, expenses, outstanding payments and stock. Show profit only where cost data is sufficient.

### Voice pipeline
Speech recognition → speaker identification → intent classification → permission check → risk assessment → confirmation → execution

- The language model or classifier may only **propose** a typed command from an allow-list. It never writes to the database, generates SQL or calculates money. Validated application code does that.
- Reject anything outside approved shop operations (music, jokes, general chat) with a short spoken and on-screen reply.
- **Speaker identification is not authentication.** It records who probably spoke and may reduce permissions, but never grants them. Permissions come from the authenticated app session and device. If the speaker is unknown, uncertain or does not match, require an app unlock or refuse.
- Speaker identification must be optional. If testing shows it is unreliable, fall back to tapping a profile plus PIN. Azure AI Speaker Recognition was retired in September 2025, so verify that any option you propose is currently available.
- If a name, item, quantity, unit or amount is ambiguous (two customers called Ramesh), ask. Never guess.
- Handle spoken quantities such as aadha, pao, sava, dedh, dhai and paune, Hindi and English numbers, and units such as kg, g, litre, packet and dozen.
- Read every proposed entry back in speech and on screen before saving.

### Default permissions (enforce on the server, and on the device when offline)

| Action | Helper | Owner | Confirmation |
|---|---|---|---|
| Check stock or one customer's balance | Yes | Yes | None |
| Create bill, record sale or payment received | Yes | Yes | Read-back and tap |
| Credit sale within the customer's limit | Yes | Yes | Read-back and tap |
| Credit sale above the limit | No | Yes | Owner approval in app |
| Record purchase or stock received | Yes | Yes | Read-back and tap |
| Record expense | No | Yes | Read-back and tap |
| Send customer reminder or dealer order | Draft only | Yes | Owner approval in app |

**Owner's authenticated mobile app only, with PIN or biometric re-check, and no voice command at all:**
- View total revenue and profit reports (including "how much did we sell today?")
- Void or reverse saved transactions ("delete" in the interface)
- Change customer credit limits
- Add or remove an authorised user
- Change security settings

### Money and data rules
- Store money as integer paise. Store quantities as fixed-precision decimals with explicit units. Never use floating point for either.
- The ledger is append-only. A correction or deletion is a linked reversing entry with an audit record.
- Every command carries a unique idempotency key, so retries never create duplicates. Warn about near-identical entries made close together.
- Stock is calculated from stock movements. Allow a sale that makes stock negative, but flag it.
- Profit uses weighted average cost. If cost is missing, say profit is unavailable for those items and show how much of sales the figure covers.
- Isolate every shop's data (tenant ID on every record plus database-level enforcement) and prove it with automated tests.

### Security and privacy
- Encrypt data on the device, in transit and on the server. Include phone-based sign-in with app PIN or biometric, device binding, session expiry and remote revocation, append-only audit logs, backups with a tested restore, and recovery for a lost owner phone.
- Secure every API: authentication, server-side authorisation, input validation and rate limits. Keep API credentials out of the repository and the app package.
- Financial writes are database transactions that succeed or fail completely.
- Do not keep raw audio by default. Keeping any for improvement needs opt-in, a stated retention period and deletion.
- Get explicit consent from each person before creating a voice profile. Store it encrypted and let it be deleted.
- Design for India's DPDP Act and 2025 Rules, whose main notice, consent, security and breach duties apply from 13 May 2027. List points that need legal review.

### WhatsApp
- Stage 1: the owner shares bills, reminders and orders from their phone through a share link. Mark these "shared", never "delivered".
- Stage 2: official WhatsApp Business Platform, using current official documentation: recorded opt-in naming the business, opt-out, approved templates, per-message cost tracking, delivery webhooks, a retry queue and no duplicate sends.
- Before Stage 2, explain the trade-off between one BahiSaathi sender number and each shop's own number (Tech Provider and Embedded Signup), and ask me to choose.

### Offline behaviour
- Entries are written to the encrypted local database first and synced through an outbox.
- Manual entry, billing, balance and stock lookup must work offline. Voice works offline only if testing proves on-device recognition is good enough; otherwise say so and offer manual entry.
- Ledger entries merge by ID. Users, permissions and credit limits are controlled by the server.

### Architecture defaults
Android first. A modular monolith with clear boundaries between mobile app, backend, database, AI services and integrations. Suggested stack: Flutter, Python FastAPI, PostgreSQL, encrypted SQLite on the device, a database-backed job queue. Put speech recognition, speaker identification and WhatsApp behind replaceable interfaces. Propose changes in Milestone 0 with reasons. Design so it can grow to thousands of shops, without microservices or extra infrastructure now.

### Open decisions (ask me when the milestone needs them)
- GST invoices or simple bills first? Default: simple bills. E-invoicing is out of scope.
- Are the helper permissions above right?
- Which paid speech and messaging services and what monthly budget?
- Voice data retention period.

## Format

### Milestones
Each milestone is a working slice with its own mobile screens and its own functional, integration, security and edge-case tests.

| # | Milestone | Done when |
|---|---|---|
| 0 | Inspect the repository (it may be empty). Identify what is missing; plan architecture, data model, API contracts, permissions, risks | I approve the plan |
| 1 | Voice feasibility test using recordings I provide: Hindi, Hinglish, English, several speakers, shop noise | Report compares options on accuracy, speed, cost and offline use |
| 2 | App, backend, database, owner sign-in, device binding, shop isolation | One shop cannot read or change another's data in tests |
| 3 | Khata with manual entry, offline writes and sync, audit log | Replayed sync creates one entry; offline entries survive restart |
| 4 | Voice for credit sale, payment received and balance check | At least 90% of test commands fully correct; nothing saved without confirmation |
| 5 | Owner controls, helpers, roles, voice profiles, remaining khata voice commands | Every forbidden role and voice action is refused in tests |
| 6 | Billing and inventory | Totals correct to the paisa; stock matches movements |
| 7 | Reminders, dealers, WhatsApp Stage 1 then Stage 2 | No send without consent and approval; failures shown as failures |
| 8 | Dashboard and profit | Figures reconcile with the ledger |
| 9 | Security review, restore drill, load test, deployment guide, demo, pilot with real shops | Results reported, open risks listed |

The working software MVP comes first. Later: regional languages, then a calculator-like device with microphone, display and thermal bill printer. Keep interfaces clean enough to support it, but build nothing for it now.

### How to work
- Create a short `CLAUDE.md` (non-negotiable rules, build and test commands), `docs/DECISIONS.md` and `docs/PROGRESS.md`. Keep them current so a new session can continue.
- Plan each milestone and wait for approval before coding.
- Use tokens efficiently. Inspect existing code before asking questions. Do not rewrite working modules, repeat these requirements or write unnecessary documents.
- Ask me before decisions that affect money, permissions, personal data, paid services or anything hard to reverse, and when blocked. Otherwise choose, and record why.
- End each milestone with a short report: what works, tests run with actual results, what does not work, and what you need from me.

## Constraints
- Every delivered feature works end to end. No dummy buttons, fake integrations or hard-coded business results.
- Test doubles are allowed only inside automated tests. If credentials, recordings or accounts are missing, say so and stop that part. Never simulate success.
- Do not mark a milestone done until its tests have been run and pass.
- Validate all financial calculations, including rounding, partial payments, returns and reversals.
- Speech errors must fail safely: ask again or offer manual entry.
- Use official documentation for integrations and follow WhatsApp business messaging policies.
- Do not use real customer data in development.

**Final objective:** a reliable, secure and genuinely useful assistant that makes running a kirana shop as simple as speaking.

# BahiSaathi — Risks, Verified Facts, Legal Review and Open Decisions

Status: Milestone 0. Risks ranked by expected damage to the project, not by likelihood alone.

---

## 1. Risk register

### R1 — Hindi speech recognition is not accurate enough in a real shop. **Highest**

Sarvam's published VISTAAR benchmark for Saaras v4 gives Hindi **WER 11.81%**, CER 4.42%. That is
clean benchmark audio. A kirana shop has a ceiling fan, a television, traffic, other customers, and
a speaker who is mid-task and talking fast.

Why it matters: *"Ramesh ko dedh kilo chini udhaar"* is six words. At roughly 12% WER the odds of
at least one wrong word approach even, and the wrong word is often the one that matters — the name
or the quantity. Milestone 4's gate is **90% of test commands fully correct**, which is a
command-level exact-match bar, far stricter than WER. There is a real chance it cannot be met with
a general-purpose cloud model alone.

Mitigations, in order of leverage:
1. **Biasing with the shop's own vocabulary.** The hard tokens are proper nouns from a list of a
   few hundred we already hold. This is the single biggest lever.
2. **Grammar-first parsing** with a constrained slot structure, LLM only as fallback.
3. **Read-back before save**, which makes every error safe, though it costs time.
4. **One-tap slot correction**, so a wrong name costs one tap rather than a re-speak.
5. **Manual entry as a first-class path**, never more than three taps away.

Decision point: Milestone 1 must report **command-level** accuracy with and without biasing, per
speaker, at realistic noise. If the biased figure lands below roughly 85%, the honest move is to
ship manual-first with voice accelerating the three or four most frequent commands, and to say so
rather than quietly loosening the gate.

### R2 — Speaker identification is unreliable, and Azure's option is gone

Azure AI Speaker Recognition retired on **30 September 2025**. Remaining options are on-device
engines (the Picovoice Eagle class — text-independent, language-agnostic, Android-capable),
open-source toolkits (pyannote, SpeechBrain — Linux/macOS, so server-side), Amazon Connect Voice
ID (tied to Connect) and Google Cloud SpeakerID (tied to paying Dialogflow CX customers). Short,
noisy, three-speaker utterances are the hardest case for any of them.

Mitigation: ship **tap a profile plus PIN** as the primary mechanism in Milestone 5. Speaker ID is
an opt-in experiment behind `SpeakerIdPort`, off by default, advisory only, on-device so no
biometric data reaches our servers. The spec already requires that it can never grant permission,
so an unreliable hint degrades the experience rather than the security.

### R3 — WhatsApp Stage 2 onboarding, and the number-migration dealbreaker

A number moved onto the WhatsApp Business Platform can no longer be used in the ordinary WhatsApp
app. Most kirana owners run the shop and their personal chat on one number. Expect this to be the
main reason shops decline Option B, and expect it to surface *after* they have agreed in
principle.

Also: pricing is per-message since 1 July 2025. Utility templates are free only inside an open
24-hour customer service window, which the *customer* opens. A payment reminder goes to someone
who has not messaged, so reminders are nearly always paid. Build per-message cost tracking from
the first send and do not model reminders as free.

Mitigation: Stage 1 for everyone; Option B offered only to shops that want it and have a spare
number; `MessagingPort` keeps both viable.

### R4 — Confirmation fatigue turns read-back into blind tapping

The safety of the whole design rests on the shopkeeper actually reading the read-back. Tap it
forty times a day and it becomes muscle memory.

Mitigation: one tap only at T1 and never a second; amount rendered largest; the source transcript
shown beneath so a mis-hearing is visible at a glance; **track the correction rate as a product
metric** — if it falls toward zero while ASR confidence is mediocre, users have stopped reading,
and that is a design failure to act on, not a success.

### R5 — Scope against capacity

Ten milestones, each a working slice with its own functional, integration, security and edge-case
tests, ending in a real pilot. Milestones 2, 3 and 6 are each substantial on their own.

Mitigation: milestones stay strictly sequential with approval gates; the tables that later
milestones need are created early (one migration, no churn); anything not in §1 of
`ARCHITECTURE.md` is explicitly out.

### R6 — Legal exposure under DPDP

Notified 13 November 2025. Consent Manager registration in force at twelve months (November 2026).
The operational duties — notice, consent, data principal rights, security safeguards, breach
reporting, children's data — apply at eighteen months: **13 May 2027**, roughly five and a half
months from today. Breach handling requires notifying affected principals and the Board without
delay plus a detailed report to the Board within **72 hours**. Security-safeguard failure carries a
penalty of up to **₹250 crore**. Rule 6 requires logs to be retained for at least one year.

The structural complication: the shop is the data fiduciary for its own customers' data, and
BahiSaathi is most likely a processor for that, while simultaneously being a fiduciary for the shop
users' own data. Those two roles carry different duties and the product has to serve both. See §3.

### R7 — Negative stock and unknown cost make early profit figures thin

A shop that has not uploaded opening stock will sell items with no cost basis, so profit coverage
starts low. This is correct behaviour, not a bug, but it will read as the app being broken unless
the dashboard says plainly, in Hindi, how much of sales the profit figure covers and what to do
about it.

### R8 — Cheap Android reality

Low RAM, Android 8-10, and aggressive vendor battery managers (Xiaomi, Oppo, Vivo) that kill
background work — which is exactly where the sync outbox lives. Also missing Hindi TTS voice packs.

Mitigation: sync on app foreground and on network availability rather than depending on a
long-lived background service; WorkManager with realistic expectations; detect a missing TTS voice
and offer the install with an on-screen fallback; set a minimum Android version only after the
target device list is known. **I need the target device spec** — minimum Android version and RAM —
and it also determines whether on-device ASR is realistic at all.

### R9 — Cost per shop sets a pricing floor

ASR at ₹0.49/min works out to roughly **₹78 per shop per month** at 40 commands a day of about 8
seconds. Cloud TTS would have added about ₹144, which is why read-back uses the free system voice.
So variable cost is dominated by speech and lands near ₹80 per shop per month before WhatsApp.

Mitigation: shorter capture cap, on-device recognition for the top few commands once Milestone 1
reports, skipping ASR for repeat commands. Worth knowing now because it bounds whatever price you
intend to charge.

### R10 — Sync edge cases that are invisible until they lose data

Two specifically: the pull high-water mark (sequence values are claimed before commit, so a naive
cursor silently skips entries), and divergent replay (same id, different content). Both have
explicit regression tests with concurrent writers, because neither produces a visible error when
it goes wrong — just a missing entry in someone's khata.

---

## 2. Verified facts and sources

Checked on 27 November 2026. My training data ends in May 2026, so everything below was looked up
rather than recalled.

| Fact | Value | Source |
|---|---|---|
| Azure AI Speaker Recognition retirement | 30 September 2025 | [Picovoice](https://picovoice.ai/blog/microsoft-azure-ai-speaker-recognition-alternatives/) |
| Speaker ID alternatives | Picovoice Eagle (on-device, Android, text-independent), pyannote, SpeechBrain, Amazon Connect Voice ID, Google Cloud SpeakerID | [Picovoice](https://picovoice.ai/blog/microsoft-azure-ai-speaker-recognition-alternatives/) |
| Sarvam STT price | ₹0.49/min pay-as-you-go, billed per second; ₹100 free credit | [Sarvam pricing](https://docs.sarvam.ai/api/getting-started/pricing.md) |
| Sarvam TTS price | Bulbul v4 Flash ₹2.00 per 1,000 characters | [Sarvam pricing](https://docs.sarvam.ai/api/getting-started/pricing.md) |
| Current Sarvam STT model | Saaras v4 with `mode="transcribe"`; Saarika v2.5 deprecated | [Saarika docs](https://docs.sarvam.ai/api/getting-started/models/saarika.md) |
| Hindi accuracy | WER 11.81%, CER 4.42% (VISTAAR benchmark); 11 languages; handles mid-sentence language switching; 30s realtime cap, 2h batch; 8kHz telephony-optimised | [Saarika docs](https://docs.sarvam.ai/api/getting-started/models/saarika.md) |
| WhatsApp pricing model | Per-message since 1 July 2025; conversation-based pricing deprecated | [Meta pricing](https://developers.facebook.com/documentation/business-messaging/whatsapp/pricing) |
| WhatsApp categories | Marketing, Utility, Authentication; utility free inside an open 24-hour customer service window, charged outside | [Meta pricing](https://developers.facebook.com/documentation/business-messaging/whatsapp/pricing) |
| India WhatsApp rate change | Marketing rate increased 1 January 2026; authentication-international increased 1 April 2026 | [Meta pricing](https://developers.facebook.com/documentation/business-messaging/whatsapp/pricing) |
| DPDP Rules notified | 13 November 2025 | [Taxmann analysis](https://www.taxmann.com/post/blog/analysis-indias-dpdp-act-and-rules/) |
| DPDP operational duties | 18 months from notification → 13 May 2027: notice, consent, principal rights, security, breach reporting, children's data | [Taxmann analysis](https://www.taxmann.com/post/blog/analysis-indias-dpdp-act-and-rules/) |
| DPDP breach duties | Notify principals and Board without delay; detailed Board report within 72 hours | [Taxmann analysis](https://www.taxmann.com/post/blog/analysis-indias-dpdp-act-and-rules/) |
| DPDP security safeguards | Encryption/masking/tokenisation, access control, logging and monitoring, backups, processor contract terms; logs retained ≥1 year; penalty up to ₹250 crore | [Taxmann analysis](https://www.taxmann.com/post/blog/analysis-indias-dpdp-act-and-rules/) |
| Consent Manager registration | In force at 12 months → November 2026; requires Indian incorporation and ₹2 crore net worth | [Taxmann analysis](https://www.taxmann.com/post/blog/analysis-indias-dpdp-act-and-rules/) |

**Not yet verified, and needed before the milestones that depend on them:**

- India's exact INR rate card figures for utility and marketing templates — needed before
  Stage 2, and the reason the WhatsApp line in the cost model has no number.
- Picovoice Eagle's licensing and pricing (their page directs to sales).
- SMS OTP provider rates and the current DLT registration process.
- Managed Postgres and compute pricing in the Mumbai region.
- Whether Sarvam offers per-request vocabulary biasing, which is the main accuracy lever in R1.

I have not quoted a figure I could not verify. Where a number is missing above, it is missing on
purpose.

---

## 3. Points needing legal review

Not legal advice. This is the list a lawyer should be given.

1. **Our role per data category.** Processor for shop customers' data, fiduciary for shop users'
   data — confirm, and confirm what each implies for notice and consent.
2. **Notice and consent to the shop's own customers.** The shop enters its customers' names and
   phone numbers. Who gives that notice, and what must our product do to enable it?
3. **Voice biometric templates.** Lawful basis, whether they are sensitive, retention, deletion.
   Our design keeps them on the device only — confirm this is the right posture.
4. **Cloud ASR as a sub-processor,** including whether any processing or storage occurs outside
   India and what that triggers.
5. **WhatsApp opt-in wording** naming the business, opt-out handling, and record-keeping
   sufficient to evidence consent.
6. **Breach runbook** against the 72-hour Board report and the "without delay" principal
   notification.
7. **Children's data.** Unlikely in this product; confirm the age-gate position and whether any
   is needed.
8. **Audit log retention of at least one year against erasure requests.** Our proposal is to erase
   or anonymise business records while retaining the audit chain with identifiers tokenised —
   needs sign-off.
9. **Grievance officer** designation and contact publication.
10. **Consent Manager registration** — whether it applies to us at all, given it came into force
    in November 2026.
11. **Shop-facing terms**: who owns the shop's data, what happens on cancellation, export rights.
12. **Transaction records and tax retention** rules, which may conflict with deletion requests.

---

## 4. Open decisions — I need your answers

The first is architectural and blocks Milestone 2. The rest I have defaults for and will proceed
on if you say "go with defaults".

**D1 — Device model. Blocking, no default.**
Do helpers use their own phones, each bound as its own device, or does the shop share one phone
with profile-tap plus PIN? This determines the authentication model, the sync topology, how
offline permissions are cached, and bill-number prefixing. I cannot pick for you — it depends on
whether these shops will actually have three smartphones.

**D2 — Monthly budget for paid services.**
ASR is about ₹78 per shop per month at 40 commands a day. SMS is negligible. WhatsApp Stage 2 is
unquantified until I have the INR rate card. What ceiling should I design to, per shop?

**D3 — GST invoices or simple bills first?**
*Default: simple bills*, with `hsn_code` and `tax_rate_bps` columns present from the first
migration so GST needs no migration later. E-invoicing out of scope.

**D4 — Helper permissions.**
Does the matrix in `PERMISSIONS.md` stand, including my three additions: correction requests for
helpers, a pending-approval path for over-limit credit sales, and helpers seeing stock plus their
own shift only?

**D5 — Voice data retention.**
*Default: no raw audio retained at all.* Opt-in retention capped at 30 days, with a visible
indicator and working deletion. Confirm, or set a different period.

**D6 — WhatsApp sender number.**
Option A (one BahiSaathi number) or Option B (each shop's own number, Tech Provider plus Embedded
Signup)? Full trade-off in `ARCHITECTURE.md` §9. *My recommendation: build for both, ship Stage 1
to everyone, offer Option B to shops with a spare number.* The pooled quality rating in Option A
is a risk that grows with every shop and is hard to unwind.

**D7 — Payment allocation.**
*Default: FIFO against the oldest open credit sale,* remainder on account, with explicit
allocation rows so reversals stay correct.

**D8 — Speaker identification.**
*Default: ship Milestone 5 with profile-tap plus PIN; speaker ID off by default as an opt-in
experiment.* Confirm.

**D9 — Target device specification.**
Minimum Android version and RAM. Needed to set the floor for the app and to judge whether
on-device ASR is worth testing in Milestone 1.

**D10 — Voice recordings for Milestone 1.**
The spec says you provide them. I need: Hindi, Hinglish and English; at least three speakers
including at least one woman; real shop noise; the commands in the Milestone 4 scope; and recorded
consent from each speaker. Roughly 100–150 utterances would make the accuracy numbers meaningful.
Milestone 1 cannot start without these, and I will not simulate them.

---

## 5. Long-lead items worth starting now

These have external waiting periods and will become the critical path if they start late.

| Item | Why now |
|---|---|
| Voice recordings (D10) | Milestone 1 is blocked without them |
| Meta Business verification | Days to weeks, needed before Stage 2 |
| SMS OTP provider and DLT registration | Needed for Milestone 2 sign-in |
| Pilot shop recruitment | Milestone 9 needs real shops that have agreed in advance |
| Play Console account | Needed for distribution and for testing on real devices |
| Legal review slot | 13 May 2027 is about five and a half months away |
| Spare SIM question for pilot shops | Decides whether Option B is viable at all |

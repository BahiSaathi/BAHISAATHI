# BahiSaathi — API Contracts

Status: **proposed, awaiting approval**. Base path `/v1`.

---

## Conventions

- **Auth:** `Authorization: Bearer <access_token>` on everything except OTP request and verify.
- **Device proof:** `X-Device-Assertion` — a signature over `(method, path, body_hash, timestamp,
  nonce)` by the Keystore key registered for the device. Required on refresh and on every mutating
  endpoint. A stolen bearer token alone cannot write.
- **Idempotency:** `Idempotency-Key: <uuid>` required on every mutating request. Same key, same
  content hash returns the stored result. Same key, different content returns `409`.
- **Tenant:** never from the client. Derived from the token and applied as
  `SET LOCAL app.tenant_id` inside the request transaction.
- **Money** in JSON is an integer field named `*_paise`. **Quantity** is a decimal *string* named
  `*_base` (e.g. `"1.500"`) — never a JSON number, because JSON numbers become IEEE doubles in
  most clients and that is precisely the float we have banned.
- **Errors:** `{"error": {"code", "message_en", "message_hi", "details"}}`. The Hindi string is
  required, not optional — a Hindi-first app whose errors are English is not Hindi-first.
- **Versioning:** additive changes only within `/v1`. `bootstrap` returns `policy_version` and
  `min_app_version` so an outdated app can be forced to upgrade before it writes.

---

## Authentication

```
POST /v1/auth/otp/request      {phone}
  → {request_id, expires_in_s, retry_after_s}
  Rate limit: 5/hour/phone, 3/min/IP. Response is identical whether or not the
  phone is registered, so the endpoint cannot be used to enumerate users.

POST /v1/auth/otp/verify       {request_id, code, device_public_key, device_info}
  → {access_token, refresh_token, user:{id,role,display_name}, shop:{...},
     device:{id, seq_prefix}}
  Five wrong codes invalidate the request_id.

POST /v1/auth/refresh          {refresh_token}  + X-Device-Assertion
  → {access_token, expires_in_s}

POST /v1/auth/pin/set          {pin}            owner or helper, reauth
POST /v1/auth/devices/{id}/revoke                owner, T2 + reauth
GET  /v1/auth/devices          → [{id, model, last_sync_at, revoked_at}]

POST /v1/auth/recovery/start    {phone}
  → {mode: "RECOVERY_CODE" | "DELAYED", available_at?}
POST /v1/auth/recovery/complete {request_id, code, recovery_code?}
  Without the recovery code: 24-hour delay and every bound device is notified.
  The delay exists so a SIM-swap takeover is visible before it completes.
```

---

## Bootstrap and sync

```
GET /v1/bootstrap
  → {shop, users[], customers[], products[], suppliers[], unit_conversions[],
     settings, policy_version, schema_version, min_app_version, server_seq}
  Full snapshot for a fresh or re-installed device. server_seq is the pull starting point.
```

```
POST /v1/sync/push
{
  "device_id": "...",
  "envelopes": [
    {
      "id": "0192f...",              // UUIDv7, becomes the txn primary key
      "idempotency_key": "...",
      "client_seq": 412,
      "type": "SALE_CREDIT",
      "content_hash": "base64...",
      "payload": {
        "customer_id": "...",
        "total_paise": 15000,
        "settlement": "CREDIT",
        "occurred_at": "2026-11-27T14:02:11+05:30",
        "business_date": "2026-11-27",
        "source": "VOICE",
        "speaker_hint": {"user_id": "...", "score": 0.71},
        "lines": [
          {"product_id":"...", "description":"chini",
           "qty_base":"1.500", "spoken_unit":"kg",
           "unit_price_paise":4000, "line_total_paise":6000}
        ]
      }
    }
  ]
}
→ 200
{
  "results": [
    {"id":"0192f...", "status":"ACCEPTED",
     "server_seq":88213, "txn_id":"0192f...",
     "flags":["CREDIT_LIMIT_BREACHED"]}
  ],
  "server_seq": 88213
}
```

Each envelope is processed in its own transaction, so one failure never blocks the queue.
Per-envelope `status`:

| Status | Meaning | Device behaviour |
|---|---|---|
| `ACCEPTED` | posted | remove from outbox |
| `DUPLICATE` | already present, same content | remove from outbox |
| `CONFLICT` | same key, different content | quarantine, show the owner both versions |
| `NEEDS_APPROVAL` | policy requires owner approval | move to pending, show status |
| `REJECTED` | authorisation or schema failure only | quarantine with reason, **never delete** |

A ledger envelope is never rejected because the business disagrees with it. It is a fact the
shopkeeper recorded. `flags` is how the server disagrees without discarding.

```
GET /v1/sync/pull?since_seq=88100&limit=500
  → {changes:[{server_seq, entity_type, entity_id, op, payload}],
     next_seq, has_more, safe_high_water_mark}

  Serves only up to safe_high_water_mark: the highest contiguous server_seq with no
  older transaction still in flight. BIGSERIAL values are claimed before commit, so a
  transaction holding seq 5 can commit after one holding seq 6; a naive cursor at 6
  would never see 5. This is tested with concurrent writers.
```

---

## Voice

```
POST /v1/voice/transcribe        multipart: audio (16kHz mono PCM/WAV, ≤15s)
                                 + language_hint, vocabulary_version
  → {transcript, confidence, alternatives[], duration_ms, vendor, request_id}
  The vendor key stays server-side. Audio is discarded unless the shop opted into
  retention; the response says which happened.

POST /v1/voice/propose           {transcript, confidence, context:{recent_customers[]}}
  → {
      "intent": "SALE_CREDIT",
      "confidence": 0.88,
      "slots": {"customer":"ramesh", "qty":"dedh kilo", "item":"chini"},
      "resolved": {
        "customer_id": "...",
        "qty_base": "1.500",
        "product_id": "...",
        "total_paise": 6000
      },
      "ambiguities": [
        {"slot":"customer", "candidates":[
           {"id":"...", "label":"Ramesh kirane wala", "score":0.74},
           {"id":"...", "label":"Ramesh driver", "score":0.71}]}
      ],
      "parser": "GRAMMAR",            // or LLM_FALLBACK
      "policy": {"decision":"ALLOW", "confirmation":"T1"},
      "risk_flags": ["NEW_CUSTOMER"]
    }
  Proposal only. Nothing is written. Every amount in `resolved` was computed by code,
  never by the model. When `ambiguities` is non-empty the device must ask before saving.

GET  /v1/voice/vocabulary?version=   → biasing vocabulary for the shop (names, products, units)
POST /v1/voice/profiles              owner, T2 + reauth + consent_id
DELETE /v1/voice/profiles/{user_id}  owner; deletes the on-device template and the consent record
```

---

## Reads

```
GET /v1/customers/{id}/balance
  → {balance_paise, credit_limit_paise, open_sales[], as_of_server_seq, stale: bool}
GET /v1/customers/{id}/statement?from=&to=
GET /v1/products/{id}/stock
  → {qty_base, low_stock_qty, is_negative, as_of_server_seq}
GET /v1/products/low-stock
```

## Writes beyond sync

```
POST   /v1/approvals/{id}/approve        owner, T2 + reauth → {resulting_txn_id}
POST   /v1/approvals/{id}/reject         owner, T2 + reauth
GET    /v1/approvals?status=PENDING
POST   /v1/txns/{id}/reverse             owner, T2 + reauth {reason} → {reversal_txn_id}
PATCH  /v1/customers/{id}/credit-limit   owner, T2 + reauth {credit_limit_paise}
POST   /v1/users                         owner, T2 + reauth {phone, display_name, role}
DELETE /v1/users/{id}                    owner, T2 + reauth
POST   /v1/inventory/import              owner; CSV → {rows, accepted, rejected[], txn_id}
                                         Dry-run first: never a partial import.
```

## Reporting — owner only

```
GET /v1/reports/summary?from=&to=       owner, T2 + reauth
  → {sales_paise, expenses_paise, outstanding_paise, cash_paise,
     profit_paise, profit_coverage_pct, items_without_cost}

profit_coverage_pct is mandatory in the response, not optional. A profit figure
without its coverage is misleading, and the dashboard renders them together.
```

## Messaging

```
POST /v1/messages/draft          {purpose, party_id, context} → {text, template_name?}
POST /v1/messages/share-logged   {party_id, purpose} → {message_id}   // Stage 1
  Records status SHARED. Never DELIVERED. We do not know what the share sheet did.

POST /v1/messages/send           owner, T3     // Stage 2 only
  {party_id, template_name, params, consent_id}
  → {message_id, status:"QUEUED"}
  409 if no valid consent, if consent was withdrawn, or if the duplicate-send guard
  (party, purpose, business_date) already fired.

POST /v1/webhooks/whatsapp       Meta → signature-verified; updates status and cost_paise
GET  /v1/messages?from=&to=      → log with per-message cost
```

## Consent and data rights

```
POST   /v1/consents              {subject_type, subject_id, purpose, text_version, channel}
DELETE /v1/consents/{id}         records withdrawal; does not delete the audit trail
GET    /v1/privacy/export        owner, T2 + reauth → job
POST   /v1/privacy/delete        owner, T2 + reauth → job

Erasure honours the DPDP Rule 6 requirement to retain logs for at least one year:
business records are erased or anonymised, while the audit chain is retained with
personal identifiers tokenised. This tension is on the legal review list in RISKS.md.
```

## Audit and health

```
GET /v1/audit?from=&to=&action=&actor=   owner, T2 + reauth
GET /v1/health                           liveness
GET /v1/health/ready                     DB, migrations, queue depth
```

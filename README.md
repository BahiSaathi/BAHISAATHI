# BahiSaathi

A voice-first business assistant for Indian kirana shops: khata (customer credit), billing,
inventory and daily accounts, in Hindi, Hinglish and English.

## Quick start

```bash
docker compose up --build
```

Open **http://localhost:3000** in Chrome. No keys and no `.env` are needed. Full steps,
sign-in and voice commands: **[DOCKER_SETUP.md](DOCKER_SETUP.md)**.

## Features

- **Khata / udhaar:** customers, credit given, payments received, running balances
- **Billing:** multi-item bills, cash/UPI/credit, invoice with share and a demo UPI QR
- **Inventory:** items, stock movements, low-stock alerts, barcode scanning
- **Daybook and sale reports**
- **Voice and chat assistant:**
  - "Ramesh ko 500 udhaar", "2 kg chawal ka bill", "naya item Maggi 15 rupaye packet"
  - every change is read back and saved only after "Haan"

## How money is kept safe

- The voice and AI layer only *proposes* a typed command. Validated application code does
  every calculation and write, after the user confirms.
- Money is integer paise. No floating point.
- The ledger is append-only. A correction is a new reversing entry.
- Each shop's data is isolated in the database with row-level security.

## Project layout

| Path | What |
|---|---|
| `app/` | Flutter app (Android and web) |
| `backend/` | FastAPI backend, PostgreSQL migrations, tests |
| `deploy/` | nginx, database init, prebuilt web app |
| `docs/` | Architecture, decisions, permissions, progress |

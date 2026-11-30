# Running BahiSaathi with Docker

One command starts the whole app: the database, the API and the web app. No API keys and
no `.env` file are needed.

## 1. Requirements

- Docker Desktop (or Docker Engine) with Docker Compose v2: `docker compose version`
- Free port **3000**
- About 2 GB of free disk space for the images

## 2. Start

```bash
git clone https://github.com/BahiSaathi/BAHISAATHI.git
cd BAHISAATHI
docker compose up --build
```

The first build takes a few minutes. The app is ready when the log shows the `web`
container started. Then open:

**http://localhost:3000**

Use **Google Chrome or Microsoft Edge**. Voice input uses the browser's own speech
recognition, which these two browsers support.

## 3. Sign in (no Google account, no OTP)

1. Click **शुरू करें / Start**.
2. On the sign-in screen choose **Nayi dukaan** (new shop) and fill in:
   - **Dukaan ka naam**: shop name, e.g. `Sharma Kirana`
   - **Aapka naam**: your name
   - **Login ID**: e.g. `sharma_kirana` (3–32 characters: a–z, 0–9, `_`, `.`)
   - **PIN**: any 4–6 digits, e.g. `1234`
3. Click **Dukaan banayein**. You are signed in as the shop owner.

Next time, choose **Sign in** and use the same Login ID and PIN.

## 4. What to try

| Feature | Where |
|---|---|
| Customers and udhaar (credit) ledger | **Parties** tab: add a customer, record udhaar or a payment |
| Billing | **Add New Sale**, or **Bills** → Create Bill |
| Invoice, share, demo UPI QR | Open a saved bill |
| Items and stock, barcode | **Items** tab: add an item; the scanner icon scans a barcode with the laptop camera |
| Daybook and reports | **Home** → Daybook / Sale Report |
| Voice and chat assistant | **Add New Sale** opens the BahiSaathi chat |

### Voice commands

Tap the **mic** button, speak, and pause. It stops on its own and sends the command. The
first time, allow microphone access in the browser. You can also type the same commands.

```
naya customer Ramesh Kumar 9876543210
Ramesh ko 500 rupaye udhaar
Ramesh se 200 rupaye mile
Ramesh ka balance
naya item Maggi 15 rupaye packet
Ramesh ka 2 kg chawal 50 rupaye kilo ka bill banao
aaj ki sale kitni hui
items dikhao
```

Every change is read back first, and saved only after **Haan** (yes), by voice or by
button. Nothing is ever saved silently.

Without keys, voice runs in **basic mode**: it understands direct commands like those
above. It also speaks its replies with the browser's own voice.

## 5. Optional: full AI voice (keys)

With keys, commands are understood by Gemini (free-form Hinglish, bill photo reading) and
replies are spoken by Sarvam. To enable this:

```bash
cp .env.example .env      # then fill in the keys you have
docker compose up --build
```

| Variable | Enables |
|---|---|
| `BAHI_GEMINI_API_KEY` | Free-form voice understanding, bill photo scan |
| `BAHI_SARVAM_API_KEY` | Natural spoken replies (Sarvam Bulbul) |

Without them those features show a "key not set" message, and everything else works.
Keys stay on the server. The web app never receives them.

## 6. Stop and reset

```bash
docker compose down        # stop, keep the data
docker compose down -v     # stop and delete all data (fresh start)
```

## Troubleshooting

| Problem | Fix |
|---|---|
| Port 3000 already in use | Stop whatever uses it, or change `"3000:3000"` to e.g. `"3001:3000"` in `docker-compose.yml` and open that port |
| Mic does nothing | Allow the microphone (mic icon in the address bar); use Chrome/Edge; voice recognition needs internet |
| Page looks outdated after an update | Hard refresh with **Ctrl+Shift+R** |
| `backend` keeps restarting | `docker compose logs backend`. Usually the database is still starting; it retries for 60 s |

## What runs

| Service | What it is |
|---|---|
| `db` | PostgreSQL 16. Row-level security isolates each shop's data |
| `backend` | FastAPI (Python 3.12). On start it creates the database roles, runs the migrations, then serves the API |
| `web` | nginx serving the Flutter web app on port 3000, and proxying `/v1` to the backend |

The web app is prebuilt in `deploy/web`. After changing the Flutter code, rebuild it with
`sh deploy/build_web.sh` (needs Flutter).

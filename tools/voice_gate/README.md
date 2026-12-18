# B1 voice gate (Charan B)

A go / no-go measurement, run on the laptop before any wake-word or voice-match code is
built into the app (plan Phase B, B1; D-069). Nothing here ships in the app.

## Targets (owner)

| Measure | Target |
|---|---|
| False wakes in shop / TV sound | ≤ 1 per 4 hours |
| Missed "BahiSaathi" (as recorded, and at 20 / 10 dB of shop noise) | ≤ 10 % |
| Other voices taken for the owner's | ≤ 2 % |

If a target is missed, the work stops and the numbers go to the owner before B2–B6.

## Recordings (owner only, with consent; deleted after the gate)

Keep them **outside the repo and outside OneDrive**, e.g.
`C:\Users\<you>\bahisaathi_voice_gate\`. Use WAV (Windows Sound Recorder: Settings →
Recording format → WAV) or FLAC. Phone recordings are fine once copied as WAV.

| Folder | What to record | How much |
|---|---|---|
| `wake/` | "BahiSaathi", with about a 2-second pause between each one. Vary it: normal, softly, loudly, quickly, from 1–2 m away. Several files are fine. | 30–40 times |
| `sentences/` | Normal shop talk **without** "BahiSaathi": "Ramesh ko 500 udhaar", "aaj ka hisaab batao", and so on. | 3–5 minutes |
| `noise/` | Shop and TV sound with nobody saying "BahiSaathi": customers talking, traffic, a TV news or serial channel. | 30–60 minutes or more |

The first 6 wake words and first 3 sentences act as the enrolment, as the calibration
screen would take them. The rest is test data.

A false-wake rate can only be shown as low as the amount of noise allows. With 1 hour and
0 false wakes, the true rate could still be up to about 3 per hour (95 %). The report
states this bound.

## Run

```bash
cd tools/voice_gate
py -3.12 -m venv .venv
.venv/Scripts/python -m pip install -r requirements.txt
.venv/Scripts/python fetch_models.py      # downloads and checks the two models
.venv/Scripts/python -m pytest -q          # harness tests (synthetic signals only)
.venv/Scripts/python -m voice_gate.evaluate --data C:/Users/<you>/bahisaathi_voice_gate
```

The run prints the best operating point and writes `report.json` into the data folder. It
saves numbers only, never audio. Delete the whole data folder after the gate.

## Models

| File | Source | Licence |
|---|---|---|
| `silero_vad.onnx` (2.3 MB) | snakers4/silero-vad v5.1.2 | MIT, Silero Team |
| `voxceleb_resnet34.onnx` (26.5 MB) | Wespeaker/wespeaker-voxceleb-resnet34 | CC BY 4.0 (the VoxCeleb dataset's licence, per WeSpeaker's `docs/pretrained.md`); the HF card says Apache-2.0. Attribution is needed if it ships. |

## Method

1. **Speech.** Silero VAD marks the speech stretches.
2. **Wake word.** Each 3 s window of speech is matched against the 6 enrolment
   "BahiSaathi" templates. The matching uses subsequence DTW on mean-normalised 80-bin
   log-mel frames.
3. **Voice.** The best-matching span is embedded with WeSpeaker. It is scored by cosine
   similarity against the owner's voiceprint, which is the mean of the enrolment
   embeddings.
4. **Wake.** A wake happens when the keyword distance is ≤ k and the voice score is ≥ v.
   Wakes closer than 2 s count as one.
5. **Operating point.** k and v are swept. The point chosen meets the false-wake and
   wrong-person targets and has the fewest misses at 10 dB.

**Limit:** "Other voices" are TV and shop voices only, because no second real person is
recorded (owner decision). The 5 dB result is reported, but it is not required.

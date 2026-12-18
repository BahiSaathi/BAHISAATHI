"""Download the two models for the B1 gate and check them against pinned hashes.

The files are not committed (see .gitignore). A file whose hash differs is deleted and
the run fails: the numbers in a gate report are only meaningful for these exact models.
"""

from __future__ import annotations

import hashlib
import sys
import urllib.request
from pathlib import Path

MODELS_DIR = Path(__file__).parent / "models"

MODELS = {
    "silero_vad.onnx": {
        "url": "https://github.com/snakers4/silero-vad/raw/v5.1.2/src/silero_vad/data/"
               "silero_vad.onnx",
        "sha256": "2623a2953f6ff3d2c1e61740c6cdb7168133479b267dfef114a4a3cc5bdd788f",
        "licence": "MIT (Copyright (c) 2020-present Silero Team)",
    },
    "voxceleb_resnet34.onnx": {
        "url": "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34/resolve/main/"
               "voxceleb_resnet34.onnx?download=true",
        "sha256": "9fea6516d7ad6bf0a76c7689f5a49b65d330fad6dde96c91bb4435ffbfe056a1",
        # WeSpeaker docs/pretrained.md: VoxCeleb models follow the dataset's licence.
        "licence": "CC BY 4.0 (VoxCeleb); Hugging Face card says Apache-2.0",
    },
}


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def main() -> int:
    MODELS_DIR.mkdir(exist_ok=True)
    ok = True
    for name, info in MODELS.items():
        path = MODELS_DIR / name
        if not path.exists():
            print(f"downloading {name} ...")
            urllib.request.urlretrieve(info["url"], path)
        got = sha256(path)
        if got != info["sha256"]:
            print(f"{name}: sha256 {got} != pinned {info['sha256']} -- deleted")
            path.unlink()
            ok = False
        else:
            print(f"{name}: ok ({info['licence']})")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

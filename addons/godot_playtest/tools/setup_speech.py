#!/usr/bin/env python3
"""Install speech to text for Godot Playtest Studio. The same steps work on Windows, macOS and Linux.

Puts faster-whisper and one speech model in the plugin's own folder, away from the rest of the system.
Delete that folder to remove it. Writes progress to --status as {"text", "log"}.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import transcribe  # noqa: E402

MODEL = "small"  # Understands about 100 languages.
MODEL_MB = 484
ROOM_GB = 2


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--status", required=True)
    args = parser.parse_args()
    status_path = Path(args.status)
    status_path.parent.mkdir(parents=True, exist_ok=True)
    home = transcribe.speech_dir()
    model = home / "model"

    def say(text):
        tmp = status_path.with_suffix(".tmp")
        tmp.write_text(json.dumps({"text": text, "log": str(home / "install.log")}), encoding="utf-8")
        tmp.replace(status_path)

    def fail(text):
        say(text)
        return 1

    say("Getting ready.")
    home.mkdir(parents=True, exist_ok=True)
    log = home / "install.log"
    log.write_text("", encoding="utf-8")
    if shutil.disk_usage(home).free < ROOM_GB * 1024 ** 3:
        return fail(f"Free up {ROOM_GB} GB of disk space, then try again.")

    def run(cmd):
        with log.open("a", encoding="utf-8") as out:
            return subprocess.run([str(c) for c in cmd], stdout=out, stderr=out, env=transcribe.speech_env()).returncode == 0

    (home / "ready").unlink(missing_ok=True)
    python = transcribe.speech_python()
    if not (python.is_file() and run([python, "-m", "pip", "--version"])):
        shutil.rmtree(home / "python", ignore_errors=True)
        if not run([sys.executable, "-m", "venv", home / "python"]):
            return fail("Python can't make a folder for it. On Ubuntu or Debian, install python3-venv first.")
    say("Downloading the speech tool.")
    run([python, "-m", "pip", "install", "--upgrade", "pip"])
    get_tool = [python, "-m", "pip", "install", "--only-binary=:all:", "faster-whisper>=1.1,<2"]
    if not run(get_tool):
        # A brand-new Python can be too new for it. uv fetches one that works, only for this folder.
        if not run([python, "-m", "pip", "install", "--only-binary=:all:", "uv"]):
            return fail("The speech tool didn't download. Check your internet connection.")
        say("Getting a version of Python it works with.")
        first = home / "first-python"
        shutil.rmtree(first, ignore_errors=True)
        (home / "python").rename(first)
        uv = first / python.relative_to(home / "python")
        made = run([uv, "-m", "uv", "venv", "--managed-python", "--python", "3.12", "--seed", home / "python"])
        shutil.rmtree(first, ignore_errors=True)
        say("Downloading the speech tool.")
        if not (made and run(get_tool)):
            shutil.rmtree(home / "python", ignore_errors=True)
            return fail("The speech tool didn't install on this computer.")

    getting = True

    def watch():
        while getting:
            size = sum(p.stat().st_size for p in model.rglob("*") if p.is_file()) if model.is_dir() else 0
            say(f"Downloading the speech model, {min(MODEL_MB, size // 10 ** 6)} of {MODEL_MB} MB.")
            time.sleep(0.5)

    watcher = threading.Thread(target=watch)
    watcher.start()
    code = "import sys; from faster_whisper import download_model; download_model(sys.argv[1], output_dir=sys.argv[2])"
    got = run([python, "-c", code, MODEL, model])
    getting = False
    watcher.join()
    if not got:
        return fail("The speech model didn't download. Check your internet connection.")

    say("Checking that it works.")
    code = ("import sys, numpy; from faster_whisper import WhisperModel; "
            "list(WhisperModel(sys.argv[1], device='cpu', compute_type='int8').transcribe(numpy.zeros(16000, 'float32'))[0])")
    works = run([python, "-c", code, model])
    if works:
        # Then the way a real recording goes, from a file.
        with tempfile.TemporaryDirectory(prefix="playtest-speech-") as tmp:
            quiet = Path(tmp) / "quiet.wav"
            with wave.open(str(quiet), "wb") as w:
                w.setparams((1, 2, 16000, 0, "NONE", None))
                w.writeframes(bytes(32000))
            try:
                transcribe.with_speech(quiet, "en", 2)
            except SystemExit as why:
                log.open("a", encoding="utf-8").write(f"{why}\n")
                works = False
    if not works:
        return fail("It installed but didn't start.")
    (home / "ready").write_text(MODEL + "\n", encoding="utf-8")
    say("Ready.")
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONUTF8", "1")
    sys.exit(main())

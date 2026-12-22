#!/usr/bin/env python3
"""Checks a real (or virtual) microphone from end to end: the live check, timing, and Hear yourself.

Usage: python3 real_mic.py <play command...>     The command plays the wav file added to its end into the microphone.
"""
import array
import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / "addons/godot_playtest/tools"
MIC = [sys.executable, "-X", "utf8", str(TOOLS / "any_mic.py")]
bad = 0


def check(ok, label):
    global bad
    bad += not ok
    print("PASS:" if ok else "FAIL:", label, flush=True)


def until(test, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return True
        time.sleep(0.02)
    return False


def read(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def ffmpegs():
    if os.name == "nt":
        return subprocess.run(["tasklist", "/FI", "IMAGENAME eq ffmpeg.exe"], capture_output=True, text=True).stdout.lower().count("ffmpeg.exe")
    # Z is a program that has ended and is only waiting to be cleared away. Containers can leave those.
    lines = subprocess.run(["ps", "-eo", "stat,comm"], capture_output=True, text=True).stdout.splitlines()
    return sum(1 for line in lines if line.split()[1:] == ["ffmpeg"] and not line.startswith("Z"))


class Talking:
    """Someone saying the same thing over and over, until the block ends."""

    def __init__(self, play, wav):
        self.cmd = play + [str(wav)]
        self.quiet = threading.Event()

    def __enter__(self):
        def talk():
            while not self.quiet.is_set():
                subprocess.run(self.cmd)
                self.quiet.wait(0.6)
        self.thread = threading.Thread(target=talk)
        self.thread.start()

    def __exit__(self, *_):
        self.quiet.set()
        self.thread.join()


def glitches(sound, step):
    """Places where a steady tone breaks. Each sample of a pure tone follows from the two before it."""
    loud = [i for i, v in enumerate(sound) if abs(v) > 1500]
    if not loud:
        return None, 0
    a, b = loud[0] + 800, loud[-1] - 800
    top = max(abs(v) for v in sound[a:b])
    k, found = 2 * math.cos(step), []
    for i in range(a + 2, b):
        if abs(sound[i] - k * sound[i - 1] + sound[i - 2]) > top * 0.08 and (not found or i - found[-1] > 160):
            found.append(i)
    return [round(i / 16000, 2) for i in found], (b - a) / 16000


def main():
    tmp = Path(tempfile.mkdtemp(prefix="playtest mic "))
    tone, long_tone = tmp / "tone.wav", tmp / "long.wav"
    second = b"".join(struct.pack("<hh", *[int(12000 * math.sin(i * math.tau / 100))] * 2) for i in range(48000))
    for path, seconds in ((tone, 1), (long_tone, 8)):
        with wave.open(str(path), "wb") as w:
            w.setparams((2, 2, 48000, 0, "NONE", None))
            w.writeframes(second * seconds)
    play = sys.argv[1:] + [str(tone)]

    found = json.loads(subprocess.run(MIC + ["devices"], capture_output=True, encoding="utf-8").stdout)
    print(json.dumps(found, ensure_ascii=False))
    check(bool(found["devices"]), "it finds a microphone")
    if not found["devices"]:
        return 1
    device = ["--device", next((d["uid"] for d in found["devices"] if "CABLE" in d["name"]), found["devices"][0]["uid"])]

    status, stop = tmp / "meter.json", tmp / "meter.stop"
    meter = subprocess.Popen(MIC + ["meter", "--status", str(status), "--stop", str(stop), "--owner", str(os.getpid())] + device)
    began = time.monotonic()
    check(until(lambda: read(status).get("lastBufferMs", 0) > 0, 15), f"the live check hears something after {time.monotonic() - began:.1f} s")
    quiet = read(status)
    subprocess.run(play)
    snap = read(status)
    check(not quiet.get("heardSignal") and snap.get("heardSignal"), f"quiet, then heard: {quiet.get('maxPeakDb')} dB, {snap.get('maxPeakDb')} dB")
    stop.touch()
    check(until(lambda: meter.poll() is not None, 2) and ffmpegs() == 0, "it lets go of the microphone when asked")

    meter = subprocess.Popen(MIC + ["meter", "--status", str(status), "--stop", str(tmp / "never"), "--owner", str(os.getpid())] + device)
    until(lambda: ffmpegs() > 0 and read(status).get("lastBufferMs", 0) > 0, 15)
    time.sleep(0.5)
    meter.kill()
    check(until(lambda: ffmpegs() == 0, 4), "and when it's killed")

    late = []
    for i in range(5):
        folder = tmp / f"take{i}"
        folder.mkdir()
        (folder / "pending").touch()
        pressed = time.time_ns() // 1_000_000
        rec = subprocess.Popen(MIC + ["record", "--dir", str(folder), "--owner", str(os.getpid())] + device)
        ready = until(lambda: (folder / "voice-start").is_file(), 15)
        time.sleep(0.7)
        said = time.time_ns() // 1_000_000
        subprocess.run(play)
        ended = time.time_ns() // 1_000_000
        time.sleep(0.5)
        (folder / "pending").unlink()
        rec.wait(timeout=6)
        over = time.time_ns() // 1_000_000
        if not ready:
            break
        with wave.open(str(folder / "voice.wav"), "rb") as w:
            sound = array.array("h", w.readframes(w.getnframes()))
        first = next((n for n, v in enumerate(sound) if abs(v) > 1500), None)
        length = len(sound) / 16000
        start = int((folder / "voice-start").read_text())
        least, most = (ended + 400 - start) / 1000, (over + 50 - start) / 1000
        check(first is not None and least <= length <= most, f"the recording has the right length, {length:.2f} s ({least:.2f} to {most:.2f})")
        print(f"   opened in {start - pressed} ms, player took {ended - said} ms, first piece of sound at {first and first / 16:.0f} ms")
        if first is not None:
            late.append(round(start + first / 16 - said))
    # Starting the player takes a while too, so this is an upper limit on how late the microphone is.
    check(len(late) == 5 and min(late) > -20 and max(late) < 250 and max(late) - min(late) < 80, f"a sound shows up when it was made (ms after pressing play: {late})")

    # A pretend microphone on a busy computer skips now and then: on Dec 22, 2026, three recorders at once all heard the same
    # breaks. A fault in this plugin would be in every take, so one clean take is enough.
    for take in range(4):
        folder = tmp / f"steady{take}"
        folder.mkdir()
        (folder / "pending").touch()
        rec = subprocess.Popen(MIC + ["record", "--dir", str(folder), "--owner", str(os.getpid())] + device)
        until(lambda: (folder / "voice-start").is_file(), 15)
        subprocess.run(sys.argv[1:] + [str(long_tone)])
        (folder / "pending").unlink()
        rec.wait(timeout=6)
        with wave.open(str(folder / "voice.wav"), "rb") as w:
            broken, seconds = glitches(array.array("h", w.readframes(w.getnframes())), math.tau / 100 * 3)
        if broken == []:
            break
        print("   breaks at", broken)
    check(broken == [] and 7.7 < seconds < 8, f"a steady tone has no holes in {seconds:.1f} s, take {take + 1}")

    wav = tmp / "hear.wav"
    test = subprocess.Popen([sys.executable, "-X", "utf8", str(TOOLS / "run_session.py"), "--mic-test", "--wait-for-go", "--mic-tool", MIC[-1],
                             "--out-wav", str(wav), "--out-json", str(tmp / "hear.json"), "--seconds", "1.5"] + device)
    until(lambda: (tmp / "hear/voice-start").is_file(), 15)
    (tmp / "hear/go").write_text(str(time.time_ns() // 1_000_000))
    subprocess.run(play)
    test.wait(timeout=10)
    result = read(tmp / "hear.json")
    check(result.get("ok") and result.get("seconds") == 1.5 and result.get("peakDb", -96) > -30, f"Hear yourself records it: {result}")
    print(f"Real mic: {bad} problem(s)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

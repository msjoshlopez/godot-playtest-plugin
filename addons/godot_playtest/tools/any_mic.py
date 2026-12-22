#!/usr/bin/env python3
"""The microphone on Windows and Linux, through ffmpeg.

Takes the same commands and writes the same files as mac_mic.swift, so everything else works the same everywhere:
  any_mic.py devices
  any_mic.py meter  --status <path.json> --stop <stop-file> --owner <pid> [--device <uid>]
  any_mic.py record --dir <session-dir> --owner <pid> [--device <uid>] [--live-every <seconds>]
"""
import argparse
import array
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import transcribe  # noqa: E402,F401  Also makes a freshly installed ffmpeg findable.

IS_WIN = platform.system() == "Windows"
RATE = 16000
HEARD_DB = -45.0
SILENT_DB = -80.0
SETTLE_S = 0.3  # How much sound to wait for before saying when it began,
TRIM_S = 10     # and how long to keep correcting that.
# If a device really skips, silence fills the hole so the rest stays in time. Sound often arrives a few ms early or late,
# which is normal, so anything under a tenth of a second is left alone. Patching that would cut holes in the voice.
CLOCK = f"asetpts=PTS-STARTPTS,aresample={RATE}:async=1:min_hard_comp=0.1:first_pts=0"
SOURCE = re.compile(r"^([* ]) (\S+) \[(.*)\] \((.*)\)\s*$")


def now_ms():
    return time.time_ns() // 1_000_000


def output_of(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=15, env={**os.environ, "LC_ALL": "C"})
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return (r.stdout + b"\n" + r.stderr).decode("utf-8", "replace")


def sound_system():
    if IS_WIN:
        return "dshow"
    return "pulse" if re.search(r"^\s*D\S*\s+pulse\b", output_of(["ffmpeg", "-hide_banner", "-devices"]), re.M) else "alsa"


def parse_sources(text):
    """ffmpeg's list of inputs, as [is default, id, name]. A speaker's own echo ("monitor") only counts if it's the default."""
    found = []
    for line in text.splitlines():
        m = SOURCE.match(line)
        if m and m[4] != "video" and (m[1] == "*" or not m[2].endswith(".monitor")):
            found.append((m[1] == "*", m[2], m[3]))
    return sorted(found, key=lambda d: not d[0])


def parse_dshow_list(text):
    """The same from older versions of ffmpeg on Windows."""
    return [(False, name, name) for name in re.findall(r'"([^"]+)" \(audio\)', text)]


def list_devices():
    system = sound_system()
    if system == "alsa":
        found = [(True, "default", "Default microphone")]
    else:
        found = parse_sources(output_of(["ffmpeg", "-hide_banner", "-sources", system]))
        if IS_WIN and not found:
            found = parse_dshow_list(output_of(["ffmpeg", "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy"]))
    return [{"uid": uid, "name": name, "isDefault": default, **mute_and_volume(uid)} for default, uid, name in found]


def mute_and_volume(uid):
    """Linux can say so. Windows shows up as silence instead."""
    if IS_WIN or not shutil.which("pactl"):
        return {"muted": False, "volume": 1.0}
    percent = re.search(r"(\d+)%", output_of(["pactl", "get-source-volume", uid]))
    return {
        "muted": "yes" in output_of(["pactl", "get-source-mute", uid]).lower(),
        "volume": int(percent[1]) / 100 if percent else 1.0,
    }


def blocked_by_windows():
    """Windows has a switch for microphones, and another one for ordinary desktop programs like Godot."""
    if not IS_WIN:
        return False
    import winreg
    path = r"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone"
    for root, key in ((winreg.HKEY_LOCAL_MACHINE, path), (winreg.HKEY_CURRENT_USER, path), (winreg.HKEY_CURRENT_USER, path + r"\NonPackaged")):
        try:
            with winreg.OpenKey(root, key) as k:
                if winreg.QueryValueEx(k, "Value")[0] == "Deny":
                    return True
        except OSError:
            pass
    return False


def watch_owner(pid):
    """A function that says whether the program we work for is still running."""
    if not IS_WIN:
        def alive():
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return False
            except PermissionError:
                pass
            return True
        return alive
    import ctypes
    kernel = ctypes.windll.kernel32
    kernel.OpenProcess.restype = ctypes.c_void_p
    kernel.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
    return lambda: bool(handle) and kernel.WaitForSingleObject(handle, 0) == 258  # WAIT_TIMEOUT: hasn't ended


def level(value):
    return round(max(-96.0, 20 * math.log10(value / 32768)), 1) if value > 0 else -96.0


class Mic:
    """Reads one microphone through ffmpeg, and keeps the numbers the window shows."""

    def __init__(self, device, wav_path=None):
        system = sound_system() if platform.system() != "Darwin" else "avfoundation"
        source = {
            "dshow": ["-audio_buffer_size", "50", "-i", f"audio={device['uid']}"],
            "pulse": ["-i", device["uid"]],
            "alsa": ["-i", device["uid"]],
            "avfoundation": ["-i", "none:default"],
        }[system]
        self.device = device
        self.blocked = blocked_by_windows()
        self.rms = self.peak = self.loudest = -96.0
        self.recent = []
        self.heard = False
        self.last_ms = 0
        self.first_ms = None  # When the first sample was spoken.
        self.samples = 0
        self.wav = None
        if wav_path:
            self.wav = wave.open(str(wav_path), "wb")
            self.wav.setparams((1, 2, RATE, 0, "NONE", None))
        self.opened_ms = now_ms()
        # If this script is killed, the pipe closes and ffmpeg stops too.
        self.proc = subprocess.Popen(
            ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-fflags", "nobuffer", "-probesize", "32", "-analyzeduration", "0",
             "-f", system] + source
            + ["-ac", "1", "-af", CLOCK, "-flush_packets", "1", "-f", "s16le", "pipe:1"],
            stdout=subprocess.PIPE, stderr=None if wav_path else subprocess.DEVNULL,
            # Without this, Linux may save up sound and hand it over in one late lump.
            env={**os.environ, "PULSE_LATENCY_MSEC": "30"})
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        odd = b""
        start = float("inf")
        while data := self.proc.stdout.read1(65536):
            data = odd + data
            odd = data[len(data) & ~1:]
            data = data[:len(data) & ~1]
            sound = array.array("h", data)
            if not sound:
                continue
            self.samples += len(sound)
            # Each piece arrives a little late. The least late one says best when the first sample was.
            # Linux can hold back the first second, so this keeps improving for a while.
            if self.samples <= RATE * TRIM_S:
                start = min(start, now_ms() - self.samples * 1000 / RATE)
                if self.samples >= RATE * SETTLE_S:
                    self.first_ms = max(round(start), self.opened_ms)
            if self.wav:
                self.wav.writeframesraw(data)
            self.peak = level(max(max(sound), -min(sound)))
            self.rms = level(math.sqrt(sum(x * x for x in sound) / len(sound)))
            self.loudest = max(self.loudest, self.peak)
            self.heard = self.heard or self.peak > HEARD_DB
            self.last_ms = now_ms()
            self.recent = [(t, p) for t, p in self.recent if self.last_ms - t < 4000] + [(self.last_ms, self.peak)]

    def running(self):
        return self.proc.poll() is None

    def close(self):
        if self.running():
            self.proc.terminate()
        self.proc.wait()
        self.reader.join(2)
        if self.wav:
            self.wav.close()

    def report(self, state):
        if self.blocked and self.loudest <= SILENT_DB:
            state = "denied"  # Only if nothing gets through. A setting that has no effect here shouldn't stop anyone.
        return snapshot(state, self.device, rmsDb=self.rms, peakDb=self.peak, maxPeakDb=self.loudest,
                        recentPeakDb=max((p for _, p in self.recent), default=-96.0), heardSignal=self.heard, lastBufferMs=self.last_ms)


def snapshot(state, device=None, **more):
    device = device or {}
    return {
        "authorization": "denied" if state == "denied" else "authorized", "state": state,
        "deviceUid": device.get("uid", ""), "deviceName": device.get("name", ""),
        "rmsDb": -96.0, "peakDb": -96.0, "maxPeakDb": -96.0, "recentPeakDb": -96.0,
        "muted": device.get("muted", False), "volume": device.get("volume", 1.0), "transport": "", "clamshellClosed": False,
        "heardSignal": False, "lastBufferMs": 0, "error": "", "updatedMs": now_ms(), **more,
    }


def write_json(path, data):
    tmp = Path(f"{path}.tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    for _ in range(50):
        try:
            tmp.replace(path)
            return
        except PermissionError:  # Windows won't replace a file while someone is reading it.
            time.sleep(0.01)


def choose(uid):
    if platform.system() == "Darwin":  # Only a stand-in for mac_mic, if that can't be built.
        return {"uid": "default", "name": "Default microphone"}
    devices = list_devices()
    return next((d for d in devices if d["uid"] == uid), devices[0] if devices else None)


def keep_mute_current(device, wanted):
    """Asks again every second, on the side, so a slow answer never holds up the sound."""
    while wanted():
        device.update(mute_and_volume(device["uid"]))
        time.sleep(1)


def listen(args, wanted, on_tick, wav_path=None):
    """Opens the microphone and calls on_tick(mic) about 20 times a second. Returns the exit code mac_mic would."""
    device = choose(args.device)
    if device is None:
        on_tick(None, "no-device", None)
        return 4
    on_tick(None, "starting", device)
    mic = Mic(device, wav_path)
    if not IS_WIN and shutil.which("pactl"):
        threading.Thread(target=keep_mute_current, args=(device, lambda: wanted() and mic.running()), daemon=True).start()
    try:
        while wanted() and mic.running():
            on_tick(mic, "", device)
            time.sleep(0.05)
        failed = wanted()
    finally:
        mic.close()
    if failed:
        on_tick(None, "denied" if mic.blocked else "error", device)
    return 0 if not failed else 3 if mic.blocked else 4


def meter(args):
    alive = watch_owner(args.owner)
    stop = Path(args.stop)

    def tick(mic, state, device):
        write_json(args.status, mic.report("live" if mic.last_ms else "starting") if mic else snapshot(state, device))

    return listen(args, lambda: not stop.exists() and alive(), tick)


def record(args):
    alive = watch_owner(args.owner)
    folder = Path(args.dir)
    pending = folder / "pending"
    last = 0.0
    said = None

    def tick(mic, _state, _device):
        nonlocal last, said
        if mic is None or mic.first_ms is None:
            return
        if said != mic.first_ms:
            said = mic.first_ms
            write_json(folder / "voice-start", said)
        if time.monotonic() - last >= args.live_every:
            last = time.monotonic()
            write_json(folder / "mic-live.json", mic.report("recording"))

    return listen(args, lambda: pending.exists() and alive(), tick, folder / "voice.wav")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("devices", "meter", "record"))
    parser.add_argument("--status")
    parser.add_argument("--stop")
    parser.add_argument("--dir")
    parser.add_argument("--owner", type=int)
    parser.add_argument("--device", default="")
    parser.add_argument("--live-every", type=float, default=0.4)
    args = parser.parse_args()
    if args.command == "devices":
        print(json.dumps({"authorization": "denied" if blocked_by_windows() else "authorized", "devices": list_devices()}, indent=2))
        return 0
    return meter(args) if args.command == "meter" else record(args)


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Automated verification suite for Godot Playtest Studio.

Verifies:
  1. mac_mic.swift compilation, device enumeration JSON, and clean meter startup/stop (macOS).
  2. run_session.py --preflight JSON contract and tool/disk/mic reporting.
  3. End-to-end synthetic pipeline: encode() with tailHoldFrames + silent-mic flagging,
     pick_moments.py (including generic_events.jsonl fallback), and cut_clips.py report output.
  4. Optional headless Godot 4 script syntax check across every .gd file in addons/godot_playtest/
     when Godot is available in PATH or /Applications/Godot.app.
"""
import json
import os
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ADDON = ROOT / "addons" / "godot_playtest"
TOOLS = ADDON / "tools"
IS_MAC = platform.system() == "Darwin"

sys.path.insert(0, str(TOOLS))
import run_session  # noqa: E402

failures = []
total = 0


def check(cond, label):
    global total
    total += 1
    if not cond:
        failures.append(label)
        print("FAIL:", label)
    else:
        print("PASS:", label)


def find_godot():
    for cand in (
        os.environ.get("GODOT_BIN", ""),
        shutil.which("godot") or "",
        "/Applications/Godot.app/Contents/MacOS/Godot",
    ):
        if cand and Path(cand).is_file():
            return cand
    return None


def test_mac_mic():
    if not IS_MAC:
        print("SKIP: mac_mic tests (not macOS)")
        return
    mac_bin = run_session.ensure_mac_mic_bin()
    check(bool(mac_bin) and Path(mac_bin).is_file(), "mac_mic compiles and caches cleanly")
    if not mac_bin:
        return

    r = subprocess.run([mac_bin, "devices"], capture_output=True, text=True)
    check(r.returncode == 0, "mac_mic devices exits 0")
    data = json.loads(r.stdout) if r.stdout.strip() else {}
    check("authorization" in data and "clamshellClosed" in data and isinstance(data.get("devices"), list), "mac_mic devices JSON schema valid (incl. clamshellClosed)")

    rd = subprocess.run([mac_bin, "self-test-downmix"], capture_output=True, text=True)
    dm = json.loads(rd.stdout) if rd.stdout.strip() else {}
    check(rd.returncode == 0 and len(dm) == 4 and all(v > -10.0 for v in dm.values()),
          f"mac_mic 1/2/4/8-ch DiscreteInOrder downmix preserves full gain ({dm})")

    with tempfile.TemporaryDirectory(prefix="playtest-mictest-") as tmp:
        wav_p = Path(tmp) / "test.wav"
        json_p = Path(tmp) / "test.json"
        rt = subprocess.run([
            sys.executable, str(TOOLS / "run_session.py"),
            "--mic-test", "--mic-tool", mac_bin,
            "--out-wav", str(wav_p), "--out-json", str(json_p), "--seconds", "0.6",
        ], capture_output=True, text=True)
        tr = json.loads(json_p.read_text(encoding="utf-8")) if json_p.is_file() else {}
        if data.get("authorization") == "authorized" and data.get("devices"):
            check(rt.returncode == 0 and tr.get("ok") is True and wav_p.is_file(), "mac_mic test writes valid 16kHz mono WAV")
            if wav_p.is_file():
                with wave.open(str(wav_p), "rb") as w:
                    check(w.getnchannels() == 1 and w.getsampwidth() == 2 and w.getframerate() == 16000 and w.getnframes() > 4000,
                          f"mac_mic test WAV format exact ({w.getnchannels()}ch {w.getframerate()}Hz {w.getnframes()} frames)")

    with tempfile.TemporaryDirectory(prefix="playtest-meter-") as tmp:
        status_p = Path(tmp) / "meter.json"
        stop_p = Path(tmp) / "meter.stop"
        proc = subprocess.Popen([
            mac_bin, "meter",
            "--status", str(status_p),
            "--stop", str(stop_p),
            "--owner", str(os.getpid()),
        ], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        deadline = time.monotonic() + 5.0
        snap = {}
        while time.monotonic() < deadline:
            if status_p.is_file():
                try:
                    snap = json.loads(status_p.read_text(encoding="utf-8"))
                    if snap.get("state") in ("live", "denied", "not-determined", "no-device"):
                        break
                except json.JSONDecodeError:
                    pass
            time.sleep(0.05)
        stop_p.touch()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        check(bool(snap) and "rmsDb" in snap and "peakDb" in snap and "lastBufferMs" in snap, f"mac_mic meter emits live snapshot ({snap.get('state')})")
        check(proc.poll() is not None, "mac_mic meter stops promptly when stop file appears")

    # Verify mac_mic record writes voice-start compensated for first tap buffer age + mic-live.json
    if data.get("authorization") == "authorized" and data.get("devices"):
        with tempfile.TemporaryDirectory(prefix="playtest-rec-") as tmp:
            sess = Path(tmp)
            (sess / "pending").touch()
            proc = subprocess.Popen([
                mac_bin, "record", "--dir", str(sess), "--owner", str(os.getpid()),
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            ready = sess / "voice-start"
            live = sess / "mic-live.json"
            seen_at_ms = None
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if ready.is_file() and seen_at_ms is None:
                    seen_at_ms = time.time_ns() // 1_000_000
                if ready.is_file() and live.is_file():
                    break
                time.sleep(0.02)
            time.sleep(0.5)
            (sess / "pending").unlink(missing_ok=True)
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            check(ready.is_file() and (sess / "voice.wav").is_file(), "mac_mic record produces voice-start and voice.wav")
            if ready.is_file() and seen_at_ms is not None:
                vs = int(ready.read_text(encoding="utf-8").strip())
                age_ms = seen_at_ms - vs
                check(20 <= age_ms <= 1000, f"voice-start is backdated to first sample (age={age_ms} ms)")
            if live.is_file():
                lsnap = json.loads(live.read_text(encoding="utf-8"))
                check(int(lsnap.get("lastBufferMs", 0)) > 0, "mic-live.json reports live lastBufferMs")


# Stands in for mac_mic record. Each sample holds its own time in 10 ms steps, so a cut shows where it was made.
FAKE_MIC = """import struct, sys, time, wave
from pathlib import Path
d = Path(sys.argv[sys.argv.index("--dir") + 1])
start = time.time_ns() // 1_000_000
(d / "voice-start").write_text(str(start))
while (d / "pending").exists():
    time.sleep(0.01)
w = wave.open(str(d / "voice.wav"), "wb")
w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
w.writeframes(b"".join(struct.pack("<h", 1000 + i // 160) for i in range((time.time_ns() // 1_000_000 - start) * 16)))
w.close()
"""


def test_hear_yourself_cut():
    """Hear yourself opens the mic during the countdown but keeps only what comes after the beep."""
    with tempfile.TemporaryDirectory(prefix="playtest-hear-") as tmp:
        fake = Path(tmp) / "mic.py"
        fake.write_text(FAKE_MIC, encoding="utf-8")
        proc = subprocess.Popen([
            sys.executable, str(TOOLS / "run_session.py"), "--mic-test", "--wait-for-go", "--mic-tool", str(fake),
            "--out-wav", str(Path(tmp) / "hear.wav"), "--out-json", str(Path(tmp) / "hear.json"), "--seconds", "0.5",
        ])
        started = Path(tmp) / "hear" / "voice-start"
        deadline = time.monotonic() + 5.0
        while not started.is_file() and time.monotonic() < deadline:
            time.sleep(0.01)
        time.sleep(0.6)
        check(started.is_file() and proc.poll() is None, "Hear yourself waits for the countdown with the mic open")
        go = time.time_ns() // 1_000_000 + 250
        (Path(tmp) / "hear" / "go").write_text(str(go))
        proc.wait(timeout=10)
        result = json.loads((Path(tmp) / "hear.json").read_text(encoding="utf-8"))
        with wave.open(str(Path(tmp) / "hear.wav"), "rb") as w:
            frames = w.getnframes()
            first = struct.unpack("<h", w.readframes(1))[0]
        want = go - int(started.read_text())
        check(result.get("ok") is True and frames == 8000, f"Hear yourself keeps exactly the time asked for ({frames} frames)")
        check(abs((first - 1000) * 10 - want) <= 10, f"Hear yourself starts after the beep ({(first - 1000) * 10} ms, want {want})")


def test_any_mic():
    """How Windows and Linux list their microphones, and who has to be alive for one to stay on."""
    import any_mic
    linux = """Auto-detected sources for pulse:
  alsa_output.pci-0000_00_1f.3.analog-stereo.monitor [Monitor of Built-in Audio Analog Stereo] (none)
  alsa_input.usb-Blue_Yeti-00.analog-stereo [Yeti [USB] Stereo] (none)
* alsa_input.pci-0000_00_1f.3.analog-stereo [Built-in Audio Analog Stereo] (none)
"""
    check([d[2] for d in any_mic.parse_sources(linux)] == ["Built-in Audio Analog Stereo", "Yeti [USB] Stereo"], "Linux microphones: the default first, no speaker echoes")
    windows = """Auto-detected sources for dshow:
  @device_pnp_\\\\?\\usb#vid_046d&pid_085c#1 [HD Pro Webcam C920] (video)
  @device_cm_{33D9A762-90C8-11D0-BD43-00A0C911CE86}\\wave_{A} [Mikrofon (Realtek(R) Audio)] (audio)
"""
    check(any_mic.parse_sources(windows) == [(False, "@device_cm_{33D9A762-90C8-11D0-BD43-00A0C911CE86}\\wave_{A}", "Mikrofon (Realtek(R) Audio)")], "Windows microphones: no cameras")
    older = '[dshow @ 0001] "HD Pro Webcam C920" (video)\n[dshow @ 0001] "Mikrofon (Realtek(R) Audio)" (audio)\n'
    check([d[2] for d in any_mic.parse_dshow_list(older)] == ["Mikrofon (Realtek(R) Audio)"], "Windows microphones from an older ffmpeg")
    other = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
    alive = any_mic.watch_owner(other.pid)
    was = alive()
    still = alive() and other.poll() is None
    other.kill()
    other.wait()
    check(was and still and not alive(), "the mic helper notices when Godot is gone, and leaves it running")


def test_own_speech_tool():
    """A transcript from the plugin's own speech install, with a stand-in for the speech model itself."""
    if platform.system() == "Windows":
        print("SKIP: speech stand-in (needs a shell script)")
        return
    with tempfile.TemporaryDirectory(prefix="playtest-speech-") as tmp:
        base = Path(tmp) / ("Library/Application Support" if IS_MAC else ".local/share") / "godot-playtest/speech"
        python = base / "python/bin/python"
        python.parent.mkdir(parents=True)
        python.write_text('#!/bin/sh\necho \'[{"start": 0.5, "end": 1.0, "text": "I jumped"}, {"start": 1.6, "end": 1.9, "text": "made up"}]\'\n')
        python.chmod(0o755)
        wav = Path(tmp) / "mic.wav"
        with wave.open(str(wav), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b"".join(struct.pack("<h", 8000 * (i // 20 % 2) if 8000 < i < 16000 else 0) for i in range(32000)))
        env = {**os.environ, "HOME": tmp, "XDG_DATA_HOME": ""}
        env.pop("XDG_DATA_HOME")
        cmd = [sys.executable, str(TOOLS / "transcribe.py"), str(wav), "--model", "/no/such/model"]
        if shutil.which("mlx_whisper"):
            print("SKIP: this computer has mlx_whisper, which comes first")
            return
        r = subprocess.run(cmd, capture_output=True, text=True, env=env)
        check(r.returncode != 0 and "Set up transcripts" in r.stderr, "without a speech tool, it says where to get one")
        (base / "ready").touch()
        r = subprocess.run(cmd, capture_output=True, text=True, env=env)
        said = json.loads((Path(tmp) / "transcript.json").read_text(encoding="utf-8")) if r.returncode == 0 else {}
        check([s["text"] for s in said.get("segments", [])] == ["I jumped"], f"the plugin's own speech tool writes the transcript, minus words over silence {r.stderr[-200:]}")


def test_preflight():
    with tempfile.TemporaryDirectory(prefix="playtest-preflight-") as tmp:
        out_json = Path(tmp) / "preflight.json"
        r = subprocess.run([
            sys.executable, str(TOOLS / "run_session.py"),
            "--preflight",
            "--project-root", tmp,
            "--output-dir", str(Path(tmp) / "playtests"),
            "--out-json", str(out_json),
        ], capture_output=True, text=True)
        check(r.returncode == 0, "run_session.py --preflight exits 0")
        check(out_json.is_file(), "run_session.py --preflight writes --out-json file")
        data = json.loads(out_json.read_text(encoding="utf-8")) if out_json.is_file() else {}
        for key in ("platform", "ffmpeg", "transcriber", "diskFreeGb", "mic"):
            check(key in data, f"preflight JSON includes {key}")
        check(data.get("diskFreeGb", -1) > 0, f"preflight reports positive disk space ({data.get('diskFreeGb')} GB)")


def test_synthetic_pipeline():
    ffmpeg = shutil.which("ffmpeg") or ("/opt/homebrew/bin/ffmpeg" if Path("/opt/homebrew/bin/ffmpeg").exists() else None)
    if not ffmpeg:
        print("SKIP: synthetic pipeline tests (ffmpeg not installed)")
        return

    with tempfile.TemporaryDirectory(prefix="playtest-synth-") as tmp:
        sess = Path(tmp) / "20261219-150000-1-1"
        sess.mkdir()
        start_unix = 1_766_180_000_000

        # 1. Generate 2 seconds of MJPEG frames (60 frames at 30 fps) and 4s of stereo float32 audio
        # so we also test tailHoldFrames (elapsedMs = 3500 -> 105 frames, 45 held frames!).
        subprocess.run([
            ffmpeg, "-y", "-v", "error",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=2",
            "-c:v", "mjpeg", "-q:v", "5", str(sess / "frames.mjpg"),
        ], check=True)
        subprocess.run([
            ffmpeg, "-y", "-v", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-ac", "2", "-f", "f32le", str(sess / "mix.f32"),
        ], check=True)

        # Create a 4s silent 16kHz mono voice.wav to verify silent-mic detection & flagging
        with wave.open(str(sess / "voice.wav"), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(struct.pack("<h", 0) * (16000 * 4))

        meta = {
            "sessionId": sess.name,
            "mode": "full",
            "gameExit": 0,
            "reason": "F9",
            "fps": 30,
            "frames": 60,
            "elapsedMs": 3500,
            "sampleRate": 48000,
            "audioDropped": 0,
            "videoStartUnixMs": start_unix,
            "micStartUnixMs": start_unix - 200,
            "micEndedEarly": False,
            "micDeviceUid": "BuiltInMicrophoneDevice",
            "micDeviceName": "Test Silent Mic",
            "projectName": "Sample Game",
        }
        with (sess / "review.log").open("w", encoding="utf-8") as log:
            run_session.encode(sess, meta, log)

        check((sess / "screen.mp4").is_file(), "encode() produces verified screen.mp4")
        check((sess / "game.flac").is_file() and (sess / "mic.wav").is_file(), "encode() preserves separate game.flac and mic.wav")
        check(meta["tailHoldFrames"] == 45, f"encode() holds missing tail frames ({meta['tailHoldFrames']})")
        check(meta["micDb"] < -80.0, f"encode() detects silent mic ({meta['micDb']} dB)")
        meta["actions"] = 2
        issues = run_session.recording_issues(meta)
        check("check microphone" in issues, f"recording_issues flags silent mic ({issues})")
        check(any("last video frame held" in i for i in issues), f"recording_issues flags held tail ({issues})")
        (sess / "recording.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")

        # 2. Write generic_events.jsonl (no custom events.jsonl!) and verify pick_moments + cut_clips
        events = [
            {"type": "header", "schema": 1, "sessionId": sess.name, "startUnixMs": start_unix, "startIso": "2026-12-19T15:00:00", "game": "Sample Game", "engine": "4.6.0", "build": "editor", "generic": True},
            {"t": 200, "type": "scene-enter", "scene": "Level1", "file": "res://level1.tscn"},
            {"t": 900, "type": "input", "action": "jump", "down": True, "device": "key"},
            {"t": 1500, "type": "marker", "n": 1, "source": "key", "scene": "Level1", "mode": "playing"},
            {"t": 2400, "type": "frame-spike", "gapMs": 82.5, "workMs": 35.0, "physicsSteps": 2, "physicsMs": 14.0, "processMs": 21.0, "readbackMs": 1.5, "videoWriteMs": 0.8, "captureProcessMs": 0.2, "scene": "Level1", "mode": "playing"},
            {"t": 3400, "type": "session-end", "reason": "F9"},
        ]
        (sess / "generic_events.jsonl").write_text("\n".join(json.dumps(r) for r in events) + "\n", encoding="utf-8")

        r1 = subprocess.run([sys.executable, str(TOOLS / "pick_moments.py"), str(sess)], capture_output=True, text=True)
        check(r1.returncode == 0, "pick_moments.py works with generic_events.jsonl")
        picked = json.loads((sess / "moments.json").read_text(encoding="utf-8"))
        check(len(picked["moments"]) == 1 and "marker" in picked["moments"][0]["kinds"], "pick_moments selects marker + frame-spike window")

        r2 = subprocess.run([sys.executable, str(TOOLS / "cut_clips.py"), str(sess)], capture_output=True, text=True)
        check(r2.returncode == 0, "cut_clips.py generates clips, frames, and report.md")
        report = (sess / "report.md").read_text(encoding="utf-8")
        check("Sample Game Playtest" in report, "report.md uses project name dynamically")
        check("WARNING: SILENT OR MUTED" in report, "report.md highlights silent mic warning")
        check("—" not in report, "report.md uses plain dashes without em dashes")
        clips = json.loads((sess / "clips.json").read_text(encoding="utf-8"))
        check(len(clips["moments"]) == 1 and clips["moments"][0]["clip"] and len(clips["moments"][0]["frames"]) == 3, "cut_clips produces mp4 clip and 3 stills")


def test_voice_in_the_video():
    """The voice has to line up with the video, and only real dropouts may be called dropouts."""
    if not shutil.which("ffmpeg"):
        print("SKIP: voice tests (ffmpeg not installed)")
        return
    rate, start = 16000, 1_766_180_000_000

    def tone(n):
        return struct.pack("<hh", 6000, -6000) * (n // 2)

    def fade(n):  # A word that dies away, like any normal pause.
        return b"".join(struct.pack("<h", int((6000 if i % 2 else -6000) * (1 - i / n))) for i in range(n))

    holes = (tone(1600) + bytes(2 * 160)) * 15
    pauses = (tone(800) + fade(800) + bytes(2 * 160) + fade(800)[::-1][: 2 * 800]) * 12
    for name, sound, trim_ms, want_gaps, want_issue in (
        ("steady", tone(rate * 3), 0, 0, None),
        ("late start", bytes(2 * rate // 2) + tone(rate * 3), 500, 0, None),
        ("holes", holes + tone(rate), 0, 15, "frequent mic gaps"),
        ("pauses", pauses + tone(rate), 0, 0, None),
        ("cut short", tone(rate), 0, 0, "mic audio short"),
    ):
        with tempfile.TemporaryDirectory(prefix="playtest-voice-") as tmp:
            sess = Path(tmp)
            subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2", "-c:v", "mjpeg", str(sess / "frames.mjpg")], check=True)
            (sess / "mix.f32").write_bytes(struct.pack("<ff", 0.1, -0.1) * 96000)
            with wave.open(str(sess / "voice.wav"), "wb") as w:
                w.setparams((1, 2, rate, 0, "NONE", None))
                w.writeframes(sound)
            meta = {"sampleRate": 48000, "frames": 60, "fps": 30, "elapsedMs": 2000, "videoStartUnixMs": start, "micStartUnixMs": start - trim_ms,
                    "micEndedEarly": False, "audioDropped": 0, "actions": 5, "mode": "full", "gameExit": 0, "reason": "F9"}
            with (sess / "review.log").open("w") as log:
                run_session.encode(sess, meta, log)
            issues = run_session.recording_issues(meta)
            check(meta["micGaps"] == want_gaps and (issues == [] if want_issue is None else len(issues) == 1 and want_issue in issues[0]), f"voice, {name}: {meta['micGaps']} dropouts, {issues}")
            if trim_ms:
                with wave.open(str(sess / "mic.wav"), "rb") as w:
                    first = struct.unpack("<h", w.readframes(1))[0]
                check(abs(first) > 1000, "a microphone that opened early is trimmed to where the video starts")


def test_any_games_events():
    """A farming game with events of its own. Nothing in the tools knows about any of these."""
    with tempfile.TemporaryDirectory(prefix="playtest-farm-") as tmp:
        folder = Path(tmp)
        rows = [{"type": "header", "startUnixMs": 1000, "game": "Moon Farmer"},
                {"t": 100, "type": "scene-enter", "scene": "Farm", "file": "res://farm.tscn"},
                {"t": 4000, "type": "level-up", "scene": "Farm", "level": 2},
                {"t": 4500, "type": "save", "slot": "", "tags": []},
                {"t": 5000, "type": "villager-line", "text": "Nice turnips"},
                {"t": 9000, "type": "death", "scene": "Mine", "cause": {"kind": "enemy", "by": "slime"}},
                {"t": 9500, "type": "death"}]
        rows += [{"t": 6000 + i * 50, "type": "water-crop", "n": i} for i in range(40)]
        (folder / "events.jsonl").write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
        (folder / "recording.json").write_text(json.dumps({"seconds": 12}), encoding="utf-8")
        for tool in ("pick_moments.py", "cut_clips.py"):
            r = subprocess.run([sys.executable, str(TOOLS / tool), str(folder)], capture_output=True, text=True)
            check(r.returncode == 0, f"{tool} reads another game's events {r.stderr[-300:]}")
        report = (folder / "report.md").read_text(encoding="utf-8")
        timeline = report[report.index("## Timeline"):report.index("## Moments")]
        check("level-up: scene=Farm, level=2" in timeline and 'villager-line: "Nice turnips"' in timeline and "| save\n" in timeline, "its own events are on the timeline, without blank details")
        check("water-crop" not in timeline and "water-crop x40" in report and "water-crop 40" in report, "and very common ones are counted instead")
        check("DEATH in Mine: enemy slime" in report and "died in Mine: enemy slime" in report and "?" not in report.split("## Session")[1], "with no blanks where it left something out")
        check(not re.search(r"\b(room|claw|puzzle)", report, re.I), "and no words from anyone else's game")


def test_moments_stay_apart():
    """Two comments with small slowdowns in between used to come out as one clip of the whole playtest."""
    sys.path.insert(0, str(TOOLS))
    import pick_moments
    rows = [{"t": t * 1000, "type": "frame-spike", "gapMs": 90} for t in (7.8, 29.0, 34.0, 41.1)]
    talk = [{"start": 5.1, "end": 11.0, "text": "let's go"}, {"start": 22.6, "end": 30.0, "text": "that box was in the way"}]
    found = pick_moments.merge(pick_moments.anchors(rows, talk, 0.0), 45.0)
    spans = [(round(w["start"], 1), round(w["end"], 1), sorted({r["type"] for r in w["reasons"]})) for w in found]
    check([s[2] for s in spans] == [["frame-spike", "talk"], ["frame-spike", "talk"], ["frame-spike"], ["frame-spike"]] and spans[1][:2] == (19.6, 33.0),
          f"each comment gets its own moment {spans}")


def test_readme_settings():
    """People copy this, so Godot has to be able to read it."""
    godot = find_godot()
    if not godot:
        return
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="playtest-readme-") as tmp:
        proj = Path(tmp)
        shutil.copytree(ADDON, proj / "addons/godot_playtest")
        (proj / "project.godot").write_text("config_version=5\n", encoding="utf-8")
        (proj / "playtest.cfg").write_text(readme.split("```ini\n")[1].split("```")[0], encoding="utf-8")
        (proj / "t.gd").write_text('extends SceneTree\nfunc _init() -> void:\n\tprint("CFG ", JSON.stringify(load("res://addons/godot_playtest/playtest_config.gd").load_project_config()))\n\tquit()\n', encoding="utf-8")
        r = subprocess.run([godot, "--headless", "--path", tmp, "--script", "t.gd"], capture_output=True, encoding="utf-8", timeout=60, env=dict(os.environ, HOME=tmp))
        line = next((x for x in r.stdout.splitlines() if x.startswith("CFG ")), "CFG {}")
        cfg = json.loads(line[4:])
        check(cfg.get("project_name") == "My Game" and cfg.get("quick_seconds") == 45 and cfg.get("pre_check_script") == "res://tools/before_playtest.py", f"Godot reads the settings shown in the README {r.stderr[-200:]}")


def test_godot_script_compile():
    godot = find_godot()
    if not godot:
        print("SKIP: Godot compile test (Godot binary not found)")
        return

    with tempfile.TemporaryDirectory(prefix="playtest-godot-") as tmp:
        proj = Path(tmp)
        (proj / "project.godot").write_text(
            'config_version=5\n\n[application]\nconfig/name="PluginTest"\n\n[editor_plugins]\nenabled=PackedStringArray("res://addons/godot_playtest/plugin.cfg")\n',
            encoding="utf-8",
        )
        shutil.copytree(ADDON, proj / "addons" / "godot_playtest")
        # Compile-check every GDScript in addons/godot_playtest via --check-only or script loader
        checker = proj / "_check_scripts.gd"
        gd_files = sorted(p.relative_to(proj).as_posix() for p in (proj / "addons" / "godot_playtest").rglob("*.gd"))
        lines = ["extends SceneTree", "func _init() -> void:", "\tvar ok := true"]
        for rel in gd_files:
            lines.append(f'\tvar s_{abs(hash(rel))} = load("res://{rel}")')
            lines.append(f'\tif s_{abs(hash(rel))} == null: push_error("Failed to load res://{rel}"); ok = false')
        lines.append("\tquit(0 if ok else 1)")
        checker.write_text("\n".join(lines) + "\n", encoding="utf-8")

        env = dict(os.environ, HOME=tmp)
        r = subprocess.run([godot, "--headless", "--path", str(proj), "--script", str(checker)], capture_output=True, text=True, env=env, timeout=60)
        combined = (r.stdout + "\n" + r.stderr).strip()
        has_script_err = "SCRIPT ERROR:" in combined or "Parse Error:" in combined
        check(r.returncode == 0 and not has_script_err, f"All {len(gd_files)} GDScript files compile cleanly in Godot")
        if r.returncode != 0 or has_script_err:
            print(combined[-1500:])

        # Verify capture_host.tscn exits promptly on stop file even in headless mode (no frame_post_draw)
        (proj / "main.tscn").write_text('[gd_scene format=3]\n[node name="DummyGame" type="Node"]\n', encoding="utf-8")
        sess = proj / "playtests" / "20261219-160000-1-1"
        sess.mkdir(parents=True)
        (sess / "pending").touch()
        (sess / "stop").touch()
        r2 = subprocess.run([
            godot, "--headless", "--path", str(proj),
            "--scene", "res://addons/godot_playtest/runtime/capture_host.tscn",
            "--", "--record-playtest",
            "--playtest-session=20261219-160000-1-1",
            f"--playtest-out={sess}",
            "--playtest-scene=res://main.tscn",
            "--playtest-limit=10", "--playtest-mic=off",
        ], capture_output=True, text=True, env=env, timeout=15)
        check(r2.returncode == 0 and (sess / "generic_events.jsonl").is_file(), "capture_host.tscn honors stop file before first draw")


def main():
    test_mac_mic()
    test_hear_yourself_cut()
    test_any_mic()
    test_own_speech_tool()
    test_preflight()
    test_synthetic_pipeline()
    test_voice_in_the_video()
    test_any_games_events()
    test_moments_stay_apart()
    test_readme_settings()
    test_godot_script_compile()
    print(f"\nResult: {total - len(failures)}/{total} checks passed.")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())

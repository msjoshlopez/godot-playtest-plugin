#!/usr/bin/env python3
"""Cross-project playtest recorder and pre-flight helper for Godot Playtest Studio.

Modes:
  1. --preflight: compiles/caches mac_mic on macOS, lists audio inputs, checks ffmpeg/whisper/disk, prints JSON.
  2. --mic-test:  runs a short verification recording on the selected macOS mic and writes JSON result.
  3. Default:     captures video + game audio + selected microphone, encodes screen.mp4, transcribes speech,
                  picks highlight moments, cuts clips/stills, and writes report.md.
"""
import argparse
import array
import hashlib
import json
import math
import os
import platform
import re
import shutil
import subprocess as sp
import sys
import time
import traceback
import wave
from pathlib import Path

try:
    import fcntl
except ImportError:
    fcntl = None

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import transcribe as _transcribe  # noqa: E402

IS_MAC = platform.system() == "Darwin"
IS_WIN = platform.system() == "Windows"
# Where installers put things. Looking there means a fresh install works without restarting Godot.
if IS_WIN:
    os.environ["PATH"] += os.pathsep + str(Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft/WinGet/Links")
else:
    os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "/usr/bin:/bin")

FF = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error"]
MIC_RATE = 16000
MIC_CLOCK = f"asetpts=PTS-STARTPTS,aresample={MIC_RATE}:async=1:min_hard_comp=0.005:first_pts=0"


def now_ms():
    return time.time_ns() // 1_000_000


def write_json(path, data):
    path = Path(path)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    tmp.replace(path)


def status(out, message, **details):
    write_json(Path(out) / "status.json", {"message": message, **details})


def cache_dir():
    if IS_MAC:
        base = Path.home() / "Library/Caches/godot-playtest"
    elif IS_WIN:
        base = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData/Local")) / "godot-playtest"
    else:
        base = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "godot-playtest"
    base.mkdir(parents=True, exist_ok=True)
    return base


def ensure_mac_mic_bin(log=None):
    """Compile and cache mac_mic.swift into a fast native binary on macOS."""
    if not IS_MAC:
        return ""
    src = HERE / "mac_mic.swift"
    if not src.is_file():
        return ""
    swiftc = shutil.which("swiftc") or ("/usr/bin/swiftc" if Path("/usr/bin/swiftc").exists() else None)
    if not swiftc:
        return ""
    digest = hashlib.sha256(src.read_bytes()).hexdigest()[:10]
    cdir = cache_dir()
    target = cdir / f"mac_mic-{digest}"
    if target.is_file() and os.access(target, os.X_OK):
        return str(target)
    tmp = cdir / f"mac_mic-{digest}.{os.getpid()}.tmp"
    res = sp.run([swiftc, "-O", "-suppress-warnings", str(src), "-o", str(tmp)], capture_output=True, text=True)
    if res.returncode != 0 or not tmp.is_file():
        tmp.unlink(missing_ok=True)
        if log:
            print("mac_mic compile failed:", res.stderr, file=log)
        return ""
    os.chmod(tmp, 0o755)
    os.replace(tmp, target)
    for old in cdir.glob("mac_mic-*"):
        if old != target and not old.name.endswith(".tmp"):
            try:
                old.unlink()
            except OSError:
                pass
    return str(target)


def run_preflight(args):
    out_dir = Path(args.output_dir)
    check_path = out_dir if out_dir.exists() else Path(args.project_root)
    free_gb = -1.0
    try:
        free_gb = round(shutil.disk_usage(check_path).free / (1024 ** 3), 2)
    except OSError:
        pass

    ff = bool(_transcribe.find_tool("ffmpeg"))
    fp = bool(_transcribe.find_tool("ffprobe"))
    # Some builds leave out the H.264 encoder, which would only show up after a whole recording.
    makes_video = ff and "libx264" in sp.run(FF[:1] + ["-hide_banner", "-encoders"], capture_output=True, text=True).stdout

    mac_bin = ensure_mac_mic_bin() if IS_MAC else ""
    mic_report = {}
    if mac_bin:
        r = sp.run([mac_bin, "devices"], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            try:
                mic_report = json.loads(r.stdout)
            except json.JSONDecodeError:
                mic_report = {}

    payload = {
        "platform": platform.system(),
        "macMicBin": mac_bin,
        "ffmpeg": ff and fp and makes_video,
        "transcriber": _transcribe.find_engine(args.whisper_model or None, args.project_root),
        "diskFreeGb": free_gb,
        "mic": mic_report,
    }
    if args.out_json:
        write_json(args.out_json, payload)
    print(json.dumps(payload, indent=2))
    return 0


def run_mic_test(args):
    """Record a few seconds of voice for Hear yourself, the same way a playtest records it.

    The mic opens right away in a folder named after --out-wav. With --wait-for-go, only sound after
    the time written in that folder's "go" file is kept, so a countdown and its beep stay out of it.
    """
    out_json = Path(args.out_json)

    def fail(why):
        write_json(out_json, {"ok": False, "error": why})
        return 1

    mac_bin = args.mac_mic_bin or ensure_mac_mic_bin()
    if not mac_bin or not Path(mac_bin).is_file():
        return fail("mac_mic helper binary is unavailable.")
    work = Path(args.out_wav).with_suffix("")
    work.mkdir(parents=True, exist_ok=True)
    for old in ("voice-start", "go", "mic-live.json", "voice.wav"):
        (work / old).unlink(missing_ok=True)
    pending = work / "pending"
    pending.touch()
    cmd = [mac_bin, "record", "--dir", str(work), "--owner", str(os.getpid()), "--live-every", "0.05"]
    if args.device:
        cmd += ["--device", args.device]
    proc = sp.Popen(cmd, stdout=sp.DEVNULL, stderr=sp.PIPE, text=True)

    def stamp(name, wait_s):
        """The time in ms that a file holds, once it's there. None if the mic quits or time runs out."""
        deadline = time.monotonic() + wait_s
        while time.monotonic() < deadline and proc.poll() is None:
            try:
                text = (work / name).read_text().strip()
            except OSError:
                text = ""
            if len(text) >= 13:
                return int(text)
            time.sleep(0.02)
        return None

    try:
        heard_from = stamp("voice-start", 15.0)
        keep_from = stamp("go", 30.0) if args.wait_for_go and heard_from else heard_from
        if keep_from is None:
            return fail("The microphone didn't start in time.")
        until = keep_from + int(args.seconds * 1000)
        while now_ms() < until + 200 and proc.poll() is None:  # The last bit of sound arrives late.
            time.sleep(0.02)
    finally:
        pending.unlink(missing_ok=True)
        try:
            err = proc.communicate(timeout=5)[1]
        except sp.TimeoutExpired:
            proc.kill()
            err = proc.communicate()[1]
    if not (work / "voice.wav").is_file():
        return fail((err or "Mic test failed.").strip()[-300:])

    with wave.open(str(work / "voice.wav"), "rb") as src:
        rate = src.getframerate()
        src.setpos(min(src.getnframes(), max(0, keep_from - heard_from) * rate // 1000))
        sound = src.readframes(int(args.seconds * rate))
    if not sound:
        return fail("The microphone stopped sending sound.")
    with wave.open(args.out_wav, "wb") as dst:
        dst.setnchannels(1)
        dst.setsampwidth(2)
        dst.setframerate(rate)
        dst.writeframes(sound)
    loudest = max(abs(v) for v in array.array("h", sound))
    write_json(out_json, {
        "ok": True,
        "seconds": round(len(sound) / 2 / rate, 2),
        "peakDb": round(max(-96.0, 20 * math.log10(max(loudest, 1) / 32768)), 1),
    })
    return 0


def run_pre_check(script_path, out, when):
    if not script_path:
        return True
    p = Path(script_path)
    if not p.is_file():
        return True
    with (out / f"processes-{when}.json").open("w", encoding="utf-8") as receipt:
        return sp.run([sys.executable, str(p)], stdout=receipt).returncode == 0


def stop_mic(mic, native=False):
    if mic and mic.poll() is None:
        if not native:
            mic.terminate()
        try:
            mic.wait(timeout=4)
        except sp.TimeoutExpired:
            mic.kill()
            mic.wait()


def start_mac_mic(out, device_uid, log):
    mac_bin = ensure_mac_mic_bin(log)
    if not mac_bin:
        return None, None
    cmd = [mac_bin, "record", "--dir", str(out), "--owner", str(os.getpid())]
    if device_uid:
        cmd += ["--device", device_uid]
    proc = sp.Popen(cmd, stdout=log, stderr=log)
    ready = out / "voice-start"
    deadline = time.monotonic() + 45
    try:
        while proc.poll() is None:
            if (out / "stop").exists():
                raise RuntimeError("Recording cancelled.")
            if ready.is_file():
                text = ready.read_text(encoding="utf-8").strip()
                if text:
                    return proc, int(text)
            if time.monotonic() >= deadline:
                raise RuntimeError("Microphone did not start. Check microphone access or turn it off.")
            time.sleep(0.025)
        if proc.returncode == 3:
            raise RuntimeError("Allow microphone access in Mac Privacy & Security -> Microphone, or turn the mic off.")
        print(f"mac_mic exited with code {proc.returncode}; falling back to FFmpeg.", file=log)
        return None, None
    except BaseException:
        stop_mic(proc, native=False)
        raise


def _discover_windows_dshow_mic():
    """Find the first DirectShow audio input device name on Windows via ffmpeg."""
    r = sp.run(
        ["ffmpeg", "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy"],
        capture_output=True,
        text=True,
    )
    for line in (r.stderr or "").splitlines():
        if "(audio)" in line:
            m = re.search(r'"([^"]+)"', line)
            if m:
                return m.group(1)
    return ""


def start_ffmpeg_mic(out, device_uid, max_seconds, log):
    raw = out / "voice.pcm"
    clean_uid = "" if device_uid in ("", "Default") else device_uid
    if IS_MAC:
        inp = ["-f", "avfoundation", "-i", "none:default"]
    elif IS_WIN:
        dev_name = clean_uid or _discover_windows_dshow_mic()
        if not dev_name:
            raise RuntimeError("No Windows DirectShow microphone found. Select a specific mic or turn mic recording off.")
        inp = ["-f", "dshow", "-i", f"audio={dev_name}"]
    else:
        dev = clean_uid or "default"
        inp = ["-f", "pulse", "-i", dev]
    cmd = (
        FF + ["-thread_queue_size", "512"] + inp
        + ["-t", str(max_seconds + 100), "-ac", "1", "-af", MIC_CLOCK, "-flush_packets", "1", "-f", "s16le", str(raw)]
    )
    proc = sp.Popen(cmd, stdout=log, stderr=log)
    stop = out / "stop"
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline and proc.poll() is None:
        if stop.exists():
            stop_mic(proc, native=False)
            raise RuntimeError("Recording cancelled.")
        if raw.exists() and raw.stat().st_size > 0:
            mic_start = now_ms() - round(raw.stat().st_size * 500 / MIC_RATE)
            return proc, mic_start
        time.sleep(0.025)
    stop_mic(proc, native=False)
    raise RuntimeError("Could not capture microphone audio. Check OS microphone permissions or turn the mic off.")


def capture(out, args, log):
    mic = None
    mic_start = None
    backend = None
    native = False
    voice = args.mic == "on"
    quick = args.mode == "quick"
    limit_s = args.quick_seconds if quick else args.max_seconds
    stop = out / "stop"
    try:
        if voice:
            status(out, "Opening microphone. Allow OS permission if prompted...", phase="microphone")
            if IS_MAC:
                mic, mic_start = start_mac_mic(out, args.mic_device, log)
                if mic is not None:
                    native = True
                    backend = "mac_mic"
            if mic is None:
                mic, mic_start = start_ffmpeg_mic(out, args.mic_device, limit_s, log)
                backend = "ffmpeg"
        if stop.exists():
            raise RuntimeError("Recording cancelled.")

        status(out, "Recording live. Press F8 or L3 to mark a moment. Press F9 or close the game to finish.", phase="recording")
        cmd = [
            args.godot,
            "--path", args.project_root,
            "--scene", "res://addons/godot_playtest/runtime/capture_host.tscn",
            "--",
            "--record-playtest",
            "--playtest-session=" + out.name,
            "--playtest-out=" + str(out),
            "--playtest-fps=" + str(args.fps),
            "--playtest-size=" + f"{args.width}x{args.height}",
            "--playtest-limit=" + str(limit_s),
            "--playtest-mic=" + ("on" if voice else "off"),
        ]
        if args.main_scene:
            cmd.append("--playtest-scene=" + args.main_scene)
        if quick:
            cmd.append("--quick")

        start = now_ms()
        with (out / "game.log").open("w", encoding="utf-8") as game_log:
            game = sp.Popen(cmd, stdout=game_log, stderr=game_log)
            try:
                code = game.wait(timeout=limit_s + 120)
            except sp.TimeoutExpired:
                stop.touch()
                try:
                    game.wait(timeout=5)
                except sp.TimeoutExpired:
                    game.terminate()
                    try:
                        game.wait(timeout=3)
                    except sp.TimeoutExpired:
                        game.kill()
                        game.wait()
                raise RuntimeError("The game stopped responding and was closed.")

        mic_dev_name = ""
        live_path = out / "mic-live.json"
        if live_path.is_file():
            try:
                mic_dev_name = json.loads(live_path.read_text(encoding="utf-8")).get("deviceName", "")
            except (OSError, json.JSONDecodeError):
                pass

        return {
            "sessionId": out.name,
            "game": args.godot,
            "mode": args.mode,
            "quickSeconds": args.quick_seconds,
            "gameLaunchUnixMs": start,
            "gameEndUnixMs": now_ms(),
            "gameExit": code,
            "micStartUnixMs": mic_start,
            "micEndedEarly": bool(mic and mic.poll() is not None),
            "micBackend": backend,
            "micDeviceUid": args.mic_device or "",
            "micDeviceName": mic_dev_name,
        }
    finally:
        (out / "pending").unlink(missing_ok=True)
        stop_mic(mic, native)
        run_pre_check(args.pre_check_script, out, "after")


def peak(path, log):
    result = sp.run(
        ["ffmpeg", "-hide_banner", "-nostdin", "-i", str(path), "-vn", "-af", "volumedetect", "-f", "null", "-"],
        capture_output=True,
        text=True,
    )
    match = re.search(r"max_volume: ([\d.-]+) dB", result.stderr)
    if result.returncode or not match:
        print(result.stderr, file=log)
        return -100.0
    return float(match[1])


def mic_gaps(path):
    """Count repeated 5-30 ms exact-zero holes in the final mono PCM WAV."""
    count = 0
    with wave.open(str(path), "rb") as stream:
        tail = b""
        while block := stream.readframes(MIC_RATE * 10):
            data = tail + block
            complete = data.rstrip(b"\0")
            tail = data[len(complete):][:1024]
            count += sum(1 for gap in re.finditer(rb"\x00{160,}", complete) if len(gap[0]) <= 960)
    return count


def encode(out, meta, log):
    fps = meta["fps"]
    missing = round(meta.get("elapsedMs", 0) * fps / 1000) - meta["frames"]
    hold = missing if missing > fps * 0.15 else 0
    meta["tailHoldFrames"] = hold
    movie_frames = meta["frames"] + hold
    if movie_frames <= 0:
        raise RuntimeError("No video frames were captured. See game.log in the session folder.")
    duration = movie_frames / fps

    raw = out / "voice.pcm"
    game = out / "game.flac"
    mic = out / "mic.wav"
    video = out / "screen.mp4"

    def run(ff_args):
        sp.run(FF + [str(x) for x in ff_args], stdout=log, stderr=log, check=True)

    game_length = (out / "mix.f32").stat().st_size / (8 * meta["sampleRate"])
    meta["gameShortByMs"] = max(0, round((duration - game_length) * 1000))
    run(["-f", "f32le", "-ar", str(meta["sampleRate"]), "-ac", "2", "-i", out / "mix.f32",
         "-af", "apad", "-t", str(duration), game])

    meta["micShortByMs"] = None
    if meta["micStartUnixMs"] is not None:
        if meta.get("micBackend") in ("mac_mic", "AVAudioRecorder") and (out / "voice.wav").is_file():
            run(["-i", out / "voice.wav", "-ac", "1", "-ar", str(MIC_RATE), "-f", "s16le", raw])
        trim = max(0.0, (meta["videoStartUnixMs"] - meta["micStartUnixMs"]) / 1000.0)
        available = max(0.0, raw.stat().st_size / (2 * MIC_RATE) - trim) if raw.exists() else 0.0
        meta["micShortByMs"] = max(0, round((duration - available) * 1000))
        if available > 0:
            run(["-f", "s16le", "-ar", str(MIC_RATE), "-ac", "1", "-i", raw,
                 "-af", f"atrim=start={trim},asetpts=PTS-STARTPTS", "-t", str(duration), mic])

    inputs = ["-f", "mjpeg", "-framerate", str(fps), "-i", out / "frames.mjpg", "-i", game]
    if mic.exists():
        inputs += [
            "-i", mic,
            "-filter_complex",
            "[1:a][2:a]amix=inputs=2:weights='0.65 1.5':normalize=0:duration=first,alimiter=level=0[a]",
            "-map", "0:v", "-map", "[a]",
        ]
    else:
        inputs += ["-map", "0:v", "-map", "1:a"]
    if hold:
        inputs += ["-vf", f"tpad=stop_mode=clone:stop={hold}"]
    run(inputs + ["-c:v", "libx264", "-preset", "veryfast", "-crf", "19", "-pix_fmt", "yuv420p",
                  "-c:a", "aac", "-movflags", "+faststart", video])

    streams = json.loads(sp.check_output([
        "ffprobe", "-v", "error", "-show_entries", "stream=codec_type,nb_frames", "-of", "json", str(video),
    ]))["streams"]
    frames = {s["codec_type"]: int(s.get("nb_frames", 0)) for s in streams}
    if frames.get("video") != movie_frames or not frames.get("audio"):
        raise RuntimeError("Movie verification failed. Raw capture tracks were kept in the session folder.")

    meta.update(
        video=video.name,
        mic=mic.exists(),
        seconds=duration,
        micGaps=mic_gaps(mic) if mic.exists() else 0,
        gameDb=peak(game, log),
        micDb=peak(mic, log) if mic.exists() else None,
    )
    for scratch in ("frames.mjpg", "mix.f32", "voice.pcm", "voice.wav", "voice-start"):
        (out / scratch).unlink(missing_ok=True)


def recording_issues(meta):
    issues = []
    if meta["gameExit"] or meta["reason"] not in ("timer", "F9", "stopped", "quit"):
        issues.append(meta["reason"] if not meta["gameExit"] else "game error")
    if meta.get("tailHoldFrames"):
        held = meta["tailHoldFrames"] / meta["fps"]
        issues.append(f"last video frame held for {held:.2f}s")
    quick_target = float(meta.get("quickSeconds", 20)) - 0.2
    if meta["mode"] == "quick" and meta["seconds"] < quick_target:
        issues.append("ended early")
    if (meta["micShortByMs"] or 0) > 150:
        issues.append(f"mic audio short by {meta['micShortByMs'] / 1000:.2f}s")
    elif meta["mic"] and (meta["micDb"] is None or meta["micDb"] < -48 or meta["micEndedEarly"]):
        issues.append("check microphone")
    elif meta["micGaps"] > max(5, meta["seconds"]):
        issues.append("frequent mic gaps")
    if meta["gameShortByMs"] > 150:
        issues.append(f"game audio short by {meta['gameShortByMs'] / 1000:.2f}s")
    elif meta["audioDropped"] or meta["gameDb"] < -60:
        issues.append("check game sound")
    if not meta["actions"]:
        issues.append("no input recorded")
    return issues


def finish(out, game_events, args, meta, log):
    status(out, "Recording stopped. Encoding video, audio, and events...", phase="encoding")
    if game_events.is_file():
        shutil.copyfile(game_events, out / "events.jsonl")
    elif (out / "generic_events.jsonl").is_file():
        shutil.copyfile(out / "generic_events.jsonl", out / "events.jsonl")

    if not (out / "capture.json").is_file():
        raise RuntimeError("The game closed before capture finished. See game.log in the session folder.")

    meta.update(json.loads((out / "capture.json").read_text(encoding="utf-8")))
    git_res = sp.run(["git", "-C", args.project_root, "rev-parse", "HEAD"], capture_output=True, text=True)
    meta["source"] = git_res.stdout.strip() if git_res.returncode == 0 else ""

    encode(out, meta, log)

    actions = marks = 0
    if (out / "events.jsonl").is_file():
        with (out / "events.jsonl").open(encoding="utf-8") as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                except json.JSONDecodeError:
                    continue
                actions += int(event.get("type") == "input" and bool(event.get("down")))
                marks += int(event.get("type") == "marker")

    meta.update(actions=actions, markers=marks)
    write_json(out / "recording.json", meta)
    issues = recording_issues(meta)

    steps = []
    if meta["mic"] and meta["micDb"] is not None and meta["micDb"] >= -48 and _transcribe.find_engine(args.whisper_model or None, args.project_root):
        t_args = [out / "mic.wav", "--project-root", args.project_root, "--language", args.language]
        if args.whisper_model:
            t_args += ["--model", args.whisper_model]
        steps.append(["transcribe.py", *t_args])
    if (out / "events.jsonl").is_file():
        steps.extend([
            ["pick_moments.py", out, "--video-length", str(meta["seconds"])],
            ["cut_clips.py", out],
        ])

    phase = None
    for script, *s_args in steps:
        step_phase = "transcript" if script == "transcribe.py" else "highlights"
        if step_phase != phase:
            phase = step_phase
            status(out, "Building local transcript, highlight clips, and report...", phase=phase, movie=True, **meta)
        if sp.run([sys.executable, str(HERE / script), *[str(a) for a in s_args]], stdout=log, stderr=log).returncode:
            issues.append("see review.log for " + script)

    message = "Saved. Click Play Recording or Open Report."
    transcript = out / "transcript.json"
    if transcript.is_file():
        segments = json.loads(transcript.read_text(encoding="utf-8")).get("segments", [])
        if segments:
            first = segments[0]["text"]
            snippet = first[:65].rstrip() + "..." if len(first) > 66 else first
            message = f'Saved. Heard "{snippet}"'
        else:
            issues.append("no clear speech detected")

    if issues:
        (out / "checks.txt").write_text("\n".join(issues) + "\n", encoding="utf-8")
        message = "Check again  |  " + "  |  ".join(issues[:2])

    status(out, message, done=True, movie=True, **meta)


def run_recording(args):
    if not re.fullmatch(r"[A-Za-z0-9._-]+", args.session):
        raise ValueError("Invalid session ID")
    out_root = Path(args.output_dir)
    out = out_root / args.session
    out.mkdir(parents=True, exist_ok=True)
    with (out / "review.log").open("w", buffering=1, encoding="utf-8") as log, (out_root / ".lock").open("a", encoding="utf-8") as lock:
        try:
            if fcntl is not None:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise RuntimeError("A playtest is already running. Finish that one first.")
            if not _transcribe.find_tool("ffmpeg") or not _transcribe.find_tool("ffprobe"):
                raise RuntimeError("Recording needs ffmpeg. Open Playtest and follow the setup steps.")
            if not run_pre_check(args.pre_check_script, out, "before"):
                raise RuntimeError("Pre-check script reported an already running game build. Close it first.")
            if shutil.disk_usage(out).free < 3 * 1024 ** 3:
                raise RuntimeError("Free at least 3 GB of disk space before recording.")
            (out / "pending").touch()
            meta = capture(out, args, log)
            game_events = Path(args.user_dir) / args.game_events_subdir / args.session / "events.jsonl"
            finish(out, game_events, args, meta, log)
        except Exception as exc:
            traceback.print_exc(file=log)
            message = str(exc) if isinstance(exc, RuntimeError) else "Recording failed. See review.log in the session folder."
            status(out, message, done=True, movie=(out / "screen.mp4").is_file())
            return 1
    return 0


def build_parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--preflight", action="store_true")
    p.add_argument("--mic-test", action="store_true")
    p.add_argument("--project-root", default=str(Path.cwd()))
    p.add_argument("--output-dir", default="playtests")
    p.add_argument("--session", default="")
    p.add_argument("--godot", default="")
    p.add_argument("--user-dir", default="")
    p.add_argument("--mode", choices=("full", "quick"), default="full")
    p.add_argument("--mic", choices=("on", "off"), default="on")
    p.add_argument("--mic-device", default="")
    p.add_argument("--main-scene", default="")
    p.add_argument("--fps", type=int, default=30)
    p.add_argument("--width", type=int, default=1280)
    p.add_argument("--height", type=int, default=720)
    p.add_argument("--quick-seconds", type=int, default=45)
    p.add_argument("--max-seconds", type=int, default=3600)
    p.add_argument("--whisper-model", default="")
    p.add_argument("--language", default="auto")
    p.add_argument("--pre-check-script", default="")
    p.add_argument("--game-events-subdir", default="playtests")
    # --mic-test options
    p.add_argument("--mac-mic-bin", default="")
    p.add_argument("--out-wav", default="")
    p.add_argument("--out-json", default="")
    p.add_argument("--seconds", type=float, default=3.0)
    p.add_argument("--wait-for-go", action="store_true")
    p.add_argument("--device", default="")
    return p


def main():
    args = build_parser().parse_args()
    if args.preflight:
        return run_preflight(args)
    if args.mic_test:
        return run_mic_test(args)
    return run_recording(args)


if __name__ == "__main__":
    sys.exit(main())

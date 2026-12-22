#!/usr/bin/env python3
"""Local speech-to-text helper for Godot Playtest Studio.

Usage:
  python3 transcribe.py <session-dir | video-or-audio file> [--model F] [--project-root DIR] [--out F] [--language en]

Writes transcript.json beside the recording:
  {"segments": [{"start": s, "end": s, "text": ...}], ...} in video seconds.
Uses whisper-cli (whisper.cpp) with a local ggml model or mlx_whisper if someone has them. Otherwise it uses the
plugin's own copy of faster-whisper, which setup_speech.py installs. Nothing is sent anywhere.
"""
import argparse
import array
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODEL_NAME = "ggml-large-v3-turbo.bin"
MEDIA = (".mov", ".mp4", ".m4a", ".wav", ".aiff", ".aif", ".mp3", ".caf")
FRAME_S = 0.05
# Where installers put things. Looking there means a fresh install works without restarting Godot.
if platform.system() == "Windows":
    os.environ["PATH"] += os.pathsep + str(Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft/WinGet/Links")
else:
    os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "/usr/bin:/bin")


def find_tool(name):
    return shutil.which(name) or next(
        (p for p in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}") if Path(p).exists()),
        None,
    )


def model_dirs(project_root=None):
    dirs = []
    if project_root:
        pr = Path(project_root)
        dirs.append(pr / "addons/godot_playtest/models")
    dirs.extend([
        HERE.parent / "models",
        Path.home() / ".cache/godot-playtest/models",
        Path.home() / "Library/Caches/godot-playtest/models",
    ])
    # Deduplicate while preserving priority order
    seen = set()
    unique = []
    for d in dirs:
        try:
            key = str(d.resolve())
        except OSError:
            key = str(d)
        if key not in seen:
            seen.add(key)
            unique.append(d)
    return unique


def find_model(flag=None, project_root=None):
    for given in (flag, os.environ.get("GODOT_PLAYTEST_WHISPER_MODEL")):
        if given:
            p = Path(given).expanduser()
            if p.is_file():
                return p
            if flag and given == flag:
                return None
    for d in model_dirs(project_root):
        cand = d / MODEL_NAME
        if cand.is_file() and cand.stat().st_size > 100_000_000:
            return cand
    for d in model_dirs(project_root):
        if not d.is_dir():
            continue
        found = sorted(d.glob("ggml-*.bin"), key=lambda p: -p.stat().st_size)
        found = [p for p in found if p.stat().st_size > 30_000_000]
        if found:
            return found[0]
    return None


def speech_dir():
    """Where the plugin's own speech to text lives, once someone installs it from the setup screen."""
    if platform.system() == "Darwin":
        base = Path.home() / "Library/Application Support"
    elif platform.system() == "Windows":
        base = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData/Local"))
    else:
        base = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
    return base / "godot-playtest" / "speech"


def speech_python():
    inside = "Scripts/python.exe" if platform.system() == "Windows" else "bin/python"
    return speech_dir() / "python" / inside


def speech_env():
    return {**os.environ, "PYTHONUTF8": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "PIP_DISABLE_PIP_VERSION_CHECK": "1",
            "UV_PYTHON_INSTALL_DIR": str(speech_dir() / "own-python"), "UV_NO_CACHE": "1"}


def find_engine(model_flag=None, project_root=None):
    """What can write down speech here: "whisper-cli", "mlx_whisper", "speech" (the plugin's own) or ""."""
    if find_tool("whisper-cli") and find_model(model_flag, project_root):
        return "whisper-cli"
    if find_tool("mlx_whisper"):
        return "mlx_whisper"
    return "speech" if (speech_dir() / "ready").is_file() and speech_python().is_file() else ""


def to_wav(source, wav):
    """Convert any audio/video source to 16 kHz mono 16-bit PCM WAV."""
    ffmpeg = find_tool("ffmpeg")
    if ffmpeg:
        r = subprocess.run(
            [ffmpeg, "-y", "-v", "error", "-i", str(source), "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(wav)],
            capture_output=True,
            text=True,
        )
        if r.returncode == 0:
            return
        sys.exit("transcribe: ffmpeg could not read the audio: " + r.stderr.strip()[-400:])
    if platform.system() != "Darwin":
        sys.exit("transcribe: this needs ffmpeg. Open Playtest in Godot and follow the setup steps.")
    source_audio = source
    if source.suffix.lower() in (".mov", ".mp4"):
        source_audio = wav.with_suffix(".m4a")
        r = subprocess.run(
            ["avconvert", "--source", str(source), "--output", str(source_audio), "--preset", "PresetAppleM4A", "--replace"],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            sys.exit("transcribe: avconvert could not extract audio: " + (r.stderr or r.stdout).strip()[-400:])
    r = subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(source_audio), str(wav)],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        sys.exit("transcribe: afconvert failed: " + (r.stderr or r.stdout).strip()[-400:])


def find_vad(model):
    found = sorted(model.parent.glob("ggml-silero*.bin")) if model else []
    return found[-1] if found else None


def loudness(wav):
    """dBFS per 50 ms frame of a 16-bit mono WAV."""
    with wave.open(str(wav), "rb") as w:
        rate, n = w.getframerate(), w.getnframes()
        samples = array.array("h", w.readframes(n))
    step = max(1, int(rate * FRAME_S))
    out = []
    for i in range(0, len(samples), step):
        chunk = samples[i:i + step]
        if not chunk:
            break
        rms = math.sqrt(sum(x * x for x in chunk) / len(chunk))
        out.append(20 * math.log10(rms / 32768.0) if rms > 0 else -120.0)
    return out


def gate(segments, wav):
    """Drop hallucinated lines over silence and trim timestamps tightly to real audio energy."""
    db = loudness(wav)
    if not db:
        return segments, None
    floor = sorted(db)[len(db) // 5]
    threshold = max(floor + 12.0, -50.0)
    kept = []
    for seg in segments:
        a, b = int(seg["start"] / FRAME_S), int(math.ceil(seg["end"] / FRAME_S))
        loud = [i for i in range(a, min(b, len(db))) if db[i] >= threshold]
        if not loud:
            continue
        kept.append({
            "start": round(max(seg["start"], loud[0] * FRAME_S - 0.2), 2),
            "end": round(min(seg["end"], (loud[-1] + 1) * FRAME_S + 0.2), 2),
            "text": seg["text"],
        })
    return kept, round(threshold, 1)


def with_whisper_cli(cli, model, wav, language, threads):
    base = wav.with_suffix("")
    vad = find_vad(model)
    if ".en" in model.name:
        language = "en"  # These models only know English.
    cmd = [
        cli, "-m", str(model), "-f", str(wav), "-l", language,
        "-oj", "-of", str(base), "-t", str(threads), "-np", "-ml", "60", "-sow",
        "-mc", "0", "-nf",
    ]
    if vad:
        cmd += ["--vad", "-vm", str(vad)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = base.with_suffix(".json")
    if r.returncode != 0 or not out.exists():
        sys.exit("transcribe: whisper-cli failed: " + (r.stderr or r.stdout).strip()[-600:])
    data = json.loads(out.read_text(encoding="utf-8", errors="replace"))
    segments = []
    for seg in data.get("transcription", []):
        off = seg.get("offsets", {})
        segments.append({
            "start": off.get("from", 0) / 1000.0,
            "end": off.get("to", 0) / 1000.0,
            "text": str(seg.get("text", "")).strip(),
        })
    return segments


def with_mlx(mlx, wav, language, tmp):
    r = subprocess.run(
        [mlx, str(wav), "--output-format", "json", "--output-dir", str(tmp)] + ([] if language == "auto" else ["--language", language]),
        capture_output=True,
        text=True,
    )
    out = Path(tmp) / (wav.stem + ".json")
    if r.returncode != 0 or not out.exists():
        sys.exit("transcribe: mlx_whisper failed: " + (r.stderr or r.stdout).strip()[-600:])
    data = json.loads(out.read_text(encoding="utf-8"))
    return [
        {"start": float(s["start"]), "end": float(s["end"]), "text": str(s["text"]).strip()}
        for s in data.get("segments", [])
    ]


SPEECH_CODE = """
import json, sys, wave
import numpy
from faster_whisper import WhisperModel
wav, model, language, threads, game = sys.argv[1:]
# Its own file reader breaks with some versions of PyAV, so read the sound here.
with wave.open(wav) as w:
    sound = numpy.frombuffer(w.readframes(w.getnframes()), "int16").astype("float32") / 32768
whisper = WhisperModel(model, device="cpu", compute_type="int8", cpu_threads=int(threads))
options = dict(vad_filter=True, word_timestamps=True, condition_on_previous_text=False)
lines, about = whisper.transcribe(sound, language=None if language == "auto" else language, **options)
if about.language == "en":
    # A hint about the topic, or "playtest" comes out as "plate test". It's in English, so it would confuse other languages.
    # Nothing has been written down yet at this point, so starting over costs almost no time.
    lines, _ = whisper.transcribe(sound, language="en", initial_prompt=f"A playtest of the game {game}." if game else "A game playtest.", **options)
# The words know when they were said. A whole line can start early across a pause, or have a long one in the middle,
# so a pause of PAUSE seconds starts a new line.
PAUSE = 3
out = []
for line in lines:
    last = None
    for word in line.words or [line]:
        text = getattr(word, "word", None) or line.text
        if last is None or word.start - last > PAUSE:
            out.append({"start": word.start, "end": word.end, "text": text})
        else:
            out[-1]["text"] += text
        out[-1]["end"] = last = word.end
print(json.dumps([{**l, "text": l["text"].strip()} for l in out]))
"""


def with_speech(wav, language, threads, game=""):
    r = subprocess.run(
        [str(speech_python()), "-c", SPEECH_CODE, str(wav), str(speech_dir() / "model"), language, str(threads), game],
        capture_output=True,
        encoding="utf-8",
        env={**speech_env(), "HF_HUB_OFFLINE": "1"},
    )
    if r.returncode != 0:
        sys.exit("transcribe: faster-whisper failed: " + r.stderr.strip()[-600:])
    return json.loads(r.stdout.strip().splitlines()[-1])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", help="session folder or a video/audio file")
    parser.add_argument("--model")
    parser.add_argument("--project-root")
    parser.add_argument("--out")
    parser.add_argument("--language", default="auto", help="a code such as en or ja. auto works it out")
    parser.add_argument("--game", default="", help="the game's name, which helps it hear the right words")
    parser.add_argument("--threads", type=int, default=max(1, min(8, (os.cpu_count() or 4) - 2)))
    args = parser.parse_args()

    source = Path(args.source)
    if source.is_dir():
        found = next((source / n for n in ("mic.wav", "screen.mp4", "screen.mov", "audio.wav") if (source / n).exists()), None)
        if not found:
            sys.exit(f"transcribe: no audio/video file found in {source}.")
        out = Path(args.out or source / "transcript.json")
        source = found
    else:
        if not source.exists() or source.suffix.lower() not in MEDIA:
            sys.exit(f"transcribe: {source} is not a supported video or audio file.")
        out = Path(args.out or source.with_name("transcript.json"))

    engine = find_engine(args.model, args.project_root)
    if not engine:
        sys.exit("transcribe: speech to text isn't installed. Open Playtest in Godot and click Set up transcripts.")

    with tempfile.TemporaryDirectory(prefix="playtest-transcribe-") as tmp:
        wav = Path(tmp) / "audio.wav"
        to_wav(source, wav)
        if engine == "whisper-cli":
            model = find_model(args.model, args.project_root)
            engine = f"whisper-cli ({model.name})"
            segments = with_whisper_cli(find_tool("whisper-cli"), model, wav, args.language, args.threads)
        elif engine == "mlx_whisper":
            segments = with_mlx(find_tool("mlx_whisper"), wav, args.language, tmp)
        else:
            engine, segments = "faster-whisper", with_speech(wav, args.language, args.threads, args.game)
        heard = len(segments)
        segments, threshold = gate([s for s in segments if s["text"]], wav)

    out.write_text(
        json.dumps(
            {
                "kind": "transcript, video seconds",
                "source": str(source),
                "engine": engine,
                "language": args.language,
                "silenceGate": {"thresholdDb": threshold, "linesFromWhisper": heard, "kept": len(segments)},
                "segments": segments,
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    print(json.dumps({"segments": len(segments), "engine": engine, "out": str(out)}))


if __name__ == "__main__":
    main()

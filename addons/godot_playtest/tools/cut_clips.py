#!/usr/bin/env python3
"""Cut highlight clips and stills and generate a markdown playtest report.

Usage:
  python3 cut_clips.py <session-dir> [--video F] [--moments F] [--no-clips] [--out DIR]

Writes:
  clips/<id>.mp4 (or .mov fallback)
  frames/<id>-1..3.jpg
  report.md
  clips.json
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from pick_moments import cause_of, in_place, where  # noqa: E402

AVTOOLS = HERE / "avtools.swift"
FFMPEG = shutil.which("ffmpeg") or ("/opt/homebrew/bin/ffmpeg" if Path("/opt/homebrew/bin/ffmpeg").exists() else None)
if os.environ.get("PLAYTEST_NO_FFMPEG"):
    FFMPEG = None
COUNTED = {"input", "frame-spike"}  # The report counts these in their own places.
ALWAYS = {"room-enter", "scene-enter", "death", "marker", "stall", "stall-end"}
RARE = 25   # A kind of event that happens more than this isn't a milestone, so it stays off the timeline.
OFTEN = 8   # More than this in one moment, and it's counted instead of listed.


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def video_length(video):
    if FFMPEG:
        probe = shutil.which("ffprobe") or str(Path(FFMPEG).with_name("ffprobe"))
        if Path(probe).exists():
            r = run([probe, "-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", str(video)])
            if r.returncode == 0 and r.stdout.strip():
                return float(r.stdout.strip())
    if Path("/usr/bin/swift").exists():
        r = run(["swift", "-suppress-warnings", str(AVTOOLS), "length", str(video)])
        return float(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip() else None
    return None


def cut(video, start, length, out_stem):
    if FFMPEG:
        out = out_stem.with_suffix(".mp4")
        r = run([
            FFMPEG, "-y", "-v", "error", "-ss", f"{start:.3f}", "-i", str(video), "-t", f"{length:.3f}",
            "-vf", "scale=-2:'min(720,ih)'", "-c:v", "libx264", "-preset", "veryfast", "-crf", "26",
            "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart", str(out),
        ])
        return (out, "ffmpeg") if r.returncode == 0 and out.exists() else (None, "ffmpeg failed: " + r.stderr.strip()[-300:])
    out = out_stem.with_suffix(".mov")
    r = run([
        "avconvert", "--source", str(video), "--output", str(out), "--preset", "Preset1280x720",
        "--start", f"{start:.3f}", "--duration", f"{length:.3f}", "--replace",
    ])
    return (out, "avconvert") if r.returncode == 0 and out.exists() else (None, "avconvert failed: " + (r.stderr or r.stdout).strip()[-300:])


def grab_frames(video, pairs):
    if FFMPEG:
        done = []
        for seconds, path in pairs:
            r = run([
                FFMPEG, "-y", "-v", "error", "-ss", f"{seconds:.3f}", "-i", str(video),
                "-frames:v", "1", "-vf", "scale='min(960,iw)':-2", "-q:v", "4", str(path),
            ])
            if r.returncode == 0 and path.exists():
                done.append(path)
        return done
    if Path("/usr/bin/swift").exists():
        run(["swift", "-suppress-warnings", str(AVTOOLS), "frames", str(video)] + [f"{s:.3f}={p}" for s, p in pairs])
        return [p for _, p in pairs if p.exists()]
    return []


def frame_times(m):
    start, end, at = m["start"], m["end"], m["anchorS"]
    at = min(max(at, start), end)
    before = max(start, at - min(5.0, (at - start) / 2 if at > start else 0))
    after = min(end - 0.05, at + 1.5)
    times = [before, max(start, at - 0.3), max(at, after)]
    return [round(t, 2) for t in times]


def read_rows(path):
    rows, header = [], {}
    if not path.exists():
        return header, rows
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        if row.get("type") == "header":
            header = row
        elif isinstance(row.get("t"), (int, float)):
            rows.append(row)
    return header, rows


def clock(s):
    s = max(0.0, s)
    return f"{int(s // 3600)}:{int(s % 3600 // 60):02d}:{s % 60:04.1f}" if s >= 3600 else f"{int(s // 60)}:{s % 60:04.1f}"


def slow_frames(rows, video_time):
    gaps = [r for r in rows if r["type"] == "frame-spike" and r.get("gapMs", 0) >= 50]
    if not gaps:
        return []
    lines = [
        "", "## Longest frame gaps", "",
        "Up to ten gaps of at least 50 ms, including loading. Times are elapsed milliseconds.",
        "Capture work during the update is included in Process. A dash means the recording lacks that measurement.", "",
        "Video | Where | Mode | Gap | Physics steps | Physics | Process | Video read | Video write | Capture update",
        "--- | --- | --- | --- | --- | --- | --- | --- | --- | ---",
    ]
    for r in sorted(gaps, key=lambda item: -item["gapMs"])[:10]:
        cells = [
            clock(video_time(r)),
            where(r) or "-",
            r.get("mode") or "-",
            f"{r['gapMs']:.2f}",
            str(r.get("physicsSteps", "-")),
        ]
        for key in ("physicsMs", "processMs", "readbackMs", "videoWriteMs", "captureProcessMs"):
            cells.append(f"{r[key]:.2f}" if key in r else "-")
        lines.append(" | ".join(cells))
    return lines


def describe(row):
    """One line about any event, including kinds only this game has."""
    kind = row["type"]
    if kind == "death":
        cause = row.get("cause")
        by = cause_of(row)
        ago = f" (last hit {cause['hitMsAgo']} ms before)" if isinstance(cause, dict) and "hitMsAgo" in cause else ""
        return f"DEATH{in_place(row)}" + (f": {by}" if by else "") + ago
    if kind == "hit" and "health" in row and isinstance(row.get("source"), dict):
        src = row["source"]
        return f"hit: health {row.get('before')} -> {row.get('health')}, {src.get('kind', '')} {src.get('by', '')}".rstrip(" ,")
    if row.get("text"):
        return f'{kind}: "{row["text"]}"'
    parts = [f"{k}={json.dumps(v) if isinstance(v, (dict, list)) else v}" for k, v in row.items() if k not in ("t", "type") and v not in ("", None, [], {})]
    return f"{kind}: " + ", ".join(parts)[:200] if parts else kind


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session")
    parser.add_argument("--video")
    parser.add_argument("--moments")
    parser.add_argument("--no-clips", action="store_true", help="frames and report only")
    parser.add_argument("--out")
    args = parser.parse_args()

    folder = Path(args.session)
    out = Path(args.out or folder)
    moments_path = Path(args.moments or folder / "moments.json")
    if not moments_path.exists():
        sys.exit(f"cut_clips: no {moments_path}. Run pick_moments.py first.")

    picked = json.loads(moments_path.read_text(encoding="utf-8"))
    video = Path(args.video) if args.video else next((folder / n for n in ("screen.mp4", "screen.mov") if (folder / n).exists()), None)
    events_path = Path(picked.get("events", "")) if picked.get("events") and Path(picked.get("events")).exists() else folder / "events.jsonl"
    header, rows = read_rows(events_path)
    talk = []
    if (folder / "transcript.json").exists():
        talk = json.loads((folder / "transcript.json").read_text(encoding="utf-8")).get("segments", [])
    rec = {}
    if (folder / "recording.json").exists():
        rec = json.loads((folder / "recording.json").read_text(encoding="utf-8"))

    offset = float(picked.get("offsetS", 0.0))
    vs = lambda r: offset + r["t"] / 1000.0
    length = video_length(video) if video and video.exists() else None
    (out / "clips").mkdir(parents=True, exist_ok=True)
    (out / "frames").mkdir(parents=True, exist_ok=True)
    tool = "ffmpeg" if FFMPEG else "avconvert + avtools.swift"
    results = []

    for m in picked["moments"]:
        start = max(0.0, m["start"])
        end = min(m["end"], length) if length else m["end"]
        entry = {"id": m["id"], "clip": None, "frames": [], "note": ""}
        if not video or not video.exists():
            entry["note"] = "no video"
        elif length is not None and start >= length:
            entry["note"] = f"past the end of the video ({length:.1f} s)"
        else:
            if not args.no_clips:
                clip, how = cut(video, start, max(0.5, end - start), out / "clips" / m["id"])
                entry["clip"] = str(clip.relative_to(out)) if clip else None
                if not clip:
                    entry["note"] = how
            pairs = [(min(t, (length or t + 1) - 0.05), out / "frames" / f"{m['id']}-{i}.jpg") for i, t in enumerate(frame_times(m), 1)]
            entry["frames"] = [str(p.relative_to(out)) for p in grab_frames(video, pairs)]
            entry["frameTimes"] = [round(t, 2) for t, _ in pairs]
        results.append(entry)

    project_label = rec.get("projectName") or header.get("game") or "Playtest"
    lines = [f"# {project_label} Playtest {picked.get('sessionId', '')}", ""]
    lines.append(f"- Log: `{events_path}` ({len(rows)} lines). Game {project_label}, {header.get('build', '?')} build, started {header.get('startIso', '?')}.")
    lines.append(f"- Video: `{video}`" + (f" ({clock(length)} long)" if length else "") if video else "- Video: none found")
    lines.append(f"- Video and log lined up: {'yes' if picked.get('aligned') else 'no (assumed to start together)'}; log time 0 is video {offset:+.2f} s.")
    if rec.get("mic"):
        mic_db = rec.get("micDb")
        dev = rec.get("micDeviceName") or rec.get("micDeviceUid") or "default"
        mic_note = f"{mic_db:.1f} dB on `{dev}`" if isinstance(mic_db, (int, float)) else f"on `{dev}`"
        if isinstance(mic_db, (int, float)) and mic_db < -48.0:
            mic_note += " (WARNING: SILENT OR MUTED)"
        lines.append(f"- Microphone: {mic_note}.")
    lines.append(f"- Transcript: {len(talk)} lines" + ("" if talk else " (none)") + f". Clips and frames by {tool}.")
    lines.append("- Picked automatically from the event log and transcript. Clips show places to inspect, not a verdict on fun.")

    counts = Counter(r["type"] for r in rows)
    lines += ["", "## Session at a glance", ""]
    lines.append(", ".join(f"{kind} {n}" for kind, n in counts.most_common(20)) or "no events")
    lines += slow_frames(rows, vs)

    lines += ["", "## Timeline", "", "Video time | What", "--- | ---"]
    for r in rows:
        if r["type"] in ALWAYS or (r["type"] not in COUNTED and counts[r["type"]] <= RARE):
            lines.append(f"{clock(vs(r))} | {describe(r).replace('|', '/')}")

    lines += ["", "## Moments", ""]
    for m, res in zip(picked["moments"], results):
        lines.append(f"### {m['id']}: {', '.join(m['kinds'])} at {clock(m['anchorS'])} ({clock(m['start'])} to {clock(m['end'])}, in {', '.join(m['places']) or 'an unnamed place'})")
        lines.append("")
        for reason in m["reasons"]:
            lines.append(f"- **{reason['type']}** at {clock(reason['atS'])}: {reason['detail']}")
        lines.append(f"- Clip: `{res['clip']}`" if res["clip"] else f"- Clip: none ({res['note'] or 'skipped'})")
        if res["frames"]:
            lines.append("- Frames (" + ", ".join(clock(t) for t in res.get("frameTimes", [])) + "): " + ", ".join(f"`{f}`" for f in res["frames"]))
        inside = [r for r in rows if m["start"] <= vs(r) <= m["end"]]
        pressed = Counter(r["action"] for r in inside if r["type"] == "input" and r.get("down"))
        if pressed:
            lines.append("- Buttons pressed: " + ", ".join(f"{a} x{n}" for a, n in pressed.most_common()))
        said = [s for s in talk if s["end"] >= m["start"] and s["start"] <= m["end"]]
        if said:
            lines += ["", "Player said:", ""]
            lines += [f"> [{clock(s['start'])}] {s['text']}" for s in said]
        kinds = Counter(r["type"] for r in inside if r["type"] not in COUNTED)
        if kinds:
            lines += ["", "Events:", ""]
            lines += [f"- {clock(vs(r))} {describe(r)}" for r in inside if 0 < kinds[r["type"]] <= OFTEN or (r["type"] in ALWAYS)]
            often = [f"{kind} x{n}" for kind, n in kinds.most_common() if n > OFTEN and kind not in ALWAYS]
            if often:
                lines.append("- Often: " + ", ".join(often))
        lines.append("")

    (out / "report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (out / "clips.json").write_text(
        json.dumps({"tool": tool, "video": str(video) if video else None, "videoLengthS": length, "moments": results}, indent=2),
        encoding="utf-8",
    )
    made = sum(1 for r in results if r["clip"])
    frames = sum(len(r["frames"]) for r in results)
    print(json.dumps({"moments": len(results), "clips": made, "frames": frames, "tool": tool, "report": str(out / "report.md")}))


if __name__ == "__main__":
    main()

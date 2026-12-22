#!/usr/bin/env python3
"""Select highlight moments worth clipping from a playtest session.

Usage:
  python3 pick_moments.py <session-dir> [--events F] [--transcript F] [--recording F] [--offset S] [--video-length S] [--out F]

Reads <session-dir>/events.jsonl (or generic_events.jsonl), plus transcript.json and recording.json if present.
Writes moments.json with padded, merged windows for deaths, markers, stalls, frame spikes, and speech stretches.
"""
import argparse
import json
import sys
from pathlib import Path

PAD = {
    "death": (15.0, 4.0),
    "marker": (20.0, 5.0),
    "stall": (0.0, 3.0),
    "frame-spike": (3.0, 2.0),
    "talk": (3.0, 3.0),
}
STALL_LOOKBACK_S = 40.0
MERGE_GAP_S = 2.0
MAX_LEN_S = 120.0
TALK_JOIN_S = 4.0
SPIKE_CLUSTER_S = 2.0
SPIKE_KEEP_GAP_MS = 50.0
SPIKE_KEEP_COUNT = 3
SPIKE_AFTER_LOAD_S = 1.5
PRIORITY = {"death": 0, "marker": 1, "stall": 2, "talk": 3, "frame-spike": 4}


def where(row):
    """Where in the game something happened. Games can say "room", and the built-in log says "scene"."""
    return row.get("room") or row.get("scene") or ""


def in_place(row):
    return f" in {where(row)}" if where(row) else ""


def cause_of(row):
    """What ended a life, however the game says it: {"by": "slime"}, {"cause": "lava"} or {"cause": {"kind": ..., "by": ...}}."""
    cause = row.get("cause", row.get("by", ""))
    if isinstance(cause, dict):
        return " ".join(str(x) for x in (cause.get("kind"), cause.get("by") or cause.get("note")) if x)
    return str(cause)


def read_events(path):
    header, rows, bad = None, [], 0
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                bad += 1
                continue
            if row.get("type") == "header" and header is None:
                header = row
            elif isinstance(row.get("t"), (int, float)):
                rows.append(row)
    if header is None:
        sys.exit(f"pick_moments: {path} has no header line; is it a valid playtest log?")
    return header, rows, bad


def read_transcript(path):
    if not path or not Path(path).exists():
        return []
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    segments = data.get("segments", data if isinstance(data, list) else [])
    out = []
    for seg in segments:
        text = str(seg.get("text", "")).strip()
        if text and not (text.startswith("[") and text.endswith("]")):
            out.append({"start": float(seg["start"]), "end": float(seg["end"]), "text": text})
    return out


def offset_seconds(header, recording_path, forced):
    if forced is not None:
        return float(forced), True
    if recording_path and Path(recording_path).exists():
        rec = json.loads(Path(recording_path).read_text(encoding="utf-8"))
        if rec.get("videoStartUnixMs") and header.get("startUnixMs"):
            return (int(header["startUnixMs"]) - int(rec["videoStartUnixMs"])) / 1000.0, True
    return 0.0, False


def anchors(rows, talk, offset):
    v = lambda t_ms: offset + t_ms / 1000.0
    out = []
    loads = [v(r["t"]) for r in rows if r["type"] in ("room-enter", "scene-enter")]
    for r in rows:
        kind = r["type"]
        if kind == "death":
            at = v(r["t"])
            out.append(("death", at, at - PAD["death"][0], at + PAD["death"][1], f"died{in_place(r)}: {cause_of(r)}".strip(" :")))
        elif kind == "marker":
            at = v(r["t"])
            out.append(("marker", at, at - PAD["marker"][0], at + PAD["marker"][1], f"marker {r.get('n', '')}{in_place(r)} ({r.get('source', '')})"))

    stalls = {}
    for r in rows:
        if r["type"] in ("stall", "stall-end"):
            s = stalls.setdefault(r.get("sinceT"), {"in": in_place(r), "last": r["t"], "played": 0, "by": None})
            s["last"] = r["t"]
            s["played"] = max(s["played"], int(r.get("playedMs", 0)))
            if r["type"] == "stall-end":
                s["by"] = r.get("by")
    for since, s in stalls.items():
        end = v(s["last"])
        start = max(v(since if since is not None else s["last"]), end - STALL_LOOKBACK_S)
        ended = f", ended by {s['by']}" if s["by"] else ", still stuck"
        out.append(("stall", end, start - PAD["stall"][0], end + PAD["stall"][1], f"no progress for {s['played'] / 1000:.0f} s of play{s['in']}{ended}"))

    spikes = [r for r in rows if r["type"] == "frame-spike"]
    cluster = []

    def flush():
        if not cluster:
            return
        at = v(cluster[0]["t"])
        worst = max(max(float(c.get("gapMs", 0)), float(c.get("workMs", 0))) for c in cluster)
        count = sum(1 + int(c.get("skippedSince", 0)) for c in cluster)
        loading = any(0 <= at - e <= SPIKE_AFTER_LOAD_S for e in loads)
        if (worst >= SPIKE_KEEP_GAP_MS and not loading) or count >= SPIKE_KEEP_COUNT:
            end = v(cluster[-1]["t"])
            out.append(("frame-spike", at, at - PAD["frame-spike"][0], end + PAD["frame-spike"][1], f"{count} slow frame(s), worst {worst:.0f} ms{in_place(cluster[0])}"))

    for r in spikes:
        if cluster and (r["t"] - cluster[-1]["t"]) / 1000.0 > SPIKE_CLUSTER_S:
            flush()
            cluster = []
        cluster.append(r)
    flush()

    stretch = None
    for seg in talk:
        if stretch and seg["start"] - stretch["end"] <= TALK_JOIN_S:
            stretch["end"] = seg["end"]
            stretch["lines"] += 1
            continue
        if stretch:
            out.append(("talk", stretch["start"], stretch["start"] - PAD["talk"][0], stretch["end"] + PAD["talk"][1], f"{stretch['lines']} line(s): {stretch['first'][:80]}"))
        stretch = {"start": seg["start"], "end": seg["end"], "lines": 1, "first": seg["text"]}
    if stretch:
        out.append(("talk", stretch["start"], stretch["start"] - PAD["talk"][0], stretch["end"] + PAD["talk"][1], f"{stretch['lines']} line(s): {stretch['first'][:80]}"))
    return out


def merge(items, video_len=None):
    """Join moments that run into each other. Slow frames are everywhere, so they never stretch a moment or join two together."""
    main = join([i for i in items if i[0] != "frame-spike"], video_len)
    alone = []
    for item in items:
        if item[0] == "frame-spike":
            home = next((w for w in main if w["start"] <= item[1] <= w["end"]), None)
            if home:
                home["reasons"].append({"type": item[0], "atS": round(item[1], 2), "detail": item[4]})
            else:
                alone.append(item)
    return sorted(split(main + join(alone, video_len)), key=lambda w: w["start"])


def join(items, video_len):
    items = sorted(items, key=lambda a: a[2])
    windows = []
    for kind, at, start, end, detail in items:
        start = max(0.0, start)
        if video_len:
            end = min(end, video_len)
        reason = {"type": kind, "atS": round(at, 2), "detail": detail}
        if windows and start <= windows[-1]["end"] + MERGE_GAP_S:
            windows[-1]["end"] = max(windows[-1]["end"], end)
            windows[-1]["reasons"].append(reason)
        else:
            windows.append({"start": start, "end": end, "reasons": [reason]})
    return windows


def split(windows):
    out = []
    for w in windows:
        if w["end"] - w["start"] <= MAX_LEN_S:
            out.append(w)
            continue
        pieces = int((w["end"] - w["start"]) // MAX_LEN_S) + 1
        size = (w["end"] - w["start"]) / pieces
        for i in range(pieces):
            a, b = w["start"] + i * size, w["start"] + (i + 1) * size
            reasons = [r for r in w["reasons"] if a <= r["atS"] < b or (i == pieces - 1 and r["atS"] >= b)]
            if reasons:
                out.append({"start": a, "end": b, "reasons": reasons})
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session", help="session folder with events.jsonl")
    parser.add_argument("--events")
    parser.add_argument("--transcript")
    parser.add_argument("--recording")
    parser.add_argument("--offset", type=float)
    parser.add_argument("--video-length", type=float)
    parser.add_argument("--out")
    args = parser.parse_args()

    folder = Path(args.session)
    events = Path(args.events) if args.events else next((folder / n for n in ("events.jsonl", "generic_events.jsonl") if (folder / n).exists()), folder / "events.jsonl")
    if not events.exists():
        sys.exit(f"pick_moments: no {events}.")

    header, rows, bad = read_events(events)
    talk = read_transcript(args.transcript or folder / "transcript.json")
    recording = args.recording or folder / "recording.json"
    offset, aligned = offset_seconds(header, recording, args.offset)
    video_len = args.video_length
    if video_len is None and Path(recording).exists():
        rec_data = json.loads(Path(recording).read_text(encoding="utf-8"))
        video_len = rec_data.get("videoLengthS") or rec_data.get("seconds")

    windows = merge(anchors(rows, talk, offset), video_len)
    moments = []
    for i, w in enumerate(windows, 1):
        w["reasons"].sort(key=lambda r: (PRIORITY.get(r["type"], 9), r["atS"]))
        places = sorted({where(r) for r in rows if where(r) and w["start"] <= offset + r["t"] / 1000.0 <= w["end"]})
        moments.append({
            "id": f"m{i:03d}",
            "start": round(w["start"], 2),
            "end": round(w["end"], 2),
            "lengthS": round(w["end"] - w["start"], 2),
            "anchorS": w["reasons"][0]["atS"],
            "kinds": sorted({r["type"] for r in w["reasons"]}, key=lambda k: PRIORITY.get(k, 9)),
            "reasons": w["reasons"],
            "places": places,
            "gameStartMs": round((w["start"] - offset) * 1000),
            "gameEndMs": round((w["end"] - offset) * 1000),
        })

    counts = {}
    for m in moments:
        for r in m["reasons"]:
            counts[r["type"]] = counts.get(r["type"], 0) + 1

    result = {
        "kind": "playtest moments (picked from event log and transcript)",
        "sessionId": header.get("sessionId"),
        "events": str(events),
        "rows": len(rows),
        "unreadableLines": bad,
        "offsetS": offset,
        "aligned": aligned,
        "transcriptLines": len(talk),
        "reasonCounts": counts,
        "moments": moments,
    }
    out = Path(args.out or folder / "moments.json")
    out.write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(json.dumps({"moments": len(moments), "reasonCounts": counts, "aligned": aligned, "out": str(out)}))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Records a tiny game for real with run_session.py and checks the video, sound, report and transcript.

Usage: python3 real_recording.py <godot> <speech.wav> [play command...]
speech.wav should say "I jumped over the red spikes". The play command plays a wav into the microphone.
Without one, nothing is recorded from the microphone and the wav is only sent to the speech tool.
"""
import json
import subprocess
import sys
import shutil
import tempfile
from contextlib import nullcontext
from pathlib import Path

from real_mic import Talking

ROOT = Path(__file__).resolve().parents[1]
ADDON = ROOT / "addons/godot_playtest"
GAME = '''extends Node2D
var t := 0.0
func _ready() -> void:
	var beep := AudioStreamWAV.new()
	beep.format = AudioStreamWAV.FORMAT_8_BITS
	beep.mix_rate = 8000
	var data := PackedByteArray()
	for i in 8000: data.append(6 if (i / 10) % 2 == 0 else 250)
	beep.data = data
	beep.loop_mode = AudioStreamWAV.LOOP_FORWARD
	beep.loop_end = 8000
	var player := AudioStreamPlayer.new()
	player.stream = beep
	add_child(player)
	player.play()
var bounces := 0
func _process(d: float) -> void:
	t += d
	if int(t) > bounces and bounces < 4:
		bounces += 1
		get_tree().call_group("playtest", "log_event", "bounce", {"count": bounces})
		if bounces == 3:
			get_tree().call_group("playtest", "log_event", "death", {"by": "slime"})
	queue_redraw()
func _draw() -> void:
	draw_rect(Rect2(0, 0, 1280, 720), Color("d9a066"))
	draw_circle(Vector2(640 + 300 * sin(t * 2), 360), 60, Color("8f563b"))
'''
bad = 0


def check(ok, label):
    global bad
    bad += not ok
    print("PASS:" if ok else "FAIL:", label, flush=True)


def said(path):
    return " ".join(s["text"] for s in json.loads(path.read_text(encoding="utf-8"))["segments"]).lower()


def main():
    godot, speech, play = sys.argv[1], Path(sys.argv[2]).resolve(), sys.argv[3:]
    mic = bool(play)
    tmp = Path(tempfile.mkdtemp(prefix="playtest real "))  # The space is on purpose.
    proj = tmp / "Game"
    shutil.copytree(ADDON, proj / "addons/godot_playtest")
    (proj / "main.gd").write_text(GAME, encoding="utf-8")
    (proj / "main.tscn").write_text('[gd_scene load_steps=2 format=3]\n[ext_resource type="Script" path="res://main.gd" id="1"]\n[node name="Main" type="Node2D"]\nscript = ExtResource("1")\n', encoding="utf-8")
    (proj / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Tiny"\nrun/main_scene="res://main.tscn"\n[display]\nwindow/size/viewport_width=1280\nwindow/size/viewport_height=720\n'
        '[rendering]\nrenderer/rendering_method="gl_compatibility"\n', encoding="utf-8")
    subprocess.run([godot, "--headless", "--path", str(proj), "--import"], capture_output=True, timeout=120)
    name = "20261222-120000-1-1"
    out = proj / "playtests" / name
    with Talking(play, speech) if mic else nullcontext():
        r = subprocess.run([
            sys.executable, "-X", "utf8", str(proj / "addons/godot_playtest/tools/run_session.py"),
            "--project-root", str(proj), "--output-dir", str(out.parent), "--session", name, "--godot", godot,
            "--user-dir", str(tmp / "user"), "--mode", "quick", "--quick-seconds", "10",
            "--mic", "on" if mic else "off", "--main-scene", "res://main.tscn", "--language", "en",
        ], capture_output=True, text=True, encoding="utf-8", timeout=300)
    print((r.stdout + r.stderr)[-800:])
    status = json.loads((out / "status.json").read_text(encoding="utf-8"))
    print("status:", status.get("message"), "| issues:", (out / "checks.txt").read_text() if (out / "checks.txt").exists() else "none")
    check(r.returncode == 0, "the recorder finished")
    check((out / "screen.mp4").is_file() and status.get("seconds", 0) > 9, f"it made a video, {status.get('seconds')} s")
    check(status.get("gameDb", -99) > -40, f"with the game's sound, {status.get('gameDb')} dB")
    check((out / "report.md").is_file(), "and a report")
    report = (out / "report.md").read_text(encoding="utf-8") if (out / "report.md").is_file() else ""
    check("bounce: count=2, scene=Main" in report and "DEATH in Main: slime" in report, "with the game's own events in it")
    if mic:
        check(status.get("micDb") is not None and status["micDb"] > -40 and (status.get("micShortByMs") or 0) <= 150, f"and the microphone all the way through, {status.get('micDb')} dB")
    if mic:
        words = said(out / "transcript.json") if (out / "transcript.json").is_file() else "nothing"
        check("jump" in words, f"and a transcript of the microphone: {words}")
    keep = Path("recording")
    keep.mkdir(exist_ok=True)
    for name in ("mic.wav", "screen.mp4", "recording.json", "review.log", "report.md"):
        if (out / name).is_file():
            shutil.copy(out / name, keep)
    shutil.copy(speech, keep / "said.wav")
    if r.returncode or not (out / "screen.mp4").is_file():
        for log in ("review.log", "game.log"):
            print(f"--- {log}\n", (out / log).read_text(encoding="utf-8", errors="replace")[-2500:] if (out / log).exists() else "missing")

    r = subprocess.run([sys.executable, "-X", "utf8", str(ADDON / "tools/transcribe.py"), str(speech), "--out", str(tmp / "said.json"), "--language", "en"], capture_output=True, text=True, encoding="utf-8", timeout=300)
    words = said(tmp / "said.json") if r.returncode == 0 else r.stderr[-800:]
    check("jump" in words, f"the speech tool wrote down: {words}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

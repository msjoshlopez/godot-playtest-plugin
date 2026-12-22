#!/usr/bin/env python3
"""Opens the real Playtest window in the Godot editor and presses its Install buttons. It installs software.

Usage: python3 real_window.py <godot> <folder for the pictures> --really-install [speech.wav play command...]
With a speech file and a command that plays it into the microphone, it checks the microphone buttons too.
"""
import os
import shutil
import subprocess
import sys
import tempfile
from contextlib import nullcontext
from pathlib import Path

from real_mic import Talking

ROOT = Path(__file__).resolve().parents[1]


def main():
    if "--really-install" not in sys.argv:
        sys.exit("This installs software. Add --really-install to go ahead.")
    out = Path(sys.argv[2]).resolve()
    talk = sys.argv[sys.argv.index("--really-install") + 1:]
    out.mkdir(parents=True, exist_ok=True)
    proj = Path(tempfile.mkdtemp(prefix="playtest window ")) / "Game"
    shutil.copytree(ROOT / "addons/godot_playtest", proj / "addons/godot_playtest")
    (proj / "addons/window_check").mkdir()
    shutil.copy(ROOT / "tests/window_check.gd", proj / "addons/window_check/plugin.gd")
    (proj / "addons/window_check/plugin.cfg").write_text('[plugin]\nname="Window check"\ndescription=""\nauthor=""\nversion="1"\nscript="plugin.gd"\n', encoding="utf-8")
    (proj / "main.tscn").write_text('[gd_scene format=3]\n[node name="Main" type="Node2D"]\n', encoding="utf-8")
    (proj / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="Tiny"\nrun/main_scene="res://main.tscn"\nrun/flush_stdout_on_print=true\n[rendering]\nrenderer/rendering_method="gl_compatibility"\n'
        '[editor_plugins]\nenabled=PackedStringArray("res://addons/godot_playtest/plugin.cfg", "res://addons/window_check/plugin.cfg")\n', encoding="utf-8")
    log = out / "editor.log"
    # On GitHub's Windows computers, which have no graphics card, Godot 4.8's editor crashes in about 1 of 3 starts,
    # with or without this plugin (5 of 16 and 6 of 16 on Dec 22, 2026). Only that crash, before the window opens, gets another try.
    for _ in range(6):
        with Talking(talk[1:], Path(talk[0]).resolve()) if talk else nullcontext():
            with log.open("w", encoding="utf-8") as stream:
                editor = subprocess.Popen([sys.argv[1], "--editor", "--rendering-method", "gl_compatibility", "--path", str(proj)],
                                          env={**os.environ, "WINDOW_CHECK_OUT": str(out), "WINDOW_CHECK_TALK": "1" if talk else ""}, stdout=stream, stderr=stream)
                try:
                    editor.wait(float(os.environ.get("WINDOW_CHECK_SECONDS", 1000)))
                except subprocess.TimeoutExpired:
                    editor.kill()
                    print("FAIL: it never finished")
        print("the editor closed with code", editor.returncode)
        if editor.returncode != 0xC000001D or "Playtest button" in log.read_text(encoding="utf-8", errors="replace"):
            break
    sys.path.insert(0, str(ROOT / "addons/godot_playtest/tools"))
    import transcribe
    if (transcribe.speech_dir() / "install.log").is_file():
        shutil.copy(transcribe.speech_dir() / "install.log", out / "speech-install.log")
    said = log.read_text(encoding="utf-8", errors="replace")
    print(said[-9000:])
    return 0 if "Real window: 0 problem(s)" in said else 1


if __name__ == "__main__":
    sys.exit(main())

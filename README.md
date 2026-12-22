# Godot Playtest Studio

A reusable **Godot 4.x Editor plugin** for recording playtests with **live pre-flight microphone verification**, synchronized 30 fps gameplay video, game stereo audio, player voice commentary, local Whisper transcription, highlight clip cutting, and markdown session reports.

Built so you never again finish a 20-minute playtest only to discover your microphone recorded `-91 dB` silence.

## What You Get

- **One-click Playtest button** in the Godot Editor's top bar. It opens a window that says what's happening and puts the next thing to press right under it:
  - **Live voice wave** from the same microphone and the same code that records your voice, so if it moves, you're being recorded. CoreAudio on macOS, ffmpeg on Windows and Linux.
  - **Microphone picker**, plus **Hear yourself**, which counts 3, 2, 1, beeps, records you for three seconds and plays it straight back.
  - **Plain-language mic problems with a fix button**: blocked by macOS privacy, muted or turned all the way down, silent, unplugged, or a built-in mic shut off by a closed laptop lid. If you press start before it has heard your voice, it asks first.
  - **Setup checks** for your controller, game sound, video tools, disk space and transcripts.
  - **Your playtests**: every past recording with a picture, length, marks and warnings, and buttons to watch it, read its report or open its folder.
  - **Mid-recording mic watch**: the game window's title shows `[MIC SILENT!]` or `[MIC MUTED!]` if your mic cuts out during a session.
  - **Setup steps**: if your computer is missing something, it shows what, why, and an Install button.
  - **Copy prompt for AI**: copies a message that tells any AI where the playtest is, what each file holds and what to look for.
- **Matches your editor theme**, light or dark, at any display scale.
- **Zero-config for any Godot 4 game**:
  - Drop `addons/godot_playtest/` into any project and enable **Playtest Studio**.
  - Records `screen.mp4` (game audio + ducked commentary), separate `game.flac` and `mic.wav`, timestamped `transcript.json`, auto-picked highlight `clips/` and `frames/`, and a readable `report.md`.
  - Automatically logs scene changes, input presses, 50+ ms frame spikes, and `F8` / `L3` player bookmarks (`generic_events.jsonl`), while seamlessly upgrading to your game's own custom `user://playtests/<session>/events.jsonl` and `Capture.frame_costs()` hook if present.
- **Optional per-game `res://playtest.cfg`** for the Whisper model path, frame rate, controls hint, and pre-launch checks.

## Install

1. Copy `addons/godot_playtest/` into your Godot 4 project's `addons/` folder.
2. In Godot: **Project -> Project Settings -> Plugins**, enable **Playtest Studio**.
3. Click **Playtest** in the top toolbar. If your computer is missing anything, the window shows what it is, what it's for, and an **Install** button.
4. Talk until it says **Ready to record**, then click **Start playtest** (or **45-second check**).

What it sets up for you:

| | Windows | macOS | Linux |
| --- | --- | --- | --- |
| Runs the recorder | Python, with `winget` | Apple's Command Line Tools | Python, with your package manager |
| Makes the video | ffmpeg, with `winget` | ffmpeg, with Homebrew | ffmpeg, with your package manager |
| Transcripts (optional) | faster-whisper, in its own folder | same | same |

Linux installs know `apt`, `dnf`, `pacman` and `zypper`, and ask for your password in a normal window. Fedora needs RPM Fusion turned on first, and the window links to it. If an install fails, you can copy the command and run it yourself. If you already have `whisper-cli` with a `ggml-*.bin` model, or `mlx_whisper`, it uses that for transcripts.

**What's been tested.** macOS is used daily. Every change runs on clean Windows and Ubuntu computers on GitHub: the installs, the window's own buttons, the live microphone check, **Hear yourself**, and a real recording with a transcript. Those computers use a pretend microphone, so a real one on Windows or Linux hasn't been tried yet. Neither have Fedora, Arch and openSUSE. If something's off on your computer, please open an issue.

## Optional `res://playtest.cfg`

Drop an optional `playtest.cfg` in your project root to change the defaults:

```ini
[playtest]
project_name="My Game"
output_dir="res://playtests"
fps=30
width=1280
height=720
quick_seconds=45
; auto, or a code such as en or ja
language="auto"
controls_hint="Talk and play as usual. Press F8 to mark a moment. Press F9 to finish."
; A whisper.cpp model, if you'd rather use your own
whisper_model="res://models/ggml-large-v3-turbo.bin"
; A Python script to run before and after each recording. If it fails, the recording doesn't start
pre_check_script="res://tools/before_playtest.py"
```

## Add your game's own events

The report always has scene changes, button presses, marks and slow frames. To show deaths, finished levels or anything else, add one line where it happens:

```gdscript
get_tree().call_group("playtest", "log_event", "death", {"by": "slime"})
```

The first word is any name you like, and the details are optional. The time and scene are added for you. It does nothing outside a recording, so you can leave it in your finished game. `death` also gets its own video clip.

**Want an AI to do it?** Click **Add game events** at the bottom of the Playtest window, then **Copy prompt for AI**. It explains how, and asks your AI to show you a list before it changes anything.

<details>
<summary>Writing your own log file instead</summary>

Write one event per line to `user://playtests/<session-id>/events.jsonl` when the game is started with `--record-playtest --playtest-session=<id>`. The first line is a header with the start time in milliseconds, and `t` is milliseconds since then. This replaces the built-in log.

```json
{"type": "header", "startUnixMs": 1766180000000, "game": "My Game"}
{"t": 5200, "type": "level-up", "scene": "Farm", "level": 2}
{"t": 9100, "type": "death", "scene": "Mine", "cause": {"kind": "enemy", "by": "slime"}}
```

While recording, your main scene also has a `Capture` child with `frame_costs() -> Dictionary`, if you want to log what recording costs.

</details>

## Troubleshooting Silent Mics on macOS

- **MacBook lid closed (clamshell mode)**: Apple hardware disconnects `MacBook Pro Microphone` to digital silence (`-91 dB`) whenever the laptop lid is shut. Open the lid or select a USB, webcam, headset, or Continuity (iPhone) mic from the device dropdown.
- **macOS Privacy blocked**: Click **Open Privacy settings** in the Playtest Studio window and allow Godot under **System Settings -> Privacy & Security -> Microphone**.
- **Muted / 0% gain**: Click **Open Sound settings** in the Playtest Studio window and verify the selected mic's input volume is above 0%.

## Running Tests

```bash
python3 tests/test_playtest_plugin.py
```

## License

MIT. See [LICENSE](LICENSE).

# Godot Playtest Studio

A reusable **Godot 4.x Editor plugin** for recording playtests with **live pre-flight microphone verification**, synchronized 30 fps gameplay video, game stereo audio, player voice commentary, local Whisper transcription, highlight clip cutting, and markdown session reports.

Built so you never again finish a 20-minute playtest only to discover your microphone recorded `-91 dB` silence.

## What You Get

- **One-click Playtest toolbar button** in the Godot Editor that opens a native **Pre-Flight Readiness Window**:
  - **Live 20 Hz VU meter** using the exact same CoreAudio + `AVAudioEngine` capture pipeline that records your voice (macOS), plus a Godot-native fallback on Windows/Linux.
  - **Microphone device picker** showing default device, transport type (built-in, USB, Bluetooth, AirPods/Continuity), OS mute state, and input gain.
  - **2-second Test & Playback** button: records 2 seconds from the selected mic and plays it straight back through your speakers/headphones so you can literally hear yourself before playing.
  - **Automatic silence diagnostics**: catches macOS microphone privacy blocks, muted input devices, 0% input gain, and MacBook closed-lid (clamshell) built-in mic disconnect before you start, plus a **Confirm Guard** if you click Start while the meter has never heard your voice.
  - **Live Pre-Flight Checklist**: Microphone, Game Audio output, Gamepad/Keyboard input, `ffmpeg`/`ffprobe`, local Whisper transcription model, and free disk space.
  - **Mid-recording mic watch**: updates the game window title with `[MIC SILENT!]` or `[MIC MUTED!]` if your mic cuts out during a session.
- **Zero-config for any Godot 4 game**:
  - Drop `addons/godot_playtest/` into any project and enable **Playtest Studio**.
  - Records `screen.mp4` (game audio + ducked commentary), separate `game.flac` and `mic.wav`, timestamped `transcript.json`, auto-picked highlight `clips/` and `frames/`, and a readable `report.md`.
  - Automatically logs scene changes, input presses, 50+ ms frame spikes, and `F8` / `L3` player bookmarks (`generic_events.jsonl`), while seamlessly upgrading to your game's own custom `user://playtests/<session>/events.jsonl` and `Capture.frame_costs()` hook if present.
- **Optional per-game `res://playtest.cfg`** for custom quick-preview buttons, Whisper model path, frame rate, and pre-launch checks.

## Quick Install (30 Seconds)

1. Copy `addons/godot_playtest/` into your Godot 4 project's `addons/` folder.
2. In Godot: **Project -> Project Settings -> Plugins**, enable **Playtest Studio**.
3. Make sure `ffmpeg` is installed (`brew install ffmpeg` on macOS).
4. Optional for local voice transcripts: install `whisper-cpp` (`brew install whisper-cpp`) and save a `ggml-*.bin` model (such as `ggml-large-v3-turbo.bin`) in `~/.cache/godot-playtest/models/` or point `whisper_model` at it in `res://playtest.cfg`.
5. Click **Playtest** in the Godot Editor top toolbar, speak into your mic until the VU meter turns green, and click **Start Full Playtest** (or **Start 20-Second Check**).

## Optional `res://playtest.cfg`

Drop an optional `playtest.cfg` in your project root to customize behavior or add one-click saving-off preview buttons:

```ini
[playtest]
project_name = "My Game"
output_dir = "res://playtests"
fps = 30
width = 1280
height = 720
quick_seconds = 20
whisper_model = "res://tools/playtest/models/ggml-large-v3-turbo.bin"
pre_check_script = "res://tools/check_native_test_processes.py"
controls_hint = "Talk and play as usual. Press F8 to mark a moment. Press F9 to finish."

[quick_starts]
boss_arena = { "label": "Boss Arena", "scene": "res://scenes/boss_preview.tscn", "tooltip": "Jump straight into the boss fight (saving off)", "args": ["--arena=1"] }
```

## Optional Game Event Hook

Any game works out of the box with the built-in generic event logger. If your game writes richer domain events (deaths, stalls, room IDs, combat hits) to `user://playtests/<session-id>/events.jsonl` whenever `--record-playtest --playtest-session=<id>` is passed on the user command line, Playtest Studio automatically prefers your rich `events.jsonl` over `generic_events.jsonl` and exposes a `"Capture"` child node with `frame_costs() -> Dictionary` on your active scene.

## Troubleshooting Silent Mics on macOS

- **MacBook lid closed (clamshell mode)**: Apple hardware disconnects `MacBook Pro Microphone` to digital silence (`-91 dB`) whenever the laptop lid is shut. Open the lid or select a USB, webcam, headset, or Continuity (iPhone) mic from the device dropdown.
- **macOS Privacy blocked**: Click **Open Mic Privacy** in the Playtest Studio window and allow Godot under **System Settings -> Privacy & Security -> Microphone**.
- **Muted / 0% gain**: Check **System Settings -> Sound -> Input** and verify the selected mic's input volume is above 0%.

## Running Tests

```bash
python3 tests/test_playtest_plugin.py
```

## License

MIT. See [LICENSE](LICENSE).

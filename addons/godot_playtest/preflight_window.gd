@tool
extends Window
## The Playtest Studio window: check your mic, record, then watch it back.
##
## One stage on the left always says what is happening and holds the one thing to press next.
## Past playtests sit on the right. The microphone is read through the same helper that records it,
## so if the wave moves here, your voice will be in the recording.

signal recording_changed(active: bool)

const PlaytestConfig = preload("res://addons/godot_playtest/playtest_config.gd")
const StudioStyle = preload("res://addons/godot_playtest/studio_style.gd")
const StatusMark = preload("res://addons/godot_playtest/status_mark.gd")
const VoiceWave = preload("res://addons/godot_playtest/voice_wave.gd")
const SetupGuide = preload("res://addons/godot_playtest/setup_guide.gd")
const SessionStore = preload("res://addons/godot_playtest/session_store.gd")
const SessionShelf = preload("res://addons/godot_playtest/session_shelf.gd")
const StudioButton = preload("res://addons/godot_playtest/studio_button.gd")

const BASE_SIZE := Vector2(960, 690)
const MIN_SIZE := Vector2(900, 650)
const POLL_METER_MS := 55
const POLL_SESSION_MS := 250
const POLL_PAD_MS := 600
const VOICE_HEARD_DB := -45.0
const SILENCE_FLOOR_DB := -80.0
const QUIET_WHILE_RECORDING_S := 6
const MIN_FREE_GB := 3.0
const NO_MIC_ID := 9999
const COUNT_FROM := 3
const TALK_SECONDS := 3
const BEEP_CLEAR_MS := 250  # What you hear back starts here, so the beep isn't in it.

const PRIVACY_URL := "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
const SOUND_URL := "x-apple.systempreferences:com.apple.preference.sound?input"

enum Stage { SETUP, GUARD, RECORDING, SAVING, DONE, FAILED, GUIDE }

## Every microphone state: [mark, headline, what to do, fix button]. %s is the microphone's name.
const MIC_WORDS := {
	"scanning": ["work", "Checking your setup", "This takes a second or two.", ""],
	"off": ["done", "Ready to record", "Your voice won't be recorded. Video, game sound and buttons will.", ""],
	"none": ["warn", "No microphone found", "Plug one in and check again, or choose Don't record my voice.", "again"],
	"helper": ["warn", "The mic check can't run", "It needs Apple's Command Line Tools.", "guide"],
	"error": ["warn", "The microphone isn't working", "Unplug it and plug it back in, or choose another one.", "again"],
	"blocked": ["warn", "Godot can't use the microphone yet", "Turn on Godot in Privacy & Security, then come back here.", "privacy"],
	"asking": ["warn", "Allow the microphone", "Click Allow in the message from macOS.", "privacy"],
	"muted": ["warn", "Your microphone is muted", "Unmute %s, or turn up its input volume.", "sound"],
	"lid": ["warn", "The laptop lid is closed", "The built-in mic switches off when it's shut. Open the lid or choose another mic.", "again"],
	"silent": ["warn", "No sound from your microphone", "Look for a mute switch on %s, or choose another one.", "sound"],
	"listening": ["idle", "Say something", "Talk in your normal voice to check %s.", ""],
	"heard": ["done", "Ready to record", "%s can hear you.", ""],
	"counting": ["idle", "Talk after the beep", "Say anything in your normal voice. You'll hear it right back.", ""],
	"testing": ["rec", "Talk now", "Recording for three seconds.", ""],
	"playback": ["done", "Playing it back", "If that sounds like you, you're set.", ""],
	"test_silent": ["warn", "That came back silent", "Look for a mute switch on %s, or choose another one.", "sound"],
	"test_failed": ["warn", "The test didn't record", "Check again, or choose another microphone.", "again"],
	"no_preview": ["idle", "Ready to record", "To check your mic here, turn on Audio > Driver > Enable Input in Project Settings.", ""],
}
## Coming back to the window in one of these states checks again by itself.
const RECHECK_ON_FOCUS := ["none", "helper", "blocked", "asking", "muted", "silent", "lid", "error"]

var _cfg: Dictionary = {}
var _prefs: Dictionary = {}
var _preflight: Dictionary = {}
var _devices: Array[Dictionary] = []
var _python: String = ""

# Setup steps
var _os: String = OS.get_name()
var _have: Dictionary = {}
var _install_pid: int = -1
var _install_id: String = ""
var _install_queue: Array[String] = []
var _install_notes: Dictionary = {}  # What happened to a piece, once its button was pressed.

# Helper processes
var _preflight_pid: int = -1
var _preflight_json_path: String = ""
var _meter_pid: int = -1
var _meter_status_path: String = ""
var _meter_stop_path: String = ""
var _mac_mic_bin: String = ""
var _test_pid: int = -1
var _test_folder: String = ""
var _count_started_ms: int = 0
var _playback_pid: int = -1
var _runner_pid: int = -1

# Live mic check on Windows and Linux
var _fallback_bus_idx: int = -1
var _fallback_capture: AudioEffectCapture = null
var _fallback_player: AudioStreamPlayer = null
var _prev_input_device: String = ""

# Live state
var _stage: Stage = Stage.SETUP
var _mic: String = "scanning"
var _heard_voice: bool = false
var _hold_mic_until_ms: int = 0
var _meter_started_ms: int = 0
var _last_meter_poll: int = 0
var _last_session_poll: int = 0
var _last_pad_poll: int = 0
var _last_check_ms: int = 0

# The recording being made, or the one just finished
var _session_folder: String = ""
var _last_status_raw: String = ""
var _pending_mode: String = "full"
var _mode: String = "full"
var _with_mic: bool = true
var _phase: String = ""
var _stopping: bool = false
var _video_started_ms: int = -1
var _shown_second: int = -1
var _failure: String = ""

# UI
var _style: StudioStyle
var _stage_panel: PanelContainer
var _mark: StatusMark
var _headline: Label
var _clock: Label
var _sub: Label
var _wave: VoiceWave
var _count: Label
var _beep: AudioStreamPlayer
var _steps: VBoxContainer
var _guide: VBoxContainer
var _progress: Label
var _still: TextureRect
var _mic_row: HBoxContainer
var _device_option: OptionButton
var _test_btn: StudioButton
var _fix_btn: StudioButton
var _fix_id: String = ""
var _issues: VBoxContainer
var _ask_btn: StudioButton
var _buttons: Array[StudioButton] = []
var _actions: Array[Callable] = [Callable(), Callable(), Callable()]
var _hint: Label
var _checks: Dictionary = {}
var _again_btn: StudioButton
var _popup: PopupPanel
var _shelf: SessionShelf


func _init() -> void:
	title = "Playtest Studio"
	visible = false
	wrap_controls = false
	transient = false
	exclusive = false


func _ready() -> void:
	_cfg = PlaytestConfig.load_project_config()
	_prefs = PlaytestConfig.load_prefs()
	title = "Playtest Studio - %s" % str(_cfg.get("project_name", "Godot Game"))
	_style = StudioStyle.new(self, _editor_scale())
	theme = _style.build_theme()
	min_size = _fit_screen(MIN_SIZE)
	close_requested.connect(_on_close_requested)
	focus_entered.connect(_on_focus_entered)
	window_input.connect(_on_window_input)
	_build_ui()
	_shelf.refresh(_out_root())
	_refresh_preflight_and_meter()


func _editor_scale() -> float:
	return EditorInterface.get_editor_scale() if Engine.is_editor_hint() else 1.0


func _fit_screen(points: Vector2) -> Vector2i:
	var room := DisplayServer.screen_get_usable_rect(DisplayServer.window_get_current_screen()).size
	return Vector2i(_style.size(points.x, points.y)).min(Vector2i(Vector2(room) * 0.94))


## Opens centered the first time, and stays where you put it after that.
func open() -> void:
	if visible:
		grab_focus()
		return
	if size.x < min_size.x or size.y < min_size.y or _last_session_poll == 0:
		popup_centered(_fit_screen(BASE_SIZE))
	else:
		show()
	grab_focus()
	if _runner_pid <= 0 and _install_pid <= 0:
		_cfg = PlaytestConfig.load_project_config()
		_go_setup()
	_style.focus.call_deferred(_buttons[0])


func shutdown() -> void:
	_stop_helpers()
	if _runner_pid > 0:
		_touch(_session_folder.path_join("stop"))


func _on_close_requested() -> void:
	_stop_helpers()
	_wave.live = false
	hide()


func _stop_helpers() -> void:
	_stop_meter()
	_stop_fallback_meter()
	_stop_playback()
	_preflight_pid = _kill(_preflight_pid)
	_test_pid = _kill(_test_pid)


func _stop_playback() -> void:
	_playback_pid = _kill(_playback_pid)


static func _kill(pid: int) -> int:
	if pid > 0 and OS.is_process_running(pid):
		OS.kill(pid)
	return -1


static func _touch(path: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f:
		f.close()


func _out_root() -> String:
	return ProjectSettings.globalize_path(str(_cfg.get("output_dir", "res://playtests")))


static func _absolute(path: String) -> String:
	return ProjectSettings.globalize_path(path) if path.begins_with("res://") else path


func _on_window_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key == null or not key.pressed or key.echo:
		return
	if key.keycode == KEY_ESCAPE or (key.keycode == KEY_W and key.is_command_or_control_pressed()):
		set_input_as_handled()
		if _stage == Stage.GUARD and key.keycode == KEY_ESCAPE:
			_go_setup_keep_mic()
		else:
			_on_close_requested()


## You had to leave this window to fix a mic problem, so coming back checks again.
func _on_focus_entered() -> void:
	if (_stage == Stage.GUIDE or (_stage == Stage.SETUP and _mic in RECHECK_ON_FOCUS)) and _preflight_pid <= 0 and Time.get_ticks_msec() - _last_check_ms > 2500:
		_refresh_preflight_and_meter()


# --- Building the window ---------------------------------------------------------------------

func _build_ui() -> void:
	var back := PanelContainer.new()
	back.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	back.add_theme_stylebox_override("panel", _style.box(_style.ground))
	add_child(back)
	var halves := _style.row(0)
	back.add_child(halves)

	var scroll := ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	halves.add_child(scroll)
	var pad := _style.padded(20, 20, 20, 14)
	pad.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pad.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.add_child(pad)
	var col := _style.column(14)
	pad.add_child(col)

	col.add_child(_build_stage())
	col.add_child(_build_actions())
	_hint = _style.label("", "Muted", true)
	_hint.custom_minimum_size = _style.size(0, 40)  # Two lines, so the buttons never move between stages.
	col.add_child(_hint)
	col.add_child(_build_checks())

	_shelf = SessionShelf.new(_style)
	_shelf.project_name = str(_cfg.get("project_name", ""))
	halves.add_child(_shelf)
	_popup = PopupPanel.new()
	add_child(_popup)


func _build_stage() -> Control:
	_stage_panel = PanelContainer.new()
	_stage_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_stage_panel.custom_minimum_size = _style.size(0, 250)
	var col := _style.column(14)
	_stage_panel.add_child(col)

	var words := _style.column(4)
	col.add_child(words)
	var top := _style.row(10)
	words.add_child(top)
	_mark = StatusMark.new(_style, 20)
	top.add_child(_mark)
	_headline = _style.label("", "Headline", true)
	_headline.custom_minimum_size = _style.size(0, 44)
	_headline.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	top.add_child(_headline)
	_clock = _style.label("", "Clock")
	top.add_child(_clock)
	_sub = _style.label("", "", true)
	_sub.add_theme_color_override("font_color", _style.ink.lerp(_style.stage, 0.22))
	words.add_child(_sub)

	_wave = VoiceWave.new(_style)
	col.add_child(_wave)
	_count = _style.label("", "Count")
	_count.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_count.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_count.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(_count)
	_beep = AudioStreamPlayer.new()
	_beep.stream = _make_beep()
	add_child(_beep)
	_steps = _style.column(12)
	_steps.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(_steps)
	_guide = _style.column(18)
	_guide.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(_guide)
	_still = TextureRect.new()
	_still.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_still.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT
	_still.custom_minimum_size = _style.size(0, 120)
	_still.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(_still)
	_issues = _style.column(6)
	col.add_child(_issues)
	_ask_btn = _style.ask_ai_button(func() -> String:
		return SessionStore.ai_prompt(SessionStore.read(_session_folder), str(_cfg.get("project_name", "")), ProjectSettings.globalize_path("res://")))
	col.add_child(_ask_btn)

	_mic_row = _style.row(8)
	col.add_child(_mic_row)
	_device_option = OptionButton.new()
	_device_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_device_option.icon = _style.icon("mic")
	_device_option.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_device_option.fit_to_longest_item = false
	_device_option.tooltip_text = "The microphone that records your voice"
	_style.name_for_reader(_device_option, "Microphone")
	_device_option.item_selected.connect(_on_device_selected)
	_mic_row.add_child(_device_option)
	_test_btn = _style.button("Hear yourself", "SmallButton", "listen")
	_test_btn.pressed.connect(_on_test_mic_pressed)
	_mic_row.add_child(_test_btn)
	_fix_btn = _style.button("", "FixButton")
	_fix_btn.pressed.connect(func() -> void: _run_fix(_fix_id))
	_mic_row.add_child(_fix_btn)
	return _stage_panel


func _build_actions() -> Control:
	var row := _style.row(10)
	row.custom_minimum_size = _style.size(0, 50)
	for i: int in 3:
		var b := _style.button("", "BigButton")
		b.tall = _style.px(50)
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.size_flags_stretch_ratio = 2.0 if i == 0 else 1.1
		b.pressed.connect(func() -> void:
			if _actions[i].is_valid():
				_actions[i].call())
		row.add_child(b)
		_buttons.append(b)
	return row


func _build_checks() -> Control:
	var row := HFlowContainer.new()
	row.add_theme_constant_override("h_separation", _style.px(4))
	for spec: Array in [
		["controller", "Controller"], ["game_audio", "Game sound"], ["encoding", "Video"],
		["disk", "Disk"], ["whisper", "Transcript"],
	]:
		var b := _style.button("", "Quiet")
		b.tall = _style.px(28)
		var line := _style.row(6)
		line.mouse_filter = Control.MOUSE_FILTER_IGNORE
		line.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		line.offset_left = _style.px(6)
		b.add_child(line)
		var mark := StatusMark.new(_style, 13)
		line.add_child(mark)
		var l := _style.label(spec[1], "Muted")
		l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		line.add_child(l)
		line.minimum_size_changed.connect(func() -> void:
			b.wide = line.get_combined_minimum_size().x + _style.px(12))
		b.pressed.connect(_show_check.bind(str(spec[0])))
		row.add_child(b)
		_checks[str(spec[0])] = {"button": b, "mark": mark, "label": l, "title": spec[1], "detail": ""}
	_again_btn = _style.button("", "Quiet", "", "Check everything again")
	_again_btn.glyph = _style.icon("refresh", 15)
	_again_btn.tall = _style.px(28)
	_again_btn.pressed.connect(_refresh_preflight_and_meter)
	row.add_child(_again_btn)
	var pad := _style.padded(-6, 0, 0, 0)  # Lines the marks up with everything above.
	pad.add_child(row)
	return pad


func _set_check(key: String, kind: String, text: String, detail: String) -> void:
	var c: Dictionary = _checks[key]
	(c.mark as StatusMark).kind = kind
	(c.label as Label).text = text
	(c.label as Label).add_theme_color_override("font_color", _style.amber if kind == "warn" else _style.muted)
	(c.button as Button).tooltip_text = detail
	_style.name_for_reader(c.button, "%s. %s" % [text, detail])
	c.title = text
	c.detail = detail


func _show_check(key: String) -> void:
	if _stage == Stage.SETUP and _mic != "scanning" and ((key == "whisper" and not _has("speech")) or (key == "encoding" and not _has("ffmpeg"))):
		_set_stage(Stage.GUIDE)
		return
	var c: Dictionary = _checks[key]
	for child: Node in _popup.get_children():
		_popup.remove_child(child)
		child.queue_free()
	var col := _style.column(8)
	col.add_child(_style.label(c.title, "Title"))
	var words := _style.label(c.detail, "Muted", true)
	words.custom_minimum_size = _style.size(300, 0)
	col.add_child(words)
	_popup.add_child(col)
	_popup.reset_size()
	var b: Button = c.button
	var fits := Vector2i(_popup.get_contents_minimum_size())
	_popup.popup(Rect2i(position + Vector2i(b.global_position) - Vector2i(0, fits.y + _style.px(8)), fits))


# --- Showing the current stage ---------------------------------------------------------------

func _render() -> void:
	var name_of_mic := str(_selected_device().get("name", "your microphone"))
	var setup := _stage in [Stage.SETUP, Stage.GUARD]
	_count.visible = setup and _mic == "counting"
	_wave.visible = (setup and not _count.visible) or _stage == Stage.RECORDING
	_mic_row.visible = setup
	_steps.visible = _stage == Stage.SAVING
	_guide.visible = _stage == Stage.GUIDE
	_ask_btn.visible = _stage == Stage.DONE
	_still.visible = _stage == Stage.DONE and _still.texture != null
	_issues.visible = _stage == Stage.DONE and _issues.get_child_count() > 0
	_clock.visible = _stage == Stage.RECORDING
	_again_btn.disabled = not (setup or _stage == Stage.GUIDE) or _preflight_pid > 0 or _install_pid > 0
	_hint.text = ""
	_stage_panel.add_theme_stylebox_override("panel", _style.box(_style.stage_recording if _stage == Stage.RECORDING else _style.stage, 10, 20, 16))
	_wave.voice_color = _style.red if _stage == Stage.RECORDING else _style.green
	_wave.smooth = _stage != Stage.RECORDING
	_set_fix("")
	_shelf.hide_detail_of(_session_folder.get_file() if _stage == Stage.DONE else "")

	match _stage:
		Stage.SETUP:
			_render_setup(name_of_mic)
		Stage.GUARD:
			_say("warn", "Start without hearing you?", "%s hasn't picked up your voice yet. Say something, or start anyway." % name_of_mic)
			_set_button(0, "Record anyway", "RecordButton", "record", _start_recording.bind(_pending_mode, true))
			_set_button(1, "Record without mic", "BigButton", "", _start_recording.bind(_pending_mode, false))
			_set_button(2, "Go back", "BigButton", "", _go_setup_keep_mic)
		Stage.GUIDE:
			_render_guide()
		Stage.RECORDING:
			_render_recording()
		Stage.SAVING:
			_say("work", "Saving your playtest", "A long one can take a few minutes. You can close this window while it works.")
			_render_steps()
			_hide_buttons()
		Stage.DONE:
			_render_done()
		Stage.FAILED:
			_say("warn", "The playtest didn't finish", _failure)
			_set_button(0, "Try again", "RecordButton", "record", _go_setup)
			_set_button(1, "Show the files", "BigButton", "folder", func() -> void: OS.shell_show_in_file_manager(_session_folder, true))
			_set_button(2)


func _render_setup(name_of_mic: String) -> void:
	var words: Array = MIC_WORDS[_mic]
	var body := str(words[2])
	_say(words[0], words[1], body % name_of_mic if "%s" in body else body)
	_set_fix(words[3])
	var blocked := _blocker()
	if not blocked.is_empty():
		_say("warn", blocked[0], blocked[1])
		_set_fix(blocked[2])
	var testing := _mic in ["counting", "testing"]
	var busy := testing or _mic == "scanning"
	# One loud button at a time: while something needs fixing, that's the fix.
	_set_button(0, "Start playtest", "RecordButton" if _fix_id.is_empty() else "BigButton", "record", _request_start.bind("full"), busy or not blocked.is_empty())
	_set_button(1, "%d-second check" % int(_cfg.get("quick_seconds", 45)), "BigButton", "", _request_start.bind("quick"), busy or not blocked.is_empty())
	_buttons[1].tooltip_text = "A short recording, to make sure video, sound and your voice all work"
	_set_button(2)
	_hint.text = str(_cfg.get("controls_hint", ""))
	_test_btn.visible = OS.get_name() == "macOS"
	_test_btn.disabled = _mic in ["scanning", "off", "none", "helper", "blocked", "asking"] or _devices.is_empty()
	_test_btn.words = "Cancel" if testing else "Hear yourself"
	_test_btn.glyph = _style.icon("stop" if testing else "listen")
	_test_btn.tooltip_text = "" if testing else "Counts down from three, records you, then plays it back"
	_style.name_for_reader(_test_btn, _test_btn.words)
	_device_option.disabled = busy


## Things that stop any recording, as [headline, what to do, fix button].
func _blocker() -> Array:
	if _mic == "scanning" or _preflight.is_empty():
		return []
	if not _missing().is_empty():
		return ["A few things to install first", "Recording needs them. It only takes a few minutes.", "guide"]
	var free_gb := float(_preflight.get("diskFreeGb", -1.0))
	if free_gb >= 0.0 and free_gb < MIN_FREE_GB:
		return ["Your disk is almost full", "Recording needs %d GB free. You have %.1f GB." % [int(MIN_FREE_GB), free_gb], "again"]
	return []


func _render_recording() -> void:
	_set_button(0, "Finish playtest", "BigButton", "stop", _stop_recording, _stopping)
	_set_button(1)
	_set_button(2)
	_hint.text = str(_cfg.get("controls_hint", ""))
	if _stopping:
		_say("work", "Finishing up", "Closing the game.")
	elif _video_started_ms < 0:
		_say("work", "Starting your game", "Recording begins when the game appears.")
	else:
		_say("rec", "Recording", _recording_note())


func _recording_note() -> String:
	if not _with_mic:
		return "Your voice isn't being recorded."
	match _mic:
		"muted": return "Your microphone is muted. Nothing you say is being recorded."
		"lid": return "The laptop lid is closed, so the built-in mic is off."
		"silent": return "Your microphone went silent. Check for a mute switch."
	return "Play as usual and say what you think out loud."


func _render_steps() -> void:
	for child: Node in _steps.get_children():
		_steps.remove_child(child)
		child.queue_free()
	var plan: Array = [["encoding", "Video and sound"]]
	if _with_mic and _has_transcriber():
		plan.append(["transcript", "What you said"])
	plan.append(["highlights", "Highlights and report"])
	var reached := 0
	for i: int in plan.size():
		if plan[i][0] == _phase:
			reached = i
	for i: int in plan.size():
		var line := _style.row(10)
		var mark := StatusMark.new(_style, 18)
		mark.kind = "done" if i < reached else ("work" if i == reached else "idle")
		line.add_child(mark)
		line.add_child(_style.label(plan[i][1], "Title" if i == reached else ("" if i < reached else "Muted")))
		_steps.add_child(line)


# --- Setting up this computer -----------------------------------------------------------------

func _has(id: String) -> bool:
	match id:
		"python": return not _python.is_empty() and (_os != "macOS" or not _mac_mic_bin.is_empty())
		"ffmpeg": return bool(_preflight.get("ffmpeg", false))
	return _has_transcriber()


## The pieces recording can't do without that aren't here yet.
func _missing() -> Array[String]:
	var out: Array[String] = []
	for piece: Array in SetupGuide.pieces(_os):
		if piece[3] and not _has(piece[0]):
			out.append(piece[0])
	return out


func _render_guide() -> void:
	var missing := _missing()
	var checking := _preflight_pid > 0
	if not missing.is_empty():
		_say("idle", "Let's get you set up", "Playtest Studio needs a couple of free tools. You only do this once.")
	else:
		_say("done", "You're ready to record", "Everything recording needs is here." if _has("speech") else "Speech to text is optional. You can add it now or later.")
	for child: Node in _guide.get_children():
		_guide.remove_child(child)
		child.queue_free()
	_progress = null
	for piece: Array in SetupGuide.pieces(_os):
		_guide.add_child(_guide_row(piece, checking))
	var can_run := missing.filter(func(id: String) -> bool: return not str(_plan(id).program).is_empty())
	var busy := checking or _install_pid > 0
	if missing.is_empty():
		_set_button(0, "Done", "MainButton", "", _go_setup, busy)
		_set_button(1)
	else:
		_set_button(0, "Install what's needed", "MainButton", "", _install_all.bind(can_run), busy or can_run.is_empty())
		_set_button(1, "Check again", "BigButton", "", _refresh_preflight_and_meter, busy)
	_set_button(2)


func _guide_row(piece: Array, checking: bool) -> Control:
	var id: String = piece[0]
	var ready := _has(id)
	var running := _install_id == id
	var how := _plan(id)
	var row := _style.row(12)
	var mark := StatusMark.new(_style, 18)
	mark.kind = "done" if ready else ("work" if running else ("warn" if _install_notes.has(id) else "idle"))
	mark.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	row.add_child(mark)
	var words := _style.column(3)
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(words)
	words.add_child(_style.label(piece[1] if piece[3] else "%s (optional)" % piece[1], "Title"))
	words.add_child(_style.label(piece[2], "Muted", true))
	if ready:
		return row
	var note := str(_install_notes.get(id, how.note))
	if running:
		note = "Installing. This can take a few minutes."
	if not note.is_empty():
		var l := _style.label(note, "", true)
		words.add_child(l)
		if running:
			_progress = l
	var side := _style.column(6)
	side.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	row.add_child(side)
	var by_hand: bool = str(how.program).is_empty() or _install_notes.has(id)
	if not str(how.program).is_empty():
		var go := _style.button("Try again" if _install_notes.has(id) else "Install", "SmallButton")
		go.disabled = checking or _install_pid > 0 or (id == "speech" and not _has("python"))
		go.pressed.connect(_install_all.bind([id]))
		side.add_child(go)
	if by_hand and not str(how.command).is_empty():
		var copy := _style.button("Copy command", "SmallButton", "copy")
		copy.tooltip_text = how.command
		copy.pressed.connect(func() -> void:
			DisplayServer.clipboard_set(how.command)
			copy.words = "Copied")
		side.add_child(copy)
	if by_hand and not str(how.link).is_empty():
		var web := _style.button("Open website", "SmallButton")
		web.tooltip_text = how.link
		web.pressed.connect(func() -> void: OS.shell_open(how.link))
		side.add_child(web)
	var log_file := str(SessionStore.read_json(_speech_status()).get("log", "")) if id == "speech" and _install_notes.has(id) else ""
	if FileAccess.file_exists(log_file):
		var details := _style.button("Show details", "SmallButton")
		details.pressed.connect(func() -> void: OS.shell_open(log_file))
		side.add_child(details)
	return row


func _plan(id: String) -> Dictionary:
	if id != "speech":
		return SetupGuide.plan(id, _os, _have)
	return {
		"program": _python if not _python.is_empty() else "python3",
		"args": ["-X", "utf8", PlaytestConfig.plugin_dir().path_join("tools/setup_speech.py"), "--status", _speech_status()],
		"command": "", "link": "", "note": "",
	}


func _speech_status() -> String:
	return PlaytestConfig.cache_dir().path_join("setup_speech.json")


func _install_all(ids: Array) -> void:
	if _install_pid > 0:
		return
	_install_queue.assign(ids)
	_install_next()


func _install_next() -> void:
	_install_id = ""
	if _install_queue.is_empty():
		_refresh_preflight_and_meter()
		return
	_install_id = _install_queue.pop_front()
	_install_notes.erase(_install_id)
	DirAccess.remove_absolute(_speech_status())
	var how := _plan(_install_id)
	_install_pid = OS.create_process(how.program, how.args)
	if _install_pid <= 0:
		_install_done(false)
	_render()


func _poll_install() -> void:
	if _install_pid <= 0:
		return
	if OS.is_process_running(_install_pid):
		var said := str(SessionStore.read_json(_speech_status()).get("text", "")) if _install_id == "speech" else ""
		if not said.is_empty() and is_instance_valid(_progress):
			_progress.text = said
		return
	_install_done(OS.get_process_exit_code(_install_pid) == 0)


func _install_done(worked: bool) -> void:
	_install_pid = -1
	if not worked:
		var said := str(SessionStore.read_json(_speech_status()).get("text", "")) if _install_id == "speech" else ""
		_install_notes[_install_id] = said if not said.is_empty() else "That didn't install. Try again, or do it by hand and come back."
		_install_queue.clear()
	_install_next()


func _render_done() -> void:
	var session := SessionStore.read(_session_folder)
	_say("done", "Playtest saved", SessionStore.facts_text(session))
	for child: Node in _issues.get_children():
		_issues.remove_child(child)
		child.queue_free()
	for note: String in session.issues:
		var line := _style.row(8)
		var mark := StatusMark.new(_style, 16)
		mark.kind = "warn"
		line.add_child(mark)
		line.add_child(_style.label(note, "", true))
		_issues.add_child(line)
	_issues.visible = _issues.get_child_count() > 0
	_still.texture = _shelf.picture(str(session.still), _style.size(480, 270)) if not str(session.still).is_empty() else null
	_still.visible = _still.texture != null
	_set_button(0, "Watch playtest", "MainButton", "play", func() -> void: OS.shell_open(session.movie))
	_set_button(1, "Open report", "BigButton", "report", func() -> void: OS.shell_open(session.report), str(session.report).is_empty())
	_set_button(2, "Record another", "BigButton", "", _go_setup)


func _say(mark: String, headline: String, body: String) -> void:
	_mark.kind = mark
	_headline.text = headline
	_sub.text = body


func _set_button(slot: int, text: String = "", kind: String = "BigButton", icon_id: String = "", action: Callable = Callable(), disabled: bool = false) -> void:
	var b := _buttons[slot]
	b.visible = not text.is_empty()
	b.words = text
	b.theme_type_variation = kind
	b.glyph = _style.icon(icon_id) if not icon_id.is_empty() else null
	b.disabled = disabled
	b.tooltip_text = ""
	_style.name_for_reader(b, text)
	_actions[slot] = action


func _hide_buttons() -> void:
	for i: int in _buttons.size():
		_set_button(i)


func _set_fix(id: String) -> void:
	_fix_id = id
	_fix_btn.visible = not id.is_empty()
	_fix_btn.words = str({
		"again": "Check again", "privacy": "Open Privacy settings", "sound": "Open Sound settings",
		"guide": "Set it up",
	}.get(id, ""))
	_style.name_for_reader(_fix_btn, _fix_btn.words)


func _run_fix(id: String) -> void:
	match id:
		"again":
			_refresh_preflight_and_meter()
		"privacy":
			OS.shell_open(PRIVACY_URL)
		"sound":
			if OS.get_name() == "macOS":
				OS.shell_open(SOUND_URL)
			else:
				_refresh_preflight_and_meter()
		"guide":
			_set_stage(Stage.GUIDE)


func _set_mic(state: String) -> void:
	if _mic == state:
		return
	_mic = state
	_render()


func _set_stage(next: Stage) -> void:
	_stage = next
	_render()


func _go_setup() -> void:
	_stage = Stage.SETUP
	_refresh_preflight_and_meter()


func _go_setup_keep_mic() -> void:
	_set_stage(Stage.SETUP)
	_style.focus(_buttons[0])


# --- Checking the setup ----------------------------------------------------------------------

func _runner_script_path() -> String:
	return PlaytestConfig.plugin_dir().path_join("tools/run_session.py")


func _refresh_preflight_and_meter() -> void:
	if _runner_pid > 0 or _install_pid > 0:
		return
	_stop_helpers()
	_last_check_ms = Time.get_ticks_msec()
	_heard_voice = false
	_hold_mic_until_ms = 0
	_wave.clear()
	_wave.live = false
	_update_controller_check()
	_update_game_audio_check()

	_have = SetupGuide.on_this_computer()
	if _python.is_empty():
		_python = SetupGuide.find_python()
	if _python.is_empty():
		_apply_preflight_result({})
		return
	# The helper runs on its own, so opening the window never freezes the editor.
	_preflight_json_path = PlaytestConfig.cache_dir().path_join("preflight_%d.json" % OS.get_process_id())
	DirAccess.remove_absolute(_preflight_json_path)
	var args := [
		"-X", "utf8", _runner_script_path(),
		"--preflight",
		"--project-root", ProjectSettings.globalize_path("res://"),
		"--output-dir", _out_root(),
		"--out-json", _preflight_json_path,
	]
	var wm := str(_cfg.get("whisper_model", ""))
	if not wm.is_empty():
		args.append_array(["--whisper-model", _absolute(wm)])
	_preflight_pid = OS.create_process(_python, args)
	_mic = "scanning"
	if _preflight_pid <= 0:
		_apply_preflight_result({})
	_render()


func _poll_preflight() -> void:
	if _preflight_pid <= 0 or OS.is_process_running(_preflight_pid):
		return
	_preflight_pid = -1
	_apply_preflight_result(SessionStore.read_json(_preflight_json_path))


func _has_transcriber() -> bool:
	return not str(_preflight.get("transcriber", "")).is_empty()


func _apply_preflight_result(data: Dictionary) -> void:
	_preflight = data
	_mac_mic_bin = str(data.get("macMicBin", ""))
	if _python.is_empty():
		_preflight["ffmpeg"] = SetupGuide.has_ffmpeg()
	if not _missing().is_empty() and _stage in [Stage.SETUP, Stage.GUARD]:
		_stage = Stage.GUIDE

	if _has("ffmpeg"):
		_set_check("encoding", "done", "Video", "ffmpeg is ready to make the video.")
	else:
		_set_check("encoding", "warn", "Set up video", "A free tool called ffmpeg makes the video. Recording can't start without it.")
	if _has("speech"):
		_set_check("whisper", "done", "Transcript", "What you say is written into the report. It all happens on this computer.")
	else:
		_set_check("whisper", "idle", "Set up transcripts", "Optional. Writes what you say into the report.")

	var free_gb := float(data.get("diskFreeGb", -1.0))
	if _python.is_empty():
		_set_check("disk", "idle", "Disk", "Checked once setup is done.")
	elif free_gb < 0.0:
		_set_check("disk", "warn", "Disk unknown", "Free space couldn't be read. Recording needs at least %d GB." % int(MIN_FREE_GB))
	elif free_gb < 5.0:
		_set_check("disk", "warn", "%.1f GB left" % free_gb, "Recording needs at least %d GB free." % int(MIN_FREE_GB))
	else:
		_set_check("disk", "done", "Disk", "%d GB free." % int(free_gb))

	_populate_mic_devices()
	if not bool(_prefs.get("mic_enabled", true)):
		_set_mic("off")
	else:
		_start_meter()
	_render()
	if visible and gui_get_focus_owner() == null:
		_style.focus(_buttons[0])


func _populate_mic_devices() -> void:
	_devices.clear()
	_device_option.clear()
	if OS.get_name() == "macOS":
		var report: Variant = _preflight.get("mic")
		var found: Variant = (report as Dictionary).get("devices") if report is Dictionary else null
		if found is Array:
			for d: Variant in found:
				if d is Dictionary:
					_devices.append(d)
	else:
		for n: String in AudioServer.get_input_device_list():
			_devices.append({"uid": n, "name": n})

	var saved := str(_prefs.get("mic_device_uid", ""))
	var chosen := -1
	for i: int in _devices.size():
		var d := _devices[i]
		var label := str(d.get("name", d.get("uid", "Microphone")))
		if bool(d.get("muted", false)) or float(d.get("volume", 1.0)) <= 0.01:
			label += " (muted)"
		_device_option.add_icon_item(_style.icon("mic"), label, i)
		_device_option.get_popup().set_item_icon_modulate(i, _style.ink)
		if not saved.is_empty() and str(d.get("uid", "")) == saved:
			chosen = i
	if _devices.is_empty():
		_device_option.add_item("No microphone found", 0)
		_device_option.set_item_disabled(0, true)
	_device_option.add_separator()
	_device_option.add_item("Don't record my voice", NO_MIC_ID)
	if not bool(_prefs.get("mic_enabled", true)):
		_device_option.select(_device_option.get_item_index(NO_MIC_ID))
	else:
		_device_option.select(maxi(0, chosen))


func _mic_enabled() -> bool:
	return _device_option.get_selected_id() != NO_MIC_ID


func _selected_device() -> Dictionary:
	var id := _device_option.get_selected_id()
	return _devices[id] if id >= 0 and id < _devices.size() else {}


func _selected_device_uid() -> String:
	return str(_selected_device().get("uid", ""))


func _on_device_selected(_idx: int) -> void:
	var on := _mic_enabled()
	_prefs["mic_enabled"] = on
	if on:
		_prefs["mic_device_uid"] = _selected_device_uid()
		_prefs["mic_device_name"] = str(_selected_device().get("name", ""))
	PlaytestConfig.save_prefs(_prefs)
	_stop_playback()
	if _stage == Stage.GUARD:
		_stage = Stage.SETUP
	if on:
		_start_meter()
	else:
		_stop_meter()
		_stop_fallback_meter()
		_wave.live = false
		_wave.clear()
		_mic = "off"
	_render()


func _update_controller_check() -> void:
	var names: Array[String] = []
	for pad: int in Input.get_connected_joypads():
		var n := Input.get_joy_name(pad).strip_edges()
		names.append(n if not n.is_empty() else "Controller")
	if names.is_empty():
		_set_check("controller", "idle", "No controller", "None is connected, so you'll play with the keyboard. Connect one any time before you start.")
	else:
		_set_check("controller", "done", "Controller", "%s is connected." % " and ".join(PackedStringArray(names)))


func _update_game_audio_check() -> void:
	var out := AudioServer.output_device
	_set_check("game_audio", "done", "Game sound", "Plays through %s." % ("your usual speakers or headphones" if out.is_empty() or out == "Default" else out))


# --- Microphone ------------------------------------------------------------------------------

func _start_meter() -> void:
	_stop_meter()
	_stop_fallback_meter()
	_heard_voice = false
	_hold_mic_until_ms = 0
	_meter_started_ms = Time.get_ticks_msec()
	_wave.clear()
	_wave.live = false
	if _devices.is_empty():
		_set_mic("none")
		return
	if OS.get_name() != "macOS":
		_start_fallback_meter()
		return
	if _mac_mic_bin.is_empty() or not FileAccess.file_exists(_mac_mic_bin):
		_set_mic("helper")
		return
	var cache := PlaytestConfig.cache_dir()
	_meter_status_path = cache.path_join("meter_%d.json" % OS.get_process_id())
	_meter_stop_path = cache.path_join("meter_%d.stop" % OS.get_process_id())
	DirAccess.remove_absolute(_meter_status_path)
	DirAccess.remove_absolute(_meter_stop_path)
	var args := ["meter", "--status", _meter_status_path, "--stop", _meter_stop_path, "--owner", str(OS.get_process_id())]
	var uid := _selected_device_uid()
	if not uid.is_empty():
		args.append_array(["--device", uid])
	_meter_pid = OS.create_process(_mac_mic_bin, args)
	_wave.live = _meter_pid > 0
	_set_mic("listening" if _meter_pid > 0 else "error")


func _stop_meter() -> void:
	if not _meter_stop_path.is_empty():
		_touch(_meter_stop_path)
	if _meter_pid > 0:
		var deadline := Time.get_ticks_msec() + 300
		while OS.is_process_running(_meter_pid) and Time.get_ticks_msec() < deadline:
			OS.delay_msec(15)
	_meter_pid = _kill(_meter_pid)


func _start_fallback_meter() -> void:
	if not bool(ProjectSettings.get_setting("audio/driver/enable_input", false)):
		_heard_voice = true  # Nothing to listen with here, so don't question it at the start button.
		_set_mic("no_preview")
		return
	_prev_input_device = AudioServer.input_device
	var uid := _selected_device_uid()
	if not uid.is_empty():
		AudioServer.input_device = uid
	_fallback_bus_idx = AudioServer.bus_count
	AudioServer.add_bus(_fallback_bus_idx)
	AudioServer.set_bus_name(_fallback_bus_idx, "PlaytestStudioMicPreview")
	# The capture effect goes on before the mute, because bus effects run before the fader.
	_fallback_capture = AudioEffectCapture.new()
	_fallback_capture.buffer_length = 0.25
	AudioServer.add_bus_effect(_fallback_bus_idx, _fallback_capture)
	AudioServer.set_bus_mute(_fallback_bus_idx, true)
	_fallback_player = AudioStreamPlayer.new()
	_fallback_player.stream = AudioStreamMicrophone.new()
	_fallback_player.bus = "PlaytestStudioMicPreview"
	add_child(_fallback_player)
	_fallback_player.play()
	_wave.live = true
	_set_mic("listening")


func _stop_fallback_meter() -> void:
	if is_instance_valid(_fallback_player):
		_fallback_player.stop()
		_fallback_player.queue_free()
		_fallback_player = null
	_fallback_capture = null
	if _fallback_bus_idx >= 0 and _fallback_bus_idx < AudioServer.bus_count:
		if AudioServer.get_bus_name(_fallback_bus_idx) == "PlaytestStudioMicPreview":
			AudioServer.remove_bus(_fallback_bus_idx)
	_fallback_bus_idx = -1
	if not _prev_input_device.is_empty():
		AudioServer.input_device = _prev_input_device
		_prev_input_device = ""


func _on_test_mic_pressed() -> void:
	if _test_pid > 0:
		_test_pid = _kill(_test_pid)  # Cancel. The mic turns itself off when the test goes away.
		_start_meter()
		return
	if OS.get_name() != "macOS" or _mac_mic_bin.is_empty() or _runner_pid > 0:
		return
	_stage = Stage.SETUP
	_stop_meter()
	_stop_playback()
	_test_folder = PlaytestConfig.cache_dir().path_join("mic_test_%d" % OS.get_process_id())
	for old: String in [_test_folder + ".wav", _test_folder + ".json", _test_folder.path_join("voice-start"), _test_folder.path_join("mic-live.json")]:
		DirAccess.remove_absolute(old)
	var args := [
		"-X", "utf8", _runner_script_path(), "--mic-test",
		"--mac-mic-bin", _mac_mic_bin,
		"--out-wav", _test_folder + ".wav",
		"--out-json", _test_folder + ".json",
		"--seconds", str(TALK_SECONDS),
		"--wait-for-go",
	]
	var uid := _selected_device_uid()
	if not uid.is_empty():
		args.append_array(["--device", uid])
	_test_pid = OS.create_process(_python, args)
	_wave.live = false
	_wave.clear()
	_count_started_ms = Time.get_ticks_msec()
	_count.text = str(COUNT_FROM)
	_mic = "counting" if _test_pid > 0 else "test_failed"
	_render()


## 3, 2, 1, beep. The mic opens during the count, so it's already listening when you start.
func _update_count() -> void:
	var left := COUNT_FROM - (Time.get_ticks_msec() - _count_started_ms) / 1000
	_count.text = str(maxi(1, left))
	if left > 0 or not FileAccess.file_exists(_test_folder.path_join("voice-start")):
		return  # A slow mic holds the count at 1. Never say "talk" before it can hear.
	_beep.play()
	var go := FileAccess.open(_test_folder.path_join("go"), FileAccess.WRITE)
	if go:
		go.store_string(str(int(Time.get_unix_time_from_system() * 1000.0) + BEEP_CLEAR_MS))
		go.close()
	_wave.live = true
	_set_mic("testing")


static func _make_beep() -> AudioStreamWAV:
	var rate := 44100
	var count := int(rate * 0.14)
	var data := PackedByteArray()
	data.resize(count * 2)
	for i: int in count:
		var edge := minf(1.0, minf(i, count - i) / (rate * 0.008))  # Soft ends, so it doesn't click.
		data.encode_s16(i * 2, int(sin(TAU * 880.0 * i / rate) * edge * 0.3 * 32767.0))
	var beep := AudioStreamWAV.new()
	beep.format = AudioStreamWAV.FORMAT_16_BITS
	beep.mix_rate = rate
	beep.data = data
	return beep


func _poll_mic_test() -> void:
	if _test_pid > 0 and OS.is_process_running(_test_pid):
		if _mic == "counting":
			_update_count()
		else:
			_wave.feed(float(SessionStore.read_json(_test_folder.path_join("mic-live.json")).get("peakDb", -96.0)))
	elif _test_pid > 0:
		_test_pid = -1
		_wave.live = false
		var result := SessionStore.read_json(_test_folder + ".json")
		var outcome := "test_failed"
		if bool(result.get("ok", false)):
			outcome = "playback" if float(result.get("peakDb", -96.0)) > VOICE_HEARD_DB else "test_silent"
		if outcome == "playback":
			_playback_pid = OS.create_process("/usr/bin/afplay", [_test_folder + ".wav"])
			_heard_voice = true
			_set_mic("playback")
			return
		_start_meter()
		# Long enough to read before the live check speaks up again.
		_hold_mic_until_ms = Time.get_ticks_msec() + 6000
		_set_mic(outcome)
	elif _playback_pid > 0 and not OS.is_process_running(_playback_pid):
		_playback_pid = -1
		if _runner_pid <= 0:
			_start_meter()
			_heard_voice = true
			_set_mic("heard")


func _poll_meter() -> void:
	if not _mic_enabled() or _test_pid > 0 or _playback_pid > 0:
		return
	if _runner_pid > 0:
		# The recorder reports on the mic it is really recording.
		if _with_mic and _stage == Stage.RECORDING:
			_apply_meter_snapshot(SessionStore.read_json(_session_folder.path_join("mic-live.json")))
	elif _meter_pid > 0:
		_apply_meter_snapshot(SessionStore.read_json(_meter_status_path))
	elif _fallback_capture != null:
		var count := _fallback_capture.get_frames_available()
		if count <= 0:
			return
		var top := 0.0
		for v: Vector2 in _fallback_capture.get_buffer(count):
			top = maxf(top, maxf(absf(v.x), absf(v.y)))
		var peak := maxf(-96.0, linear_to_db(top)) if top > 1e-6 else -96.0
		_wave.feed(peak)
		_wave.tooltip_text = "Loudest now: %d dB" % roundi(peak)
		if peak > VOICE_HEARD_DB:
			_heard_voice = true
		_after_listening("heard" if _heard_voice else "listening")


func _apply_meter_snapshot(snap: Dictionary) -> void:
	if snap.is_empty():
		return
	var recording := _runner_pid > 0
	var peak := float(snap.get("peakDb", -96.0))
	var loudest := float(snap.get("maxPeakDb", -96.0))
	if bool(snap.get("heardSignal", false)):
		_heard_voice = true
	_wave.feed(peak)
	_wave.tooltip_text = "Loudest now: %d dB. Loudest so far: %d dB." % [roundi(peak), roundi(loudest)]

	var state := "heard"
	match str(snap.get("state", "")):
		"denied": state = "blocked"
		"not-determined": state = "asking"
		"no-device": state = "none"
		"error": state = "error"
		_:
			var built_in := str(snap.get("transport", "")) == "built-in"
			var quiet_now := float(snap.get("recentPeakDb", peak)) <= SILENCE_FLOOR_DB
			if bool(snap.get("muted", false)) or float(snap.get("volume", 1.0)) <= 0.01:
				state = "muted"
			elif bool(snap.get("clamshellClosed", false)) and built_in and (quiet_now if recording else not _heard_voice):
				state = "lid"
			elif recording:
				if quiet_now and _seconds_recorded() >= QUIET_WHILE_RECORDING_S:
					state = "silent"
			elif not _heard_voice:
				var waited := Time.get_ticks_msec() - _meter_started_ms
				state = "silent" if loudest <= SILENCE_FLOOR_DB and waited >= 1500 else "listening"
	_after_listening(state)


func _after_listening(state: String) -> void:
	if state != "heard" and Time.get_ticks_msec() < _hold_mic_until_ms:
		return
	if _stage == Stage.GUARD and state == "heard":
		_stage = Stage.SETUP  # You spoke up, so there's nothing left to ask.
		_mic = state
		_render()
		_style.focus(_buttons[0])
		return
	_set_mic(state)


# --- Recording -------------------------------------------------------------------------------

func _request_start(mode: String) -> void:
	if _runner_pid > 0 or _test_pid > 0 or _preflight_pid > 0:
		return
	_stop_playback()
	if _mic_enabled() and not _heard_voice:
		_pending_mode = mode
		_set_stage(Stage.GUARD)
		return
	_start_recording(mode, _mic_enabled())


func _start_recording(mode: String, with_mic: bool) -> void:
	if _runner_pid > 0:
		return
	_stop_meter()
	_stop_fallback_meter()
	var out_root := _out_root()
	var stamp := Time.get_datetime_string_from_system().replace("-", "").replace(":", "").replace("T", "-")
	var session := "%s-%d-%d" % [stamp, OS.get_process_id(), Time.get_ticks_usec()]
	_session_folder = out_root.path_join(session)
	if DirAccess.make_dir_recursive_absolute(_session_folder) != OK:
		_fail("The folder for playtests couldn't be made: %s" % out_root)
		return
	_touch(out_root.path_join(".gdignore"))

	var args := [
		"-X", "utf8", _runner_script_path(),
		"--project-root", ProjectSettings.globalize_path("res://"),
		"--output-dir", out_root,
		"--session", session,
		"--godot", OS.get_executable_path(),
		"--user-dir", OS.get_user_data_dir(),
		"--mode", mode,
		"--mic", "on" if with_mic else "off",
		"--fps", str(int(_cfg.get("fps", 30))),
		"--width", str(int(_cfg.get("width", 1280))),
		"--height", str(int(_cfg.get("height", 720))),
		"--quick-seconds", str(int(_cfg.get("quick_seconds", 45))),
		"--max-seconds", str(int(_cfg.get("max_seconds", 3600))),
		"--game-events-subdir", str(_cfg.get("game_events_subdir", "playtests")),
		"--language", str(_cfg.get("language", "auto")),
	]
	var main_scene := str(_cfg.get("main_scene", ""))
	if not main_scene.is_empty():
		args.append_array(["--main-scene", main_scene])
	var uid := _selected_device_uid()
	if with_mic and not uid.is_empty() and (OS.get_name() == "macOS" or uid != "Default"):
		args.append_array(["--mic-device", uid])
	var wm := str(_cfg.get("whisper_model", ""))
	if not wm.is_empty():
		args.append_array(["--whisper-model", _absolute(wm)])
	var pre_check := str(_cfg.get("pre_check_script", ""))
	if not pre_check.is_empty():
		args.append_array(["--pre-check-script", _absolute(pre_check)])

	_runner_pid = OS.create_process(_python, args)
	if _runner_pid <= 0:
		_fail("The recorder couldn't start. It needs Python 3.")
		return
	_mode = mode
	_with_mic = with_mic
	_phase = ""
	_failure = ""
	_last_status_raw = ""
	_stopping = false
	_video_started_ms = -1
	_shown_second = -1
	_clock.text = ""
	_mic = "heard"
	_wave.clear()
	_wave.live = with_mic
	_set_stage(Stage.RECORDING)
	recording_changed.emit(true)


func _stop_recording() -> void:
	if _runner_pid <= 0:
		return
	_touch(_session_folder.path_join("stop"))
	_stopping = true
	_render()


func _fail(why: String) -> void:
	_failure = why
	_set_stage(Stage.FAILED)


func _seconds_recorded() -> int:
	return (Time.get_ticks_msec() - _video_started_ms) / 1000 if _video_started_ms >= 0 else 0


func _update_clock() -> void:
	if _stage != Stage.RECORDING:
		return
	if _video_started_ms < 0:
		# The clock starts with the first video frame, not while the game is still loading.
		var frames := FileAccess.open(_session_folder.path_join("frames.mjpg"), FileAccess.READ)
		if frames == null or frames.get_length() == 0:
			return
		_video_started_ms = Time.get_ticks_msec()
		_render()
	var second := _seconds_recorded()
	if second != _shown_second:
		_shown_second = second
		_clock.text = SessionStore.clock_text(int(_cfg.get("quick_seconds", 45)) - second if _mode == "quick" else second)


func _poll_session() -> void:
	if _runner_pid <= 0:
		return
	_update_clock()
	var running := OS.is_process_running(_runner_pid)
	var state := SessionStore.read_json(_session_folder.path_join("status.json"))
	var phase := str(state.get("phase", ""))
	if phase in ["encoding", "transcript", "highlights"] and (phase != _phase or _stage != Stage.SAVING):
		_phase = phase
		_wave.live = false
		_set_stage(Stage.SAVING)
	if running:
		return

	_runner_pid = -1
	_wave.live = false
	recording_changed.emit(false)
	if bool(state.get("done", false)) and bool(state.get("movie", false)):
		_shelf.refresh(_out_root(), _session_folder.get_file())
		_set_stage(Stage.DONE)
	elif str(state.get("message", "")) == "Recording cancelled.":
		_go_setup()
	else:
		_fail(str(state.get("message", "")) if bool(state.get("done", false)) else "The recorder stopped without finishing. Its notes are in review.log.")
	if not visible:
		show()  # You closed the window to play. The result is worth coming back for.
	grab_focus()
	if _buttons[0].visible:
		_style.focus(_buttons[0])


func _process(_delta: float) -> void:
	if not visible and _runner_pid <= 0:
		return
	var now := Time.get_ticks_msec()
	if now - _last_meter_poll >= POLL_METER_MS:
		_last_meter_poll = now
		_poll_preflight()
		_poll_mic_test()
		_poll_meter()
	if now - _last_session_poll >= POLL_SESSION_MS:
		_last_session_poll = now
		_poll_session()
		_poll_install()
	if now - _last_pad_poll >= POLL_PAD_MS:
		_last_pad_poll = now
		_update_controller_check()

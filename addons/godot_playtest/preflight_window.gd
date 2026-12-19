@tool
extends Window
## Native Godot Editor pre-flight readiness & playtest recording window.
## Verifies live microphone signal (via the exact capture backend), audio output, controller,
## encoding/transcription tools, and disk space before launching a playtest.

const PlaytestConfig = preload("res://addons/godot_playtest/playtest_config.gd")
const VUMeter = preload("res://addons/godot_playtest/vu_meter.gd")

const POLL_METER_MS := 55
const POLL_SESSION_MS := 250
const POLL_PAD_MS := 600
const VOICE_HEARD_DB := -45.0
const SILENCE_FLOOR_DB := -80.0

var _cfg: Dictionary = {}
var _prefs: Dictionary = {}
var _preflight: Dictionary = {}
var _devices: Array[Dictionary] = []

# Runtime processes
var _preflight_pid: int = -1
var _preflight_json_path: String = ""
var _meter_pid: int = -1
var _meter_status_path: String = ""
var _meter_stop_path: String = ""
var _mac_mic_bin: String = ""
var _test_pid: int = -1
var _test_out_path: String = ""
var _test_json_path: String = ""
var _playback_pid: int = -1
var _runner_pid: int = -1
var _quick_preview_pid: int = -1

# Fallback cross-platform metering (non-macOS)
var _fallback_bus_idx: int = -1
var _fallback_capture: AudioEffectCapture = null
var _fallback_player: AudioStreamPlayer = null
var _prev_input_device: String = ""
var _fallback_max_peak: float = -96.0
var _fallback_heard: bool = false

# Live meter state
var _meter_state: Dictionary = {}
var _meter_started_ms: int = 0
var _heard_voice: bool = false
var _last_meter_poll: int = 0
var _last_session_poll: int = 0
var _last_pad_poll: int = 0

# Session state
var _session_folder: String = ""
var _last_status_raw: String = ""
var _pending_start_mode: String = ""

# UI nodes
var _header_pill: Label
var _mic_check: CheckBox
var _device_option: OptionButton
var _refresh_btn: Button
var _test_btn: Button
var _vu_meter: Control
var _db_label: Label
var _mic_diag_label: Label
var _privacy_btn: Button
var _check_labels: Dictionary = {}
var _btn_full: Button
var _btn_quick: Button
var _btn_stop: Button
var _status_label: Label
var _detail_label: Label
var _quick_start_buttons: Array[Button] = []
var _last_session_label: Label
var _btn_play: Button
var _btn_report: Button
var _btn_folder: Button
var _guard_dialog: ConfirmationDialog = null


func _init() -> void:
	title = "Playtest Studio"
	min_size = Vector2i(700, 620)
	size = Vector2i(760, 690)
	wrap_controls = false
	transient = false
	exclusive = false


func _ready() -> void:
	_cfg = PlaytestConfig.load_project_config()
	_prefs = PlaytestConfig.load_prefs()
	title = "Playtest Studio  |  %s" % str(_cfg.get("project_name", "Godot Game"))
	close_requested.connect(_on_close_requested)
	_build_ui()
	_refresh_preflight_and_meter()
	_scan_latest_session()


func on_reopened() -> void:
	_cfg = PlaytestConfig.load_project_config()
	if _runner_pid <= 0:
		_refresh_preflight_and_meter()
	_scan_latest_session()


func shutdown() -> void:
	_stop_meter()
	_stop_fallback_meter()
	_stop_playback()
	if _preflight_pid > 0 and OS.is_process_running(_preflight_pid):
		OS.kill(_preflight_pid)
	_preflight_pid = -1
	if _test_pid > 0 and OS.is_process_running(_test_pid):
		OS.kill(_test_pid)
	_test_pid = -1
	if _runner_pid > 0 and not _session_folder.is_empty():
		var f := FileAccess.open(_session_folder.path_join("stop"), FileAccess.WRITE)
		if f:
			f.close()


func _on_close_requested() -> void:
	_stop_meter()
	_stop_fallback_meter()
	_stop_playback()
	if _preflight_pid > 0 and OS.is_process_running(_preflight_pid):
		OS.kill(_preflight_pid)
	_preflight_pid = -1
	if _test_pid > 0 and OS.is_process_running(_test_pid):
		OS.kill(_test_pid)
	_test_pid = -1
	_test_btn.text = "Test 2s"
	hide()


func _stop_playback() -> void:
	if _playback_pid > 0 and OS.is_process_running(_playback_pid):
		OS.kill(_playback_pid)
	_playback_pid = -1


func _card_style(border_col: Color = Color("334150"), bg_col: Color = Color("161d24")) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = bg_col
	s.border_color = border_col
	s.set_border_width_all(1)
	s.set_corner_radius_all(6)
	s.content_margin_left = 14
	s.content_margin_right = 14
	s.content_margin_top = 10
	s.content_margin_bottom = 10
	return s


func _build_ui() -> void:
	var bg := PanelContainer.new()
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var bg_style := StyleBoxFlat.new()
	bg_style.bg_color = Color("0f1419")
	bg.add_theme_stylebox_override("panel", bg_style)
	add_child(bg)

	var scroll := ScrollContainer.new()
	scroll.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	bg.add_child(scroll)

	var margin := MarginContainer.new()
	margin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 16)
	margin.add_theme_constant_override("margin_right", 16)
	margin.add_theme_constant_override("margin_top", 14)
	margin.add_theme_constant_override("margin_bottom", 14)
	scroll.add_child(margin)

	var root_col := VBoxContainer.new()
	root_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root_col.add_theme_constant_override("separation", 12)
	margin.add_child(root_col)

	# --- Header ---
	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 10)
	root_col.add_child(header)

	var title_col := VBoxContainer.new()
	title_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title_col.add_theme_constant_override("separation", 2)
	header.add_child(title_col)

	var h1 := Label.new()
	h1.text = "PLAYTEST STUDIO  ·  %s" % str(_cfg.get("project_name", "Godot Game")).to_upper()
	h1.add_theme_font_size_override("font_size", 18)
	h1.add_theme_color_override("font_color", Color("fff6dc"))
	title_col.add_child(h1)

	var sub := Label.new()
	sub.text = str(_cfg.get("controls_hint", ""))
	sub.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	sub.add_theme_font_size_override("font_size", 12)
	sub.add_theme_color_override("font_color", Color("94a3b8"))
	title_col.add_child(sub)

	var pill_panel := PanelContainer.new()
	pill_panel.add_theme_stylebox_override("panel", _card_style(Color("334150"), Color("18222c")))
	header.add_child(pill_panel)
	_header_pill = Label.new()
	_header_pill.text = "CHECKING..."
	_header_pill.add_theme_font_size_override("font_size", 12)
	_header_pill.add_theme_color_override("font_color", Color("ffd166"))
	pill_panel.add_child(_header_pill)

	# --- Card 1: Live Microphone Check ---
	var mic_card := PanelContainer.new()
	mic_card.add_theme_stylebox_override("panel", _card_style(Color("2b4353"), Color("141d26")))
	root_col.add_child(mic_card)
	var mic_col := VBoxContainer.new()
	mic_col.add_theme_constant_override("separation", 8)
	mic_card.add_child(mic_col)

	var mic_top := HBoxContainer.new()
	mic_top.add_theme_constant_override("separation", 8)
	mic_col.add_child(mic_top)

	_mic_check = CheckBox.new()
	_mic_check.text = "Record Microphone"
	_mic_check.button_pressed = bool(_prefs.get("mic_enabled", true))
	_mic_check.toggled.connect(_on_mic_toggled)
	mic_top.add_child(_mic_check)

	_device_option = OptionButton.new()
	_device_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_device_option.item_selected.connect(_on_device_selected)
	mic_top.add_child(_device_option)

	_refresh_btn = Button.new()
	_refresh_btn.text = "Refresh"
	_refresh_btn.tooltip_text = "Rescan microphones, controllers, and local tools"
	_refresh_btn.pressed.connect(_refresh_preflight_and_meter)
	mic_top.add_child(_refresh_btn)

	_test_btn = Button.new()
	_test_btn.text = "Test 2s"
	_test_btn.tooltip_text = "Record 2 seconds from the selected mic and play it back"
	_test_btn.pressed.connect(_on_test_mic_pressed)
	mic_top.add_child(_test_btn)

	var meter_row := HBoxContainer.new()
	meter_row.add_theme_constant_override("separation", 10)
	mic_col.add_child(meter_row)

	_vu_meter = VUMeter.new()
	meter_row.add_child(_vu_meter)

	_db_label = Label.new()
	_db_label.text = "-- dB"
	_db_label.custom_minimum_size = Vector2(115, 0)
	_db_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_db_label.add_theme_font_size_override("font_size", 12)
	_db_label.add_theme_color_override("font_color", Color("cbd5e1"))
	meter_row.add_child(_db_label)

	var diag_row := HBoxContainer.new()
	diag_row.add_theme_constant_override("separation", 8)
	mic_col.add_child(diag_row)

	_mic_diag_label = Label.new()
	_mic_diag_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_mic_diag_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_mic_diag_label.text = "Starting live microphone check..."
	_mic_diag_label.add_theme_font_size_override("font_size", 13)
	_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
	diag_row.add_child(_mic_diag_label)

	_privacy_btn = Button.new()
	_privacy_btn.text = "Open Mic Privacy"
	_privacy_btn.visible = false
	_privacy_btn.pressed.connect(func() -> void:
		OS.shell_open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"))
	diag_row.add_child(_privacy_btn)

	# --- Card 2: Pre-Flight System Checklist ---
	var check_card := PanelContainer.new()
	check_card.add_theme_stylebox_override("panel", _card_style())
	root_col.add_child(check_card)
	var check_col := VBoxContainer.new()
	check_col.add_theme_constant_override("separation", 6)
	check_card.add_child(check_col)

	var check_head := Label.new()
	check_head.text = "PRE-FLIGHT CHECKLIST"
	check_head.add_theme_font_size_override("font_size", 12)
	check_head.add_theme_color_override("font_color", Color("94a3b8"))
	check_col.add_child(check_head)

	var grid := GridContainer.new()
	grid.columns = 2
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_theme_constant_override("h_separation", 18)
	grid.add_theme_constant_override("v_separation", 6)
	check_col.add_child(grid)

	for spec: Array in [
		["mic", "Microphone"],
		["game_audio", "Game Audio"],
		["controller", "Controller / Input"],
		["encoding", "Video & Audio Encoder"],
		["whisper", "Local Transcription"],
		["disk", "Disk Space"],
	]:
		var row := HBoxContainer.new()
		row.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_theme_constant_override("separation", 6)
		grid.add_child(row)
		var dot := Label.new()
		dot.text = "●"
		dot.add_theme_font_size_override("font_size", 13)
		row.add_child(dot)
		var lbl := Label.new()
		lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		lbl.text = "%s: checking..." % str(spec[1])
		lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		lbl.add_theme_font_size_override("font_size", 12)
		row.add_child(lbl)
		_check_labels[str(spec[0])] = {"dot": dot, "label": lbl, "title": str(spec[1])}

	# --- Card 3: Record Controls ---
	var rec_card := PanelContainer.new()
	rec_card.add_theme_stylebox_override("panel", _card_style(Color("3f5348"), Color("141f1c")))
	root_col.add_child(rec_card)
	var rec_col := VBoxContainer.new()
	rec_col.add_theme_constant_override("separation", 8)
	rec_card.add_child(rec_col)

	var btn_row := HBoxContainer.new()
	btn_row.add_theme_constant_override("separation", 10)
	rec_col.add_child(btn_row)

	_btn_full = Button.new()
	_btn_full.text = "Start Full Playtest"
	_btn_full.custom_minimum_size = Vector2(0, 42)
	_btn_full.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_full.pressed.connect(_request_start.bind("full"))
	btn_row.add_child(_btn_full)

	_btn_quick = Button.new()
	_btn_quick.text = "Start %d-Second Check" % int(_cfg.get("quick_seconds", 20))
	_btn_quick.custom_minimum_size = Vector2(0, 42)
	_btn_quick.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_quick.pressed.connect(_request_start.bind("quick"))
	btn_row.add_child(_btn_quick)

	_btn_stop = Button.new()
	_btn_stop.text = "Stop Recording"
	_btn_stop.custom_minimum_size = Vector2(0, 42)
	_btn_stop.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_stop.visible = false
	_btn_stop.pressed.connect(_stop_recording)
	btn_row.add_child(_btn_stop)

	_status_label = Label.new()
	_status_label.text = "Ready. Speak into your mic above until the meter turns green, then start recording."
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status_label.add_theme_font_size_override("font_size", 13)
	_status_label.add_theme_color_override("font_color", Color("e2e8f0"))
	rec_col.add_child(_status_label)

	_detail_label = Label.new()
	_detail_label.text = "Scene: %s  ·  Output: %s" % [str(_cfg.get("main_scene", "(none)")), str(_cfg.get("output_dir", "res://playtests"))]
	_detail_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_detail_label.add_theme_font_size_override("font_size", 12)
	_detail_label.add_theme_color_override("font_color", Color("94a3b8"))
	rec_col.add_child(_detail_label)

	# --- Card 4: Optional Game Quick Starts (from res://playtest.cfg) ---
	var starts: Array = _cfg.get("quick_starts", [])
	if not starts.is_empty():
		var qs_card := PanelContainer.new()
		qs_card.add_theme_stylebox_override("panel", _card_style())
		root_col.add_child(qs_card)
		var qs_col := VBoxContainer.new()
		qs_col.add_theme_constant_override("separation", 6)
		qs_card.add_child(qs_col)

		var qs_head := Label.new()
		qs_head.text = "QUICK PREVIEWS (SAVING OFF · FROM playtest.cfg)"
		qs_head.add_theme_font_size_override("font_size", 12)
		qs_head.add_theme_color_override("font_color", Color("94a3b8"))
		qs_col.add_child(qs_head)

		var qs_grid := GridContainer.new()
		qs_grid.columns = mini(4, maxi(2, starts.size()))
		qs_grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		qs_grid.add_theme_constant_override("h_separation", 8)
		qs_grid.add_theme_constant_override("v_separation", 8)
		qs_col.add_child(qs_grid)

		for entry: Variant in starts:
			if not entry is Dictionary:
				continue
			var d: Dictionary = entry as Dictionary
			var b := Button.new()
			b.text = str(d.get("label", d.get("id", "Preview")))
			b.tooltip_text = str(d.get("tooltip", ""))
			b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			b.custom_minimum_size = Vector2(0, 34)
			b.pressed.connect(_launch_quick_start.bind(d))
			qs_grid.add_child(b)
			_quick_start_buttons.append(b)

	# --- Card 5: Last Session Review ---
	var foot_card := PanelContainer.new()
	foot_card.add_theme_stylebox_override("panel", _card_style())
	root_col.add_child(foot_card)
	var foot_col := VBoxContainer.new()
	foot_col.add_theme_constant_override("separation", 6)
	foot_card.add_child(foot_col)

	_last_session_label = Label.new()
	_last_session_label.text = "No recorded sessions yet."
	_last_session_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_last_session_label.add_theme_font_size_override("font_size", 12)
	_last_session_label.add_theme_color_override("font_color", Color("cbd5e1"))
	foot_col.add_child(_last_session_label)

	var foot_btns := HBoxContainer.new()
	foot_btns.add_theme_constant_override("separation", 8)
	foot_col.add_child(foot_btns)

	_btn_play = Button.new()
	_btn_play.text = "Play Recording"
	_btn_play.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_play.disabled = true
	_btn_play.pressed.connect(func() -> void:
		if not _session_folder.is_empty():
			OS.shell_open(_session_folder.path_join("screen.mp4")))
	foot_btns.add_child(_btn_play)

	_btn_report = Button.new()
	_btn_report.text = "Open Report"
	_btn_report.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_report.disabled = true
	_btn_report.pressed.connect(func() -> void:
		if not _session_folder.is_empty():
			OS.shell_open(_session_folder.path_join("report.md")))
	foot_btns.add_child(_btn_report)

	_btn_folder = Button.new()
	_btn_folder.text = "Open Folder"
	_btn_folder.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn_folder.disabled = true
	_btn_folder.pressed.connect(func() -> void:
		if not _session_folder.is_empty():
			OS.shell_open(_session_folder))
	foot_btns.add_child(_btn_folder)


func _set_check(key: String, level: String, text: String) -> void:
	if not _check_labels.has(key):
		return
	var row: Dictionary = _check_labels[key]
	var dot: Label = row.dot
	var lbl: Label = row.label
	var col := Color("2ec4b6") if level == "ok" else (Color("ffd166") if level == "warn" else (Color("ef476f") if level == "error" else Color("94a3b8")))
	dot.add_theme_color_override("font_color", col)
	lbl.text = "%s: %s" % [str(row.title), text]
	lbl.add_theme_color_override("font_color", Color("e2e8f0") if level != "error" else Color("ff8fa3"))


func _python_exe() -> String:
	if OS.get_name() == "macOS":
		for candidate: String in ["/Library/Developer/CommandLineTools/usr/bin/python3", "/usr/bin/python3", "/opt/homebrew/bin/python3"]:
			if FileAccess.file_exists(candidate):
				return candidate
	return "python3"


func _runner_script_path() -> String:
	return PlaytestConfig.plugin_dir().path_join("tools/run_session.py")


func _refresh_preflight_and_meter() -> void:
	_stop_meter()
	_stop_fallback_meter()
	if _preflight_pid > 0 and OS.is_process_running(_preflight_pid):
		OS.kill(_preflight_pid)
	_preflight_pid = -1
	_heard_voice = false
	_meter_state.clear()
	_update_controller_check()
	_update_game_audio_check()

	# Query Python preflight helper asynchronously so opening the window never freezes the editor
	var cache := PlaytestConfig.cache_dir()
	_preflight_json_path = cache.path_join("preflight_%d.json" % OS.get_process_id())
	DirAccess.remove_absolute(_preflight_json_path)
	var args := [
		_runner_script_path(),
		"--preflight",
		"--project-root", ProjectSettings.globalize_path("res://"),
		"--output-dir", ProjectSettings.globalize_path(str(_cfg.get("output_dir", "res://playtests"))),
		"--out-json", _preflight_json_path,
	]
	var wm := str(_cfg.get("whisper_model", ""))
	if not wm.is_empty():
		args.append_array(["--whisper-model", ProjectSettings.globalize_path(wm) if wm.begins_with("res://") else wm])

	_refresh_btn.disabled = true
	_test_btn.disabled = true
	_header_pill.text = "CHECKING..."
	_header_pill.add_theme_color_override("font_color", Color("ffd166"))
	_mic_diag_label.text = "Scanning microphones, ffmpeg, Whisper, and disk space..."
	_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))

	_preflight_pid = OS.create_process(_python_exe(), args)
	if _preflight_pid <= 0:
		_refresh_btn.disabled = false
		_apply_preflight_result({})


func _poll_preflight() -> void:
	if _preflight_pid <= 0:
		return
	if OS.is_process_running(_preflight_pid):
		return
	_preflight_pid = -1
	_refresh_btn.disabled = _runner_pid > 0
	var parsed: Variant = null
	if not _preflight_json_path.is_empty() and FileAccess.file_exists(_preflight_json_path):
		parsed = JSON.parse_string(FileAccess.get_file_as_string(_preflight_json_path))
	_apply_preflight_result(parsed if parsed is Dictionary else {})


func _apply_preflight_result(data: Dictionary) -> void:
	_preflight = data
	_mac_mic_bin = str(_preflight.get("macMicBin", ""))

	# Populate encoding / whisper / disk checklist
	var has_ff := bool(_preflight.get("ffmpeg", false)) and bool(_preflight.get("ffprobe", false))
	_set_check("encoding", "ok" if has_ff else "error", "ffmpeg + ffprobe ready" if has_ff else "Install ffmpeg (brew install ffmpeg)")
	var whisper_cli := str(_preflight.get("whisperCli", ""))
	var whisper_model := str(_preflight.get("whisperModel", ""))
	if not whisper_cli.is_empty() and not whisper_model.is_empty():
		_set_check("whisper", "ok", "%s (%s)" % [whisper_cli.get_file(), whisper_model.get_file()])
	elif not whisper_cli.is_empty():
		_set_check("whisper", "warn", "CLI ready, no model file found (optional)")
	else:
		_set_check("whisper", "muted", "Not installed (optional: brew install whisper-cpp)")
	var free_gb := float(_preflight.get("diskFreeGb", -1.0))
	if free_gb >= 5.0:
		_set_check("disk", "ok", "%.1f GB free" % free_gb)
	elif free_gb >= 3.0:
		_set_check("disk", "warn", "%.1f GB free (getting low)" % free_gb)
	elif free_gb >= 0.0:
		_set_check("disk", "error", "%.1f GB free (need at least 3 GB)" % free_gb)
	else:
		_set_check("disk", "warn", "Could not read free disk space")

	_populate_mic_devices()
	if _runner_pid <= 0:
		if _mic_check.button_pressed:
			_start_meter()
		else:
			_update_mic_ui_off()
	_refresh_header_pill()


func _populate_mic_devices() -> void:
	_devices.clear()
	_device_option.clear()
	var saved_uid := str(_prefs.get("mic_device_uid", ""))
	var select_idx := 0

	if OS.get_name() == "macOS":
		var mic_info: Dictionary = _preflight.get("mic", {}) if _preflight.get("mic") is Dictionary else {}
		var devs: Array = mic_info.get("devices", []) if mic_info.get("devices") is Array else []
		for i: int in devs.size():
			var d: Variant = devs[i]
			if not d is Dictionary:
				continue
			var dd: Dictionary = d as Dictionary
			_devices.append(dd)
			var label := str(dd.get("name", dd.get("uid", "Mic")))
			var extra: Array[String] = []
			if bool(dd.get("isDefault", false)):
				extra.append("Default")
			var tr := str(dd.get("transport", ""))
			if not tr.is_empty() and tr != "other":
				extra.append(tr)
			if bool(dd.get("muted", false)) or float(dd.get("volume", 1.0)) <= 0.01:
				extra.append("MUTED")
			if not extra.is_empty():
				label += " (%s)" % ", ".join(extra)
			_device_option.add_item(label)
			if not saved_uid.is_empty() and str(dd.get("uid", "")) == saved_uid:
				select_idx = _devices.size() - 1
	else:
		var names: PackedStringArray = AudioServer.get_input_device_list()
		for i: int in names.size():
			var n := str(names[i])
			var dd := {"uid": n, "name": n, "isDefault": i == 0, "muted": false, "volume": 1.0, "transport": "system"}
			_devices.append(dd)
			_device_option.add_item(n)
			if not saved_uid.is_empty() and n == saved_uid:
				select_idx = _devices.size() - 1

	if _devices.is_empty():
		_device_option.add_item("No microphone detected")
		_device_option.disabled = true
		_test_btn.disabled = true
	else:
		_device_option.disabled = _runner_pid > 0 or not _mic_check.button_pressed
		_test_btn.disabled = _runner_pid > 0 or _test_pid > 0 or not _mic_check.button_pressed or OS.get_name() != "macOS"
		_device_option.select(select_idx)


func _selected_device() -> Dictionary:
	var idx := _device_option.selected
	if idx >= 0 and idx < _devices.size():
		return _devices[idx]
	return {}


func _selected_device_uid() -> String:
	return str(_selected_device().get("uid", ""))


func _update_controller_check() -> void:
	var pads := Input.get_connected_joypads()
	if pads.is_empty():
		_set_check("controller", "ok", "Keyboard & Mouse (no gamepad connected)")
	else:
		var names: Array[String] = []
		for pid: int in pads:
			var n := Input.get_joy_name(pid).strip_edges()
			if not n.is_empty():
				names.append(n)
		_set_check("controller", "ok", "%s + Keyboard" % (", ".join(names) if not names.is_empty() else "Gamepad connected"))


func _update_game_audio_check() -> void:
	var out_dev := AudioServer.output_device
	var rate := int(AudioServer.get_mix_rate())
	_set_check("game_audio", "ok", "%s (%d Hz)" % [out_dev if not out_dev.is_empty() else "Default output", rate])


func _start_meter() -> void:
	_stop_meter()
	_stop_fallback_meter()
	_heard_voice = false
	_meter_started_ms = Time.get_ticks_msec()
	_privacy_btn.visible = false
	if _devices.is_empty():
		_vu_meter.call("set_levels", -96.0, -96.0, false, "NONE")
		_db_label.text = "No device"
		_mic_diag_label.text = "No microphone found. Connect a mic or uncheck Record Microphone."
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
		_set_check("mic", "error", "No input device found")
		return

	if OS.get_name() == "macOS":
		if _mac_mic_bin.is_empty() or not FileAccess.file_exists(_mac_mic_bin):
			_vu_meter.call("set_levels", -96.0, -96.0, false, "ERR")
			_mic_diag_label.text = "macOS mic helper could not compile (check Xcode Command Line Tools / swiftc)."
			_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
			_set_check("mic", "error", "mac_mic helper unavailable")
			return
		var cache := PlaytestConfig.cache_dir()
		_meter_status_path = cache.path_join("meter_%d.json" % OS.get_process_id())
		_meter_stop_path = cache.path_join("meter_%d.stop" % OS.get_process_id())
		DirAccess.remove_absolute(_meter_status_path)
		DirAccess.remove_absolute(_meter_stop_path)
		var args := [
			"meter",
			"--status", _meter_status_path,
			"--stop", _meter_stop_path,
			"--owner", str(OS.get_process_id()),
		]
		var uid := _selected_device_uid()
		if not uid.is_empty():
			args.append_array(["--device", uid])
		_meter_pid = OS.create_process(_mac_mic_bin, args)
		if _meter_pid <= 0:
			_mic_diag_label.text = "Failed to start live mic meter process."
			_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
			_set_check("mic", "error", "Meter failed to start")
		else:
			_mic_diag_label.text = "Opening %s... say 'testing 1-2-3' to verify your voice." % str(_selected_device().get("name", "microphone"))
			_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
			_set_check("mic", "warn", "Waiting for voice on %s" % str(_selected_device().get("name", "mic")))
	else:
		_start_fallback_meter()


func _stop_meter() -> void:
	if not _meter_stop_path.is_empty():
		var f := FileAccess.open(_meter_stop_path, FileAccess.WRITE)
		if f:
			f.close()
	if _meter_pid > 0:
		var deadline := Time.get_ticks_msec() + 300
		while OS.is_process_running(_meter_pid) and Time.get_ticks_msec() < deadline:
			OS.delay_msec(15)
		if OS.is_process_running(_meter_pid):
			OS.kill(_meter_pid)
	_meter_pid = -1


func _start_fallback_meter() -> void:
	var enable_input := bool(ProjectSettings.get_setting("audio/driver/enable_input", false))
	if not enable_input:
		_vu_meter.call("set_levels", -96.0, -96.0, false, "OFF")
		_db_label.text = "Input off"
		_mic_diag_label.text = "On Windows/Linux, enable Project Settings -> Audio -> Driver -> Enable Input for live mic preview."
		_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
		_set_check("mic", "warn", "Enable audio/driver/enable_input for preview")
		return
	_prev_input_device = AudioServer.input_device
	var uid := _selected_device_uid()
	if not uid.is_empty():
		AudioServer.input_device = uid
	_fallback_bus_idx = AudioServer.bus_count
	AudioServer.add_bus(_fallback_bus_idx)
	AudioServer.set_bus_name(_fallback_bus_idx, "PlaytestStudioMicPreview")
	# Attach AudioEffectCapture BEFORE muting the bus: bus effects run pre-fader,
	# whereas get_bus_peak_volume_left_db reads post-mute silence.
	_fallback_capture = AudioEffectCapture.new()
	_fallback_capture.buffer_length = 0.25
	AudioServer.add_bus_effect(_fallback_bus_idx, _fallback_capture)
	AudioServer.set_bus_mute(_fallback_bus_idx, true)
	_fallback_player = AudioStreamPlayer.new()
	_fallback_player.stream = AudioStreamMicrophone.new()
	_fallback_player.bus = "PlaytestStudioMicPreview"
	add_child(_fallback_player)
	_fallback_player.play()
	_fallback_max_peak = -96.0
	_fallback_heard = false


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


func _update_mic_ui_off() -> void:
	_vu_meter.call("set_levels", -96.0, -96.0, false, "OFF")
	_db_label.text = "Mic off"
	_mic_diag_label.text = "Microphone recording is turned off. Game video, audio, and controls will still be recorded."
	_mic_diag_label.add_theme_color_override("font_color", Color("94a3b8"))
	_privacy_btn.visible = false
	_set_check("mic", "muted", "Off (video + game audio only)")


func _on_mic_toggled(on: bool) -> void:
	_prefs["mic_enabled"] = on
	PlaytestConfig.save_prefs(_prefs)
	_device_option.disabled = not on or _devices.is_empty()
	_test_btn.disabled = not on or _devices.is_empty() or OS.get_name() != "macOS"
	if _runner_pid > 0:
		return
	if on:
		_start_meter()
	else:
		_stop_meter()
		_stop_fallback_meter()
		_update_mic_ui_off()
	_refresh_header_pill()


func _on_device_selected(_idx: int) -> void:
	var dev := _selected_device()
	_prefs["mic_device_uid"] = str(dev.get("uid", ""))
	_prefs["mic_device_name"] = str(dev.get("name", ""))
	PlaytestConfig.save_prefs(_prefs)
	if _mic_check.button_pressed and _runner_pid <= 0:
		_start_meter()


func _on_test_mic_pressed() -> void:
	if OS.get_name() != "macOS" or _mac_mic_bin.is_empty() or _test_pid > 0 or _runner_pid > 0:
		return
	_stop_meter()
	_stop_playback()
	var cache := PlaytestConfig.cache_dir()
	_test_out_path = cache.path_join("mic_test_%d.wav" % OS.get_process_id())
	_test_json_path = cache.path_join("mic_test_%d.json" % OS.get_process_id())
	DirAccess.remove_absolute(_test_out_path)
	DirAccess.remove_absolute(_test_json_path)
	_test_btn.disabled = true
	_test_btn.text = "Recording 2s..."
	_mic_diag_label.text = "Speak now for 2 seconds! Playing back right after..."
	_mic_diag_label.add_theme_color_override("font_color", Color("62d8df"))
	var uid := _selected_device_uid()
	var py_args := [
		_runner_script_path(),
		"--mic-test",
		"--mac-mic-bin", _mac_mic_bin,
		"--out-wav", _test_out_path,
		"--out-json", _test_json_path,
		"--seconds", "2.0",
	]
	if not uid.is_empty():
		py_args.append_array(["--device", uid])
	_test_pid = OS.create_process(_python_exe(), py_args)


func _poll_mic_test() -> void:
	if _test_pid <= 0:
		return
	if OS.is_process_running(_test_pid):
		return
	_test_pid = -1
	_test_btn.disabled = _runner_pid > 0 or not _mic_check.button_pressed or _devices.is_empty() or OS.get_name() != "macOS"
	_test_btn.text = "Test 2s"
	var raw := FileAccess.get_file_as_string(_test_json_path) if FileAccess.file_exists(_test_json_path) else ""
	var res: Variant = JSON.parse_string(raw) if not raw.is_empty() else null
	if res is Dictionary and bool((res as Dictionary).get("ok", false)):
		var d: Dictionary = res as Dictionary
		var pk := float(d.get("peakDb", -96.0))
		if pk > VOICE_HEARD_DB:
			_heard_voice = true
			_mic_diag_label.text = "2s test captured %.1f dB peak on %s! Playing back now..." % [pk, str(d.get("deviceName", "mic"))]
			_mic_diag_label.add_theme_color_override("font_color", Color("2ec4b6"))
			_playback_pid = OS.create_process("/usr/bin/afplay", [_test_out_path])
		else:
			_mic_diag_label.text = "2s test recorded SILENCE (%.1f dB)! Check hardware mute, selected mic, or open your MacBook lid." % pk
			_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
	else:
		var err := str((res as Dictionary).get("error", "Mic test failed.")) if res is Dictionary else "Mic test failed."
		_mic_diag_label.text = err
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
	if _mic_check.button_pressed and _runner_pid <= 0:
		_start_meter()


func _poll_meter() -> void:
	if not _mic_check.button_pressed:
		return
	if _test_pid > 0:
		return
	# When recording, read the live mic-live.json written by the active recorder!
	var path := _session_folder.path_join("mic-live.json") if (_runner_pid > 0 and not _session_folder.is_empty()) else _meter_status_path
	if OS.get_name() == "macOS":
		if path.is_empty() or not FileAccess.file_exists(path):
			return
		var raw := FileAccess.get_file_as_string(path)
		if raw.is_empty():
			return
		var parsed: Variant = JSON.parse_string(raw)
		if not parsed is Dictionary:
			return
		_apply_meter_snapshot(parsed as Dictionary)
	elif _fallback_capture != null:
		var avail := _fallback_capture.get_frames_available()
		if avail <= 0:
			return
		var buf: PackedVector2Array = _fallback_capture.get_buffer(avail)
		var peak_lin := 0.0
		var sum_sq := 0.0
		for v: Vector2 in buf:
			var ax := absf(v.x)
			var ay := absf(v.y)
			peak_lin = maxf(peak_lin, maxf(ax, ay))
			sum_sq += v.x * v.x + v.y * v.y
		var rms_lin := sqrt(sum_sq / maxf(1.0, float(buf.size() * 2)))
		var peak := maxf(-96.0, linear_to_db(peak_lin)) if peak_lin > 1e-6 else -96.0
		var rms := maxf(-96.0, linear_to_db(rms_lin)) if rms_lin > 1e-6 else -96.0
		if peak > _fallback_max_peak:
			_fallback_max_peak = peak
		if peak > VOICE_HEARD_DB:
			_fallback_heard = true
			_heard_voice = true
		var tag := "LIVE" if _fallback_heard else "SPEAK"
		_vu_meter.call("set_levels", rms, peak, true, tag)
		_db_label.text = "%.1f dB" % peak
		if _fallback_heard:
			_mic_diag_label.text = "Mic live (peak %.1f dB). Ready to record." % _fallback_max_peak
			_mic_diag_label.add_theme_color_override("font_color", Color("2ec4b6"))
			_set_check("mic", "ok", "Live (%.1f dB)" % _fallback_max_peak)
		else:
			_mic_diag_label.text = "Speak into your mic to test levels (currently %.1f dB)." % peak
			_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
			_set_check("mic", "warn", "Waiting for voice")
		_refresh_header_pill()


func _apply_meter_snapshot(snap: Dictionary) -> void:
	_meter_state = snap
	var st := str(snap.get("state", ""))
	var dev_name := str(snap.get("deviceName", "Microphone"))
	var rms := float(snap.get("rmsDb", -96.0))
	var peak := float(snap.get("peakDb", -96.0))
	var max_peak := float(snap.get("maxPeakDb", -96.0))
	var muted := bool(snap.get("muted", false))
	var vol := float(snap.get("volume", 1.0))
	var transport := str(snap.get("transport", ""))
	var clamshell := bool(snap.get("clamshellClosed", false))
	var heard := bool(snap.get("heardSignal", false))
	if heard:
		_heard_voice = true

	if st == "denied":
		_vu_meter.call("set_levels", -96.0, -96.0, false, "BLOCKED")
		_db_label.text = "Blocked"
		_mic_diag_label.text = "macOS blocked microphone access. Allow Godot in Privacy & Security -> Microphone, then click Refresh."
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
		_privacy_btn.visible = true
		_set_check("mic", "error", "Permission denied in macOS Privacy")
		_refresh_header_pill()
		return
	if st == "not-determined":
		_vu_meter.call("set_levels", -96.0, -96.0, false, "ALLOW")
		_db_label.text = "Waiting"
		_mic_diag_label.text = "Click Allow on the macOS microphone permission dialog."
		_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
		_privacy_btn.visible = true
		_set_check("mic", "warn", "Waiting for macOS permission")
		_refresh_header_pill()
		return
	if st == "error" or st == "no-device":
		_vu_meter.call("set_levels", -96.0, -96.0, false, "ERR")
		_db_label.text = "Error"
		_mic_diag_label.text = str(snap.get("error", "Microphone error"))
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
		_set_check("mic", "error", str(snap.get("error", "Error")))
		_refresh_header_pill()
		return

	_privacy_btn.visible = false
	_db_label.text = ("%.1f dB (pk %.0f)" % [peak, max_peak]) if max_peak > -95.0 else ("%.1f dB" % peak)

	if muted or vol <= 0.01:
		_vu_meter.call("set_levels", rms, peak, true, "MUTED")
		_mic_diag_label.text = "%s is MUTED (or input volume is 0%%) in macOS Sound Settings!" % dev_name
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
		_set_check("mic", "error", "%s is muted in macOS" % dev_name)
	elif clamshell and transport == "built-in" and not _heard_voice:
		_vu_meter.call("set_levels", rms, peak, true, "LID SHUT")
		_mic_diag_label.text = "MacBook lid is CLOSED! Apple hardware disconnects %s when shut. Open the lid or pick a USB/headset/iPhone mic, then click Refresh." % dev_name
		_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
		_set_check("mic", "error", "Lid closed: built-in mic hardware-muted")
	elif _heard_voice:
		_vu_meter.call("set_levels", rms, peak, true, "LIVE")
		_mic_diag_label.text = "Mic live on %s (vol %d%%, peak %.1f dB). Good to go!" % [dev_name, roundi(vol * 100.0), max_peak]
		_mic_diag_label.add_theme_color_override("font_color", Color("2ec4b6"))
		_set_check("mic", "ok", "%s live (%.0f dB)" % [dev_name, max_peak])
	else:
		var elapsed_s := float(Time.get_ticks_msec() - _meter_started_ms) / 1000.0
		if max_peak <= SILENCE_FLOOR_DB and elapsed_s >= 1.2:
			_vu_meter.call("set_levels", rms, peak, true, "SILENT")
			_mic_diag_label.text = "Hearing pure silence (%.0f dB) on %s! Check hardware mute or pick another mic." % [peak, dev_name]
			_mic_diag_label.add_theme_color_override("font_color", Color("ef476f"))
			_set_check("mic", "error", "Silent (%.0f dB) on %s" % [peak, dev_name])
		else:
			_vu_meter.call("set_levels", rms, peak, true, "SPEAK")
			_mic_diag_label.text = "%s open (vol %d%%, noise floor %.1f dB). Say 'testing 1-2-3' to verify your voice." % [dev_name, roundi(vol * 100.0), peak]
			_mic_diag_label.add_theme_color_override("font_color", Color("ffd166"))
			_set_check("mic", "warn", "Say something to verify %s" % dev_name)
	_refresh_header_pill()


func _refresh_header_pill() -> void:
	if _runner_pid > 0:
		_header_pill.text = "● RECORDING"
		_header_pill.add_theme_color_override("font_color", Color("ef476f"))
		return
	var has_ff := bool(_preflight.get("ffmpeg", false)) and bool(_preflight.get("ffprobe", false))
	var free_gb := float(_preflight.get("diskFreeGb", 10.0))
	if not has_ff or (free_gb >= 0.0 and free_gb < 3.0):
		_header_pill.text = "SETUP NEEDED"
		_header_pill.add_theme_color_override("font_color", Color("ef476f"))
	elif not _mic_check.button_pressed or _heard_voice:
		_header_pill.text = "● READY TO RECORD"
		_header_pill.add_theme_color_override("font_color", Color("2ec4b6"))
	else:
		var st := str(_meter_state.get("state", ""))
		var pk := float(_meter_state.get("maxPeakDb", -96.0))
		var lid_blocked := bool(_meter_state.get("clamshellClosed", false)) and str(_meter_state.get("transport", "")) == "built-in"
		if st in ["denied", "error", "no-device"] or bool(_meter_state.get("muted", false)) or lid_blocked or pk <= SILENCE_FLOOR_DB:
			_header_pill.text = "CHECK MICROPHONE"
			_header_pill.add_theme_color_override("font_color", Color("ef476f"))
		else:
			_header_pill.text = "SPEAK TO TEST MIC"
			_header_pill.add_theme_color_override("font_color", Color("ffd166"))


func _request_start(mode: String) -> void:
	if _runner_pid > 0:
		return
	if _test_pid > 0:
		_status_label.text = "Waiting for the 2-second mic test to finish first."
		return
	if _preflight_pid > 0:
		_status_label.text = "Waiting for pre-flight check to finish first."
		return
	_stop_playback()
	if _mic_check.button_pressed and not _heard_voice:
		_pending_start_mode = mode
		_show_silent_mic_guard()
		return
	_start_recording(mode, _mic_check.button_pressed)


func _show_silent_mic_guard() -> void:
	if is_instance_valid(_guard_dialog):
		_guard_dialog.queue_free()
	_guard_dialog = ConfirmationDialog.new()
	_guard_dialog.title = "Microphone Has Not Heard Your Voice"
	var reason := _mic_diag_label.text
	_guard_dialog.dialog_text = "%s\n\nDo you want to go back and fix your mic, record without mic, or record anyway?" % reason
	_guard_dialog.ok_button_text = "Record Anyway"
	_guard_dialog.cancel_button_text = "Go Back & Test Mic"
	_guard_dialog.add_button("Record Without Mic", false, "no_mic")
	_guard_dialog.confirmed.connect(func() -> void:
		_start_recording(_pending_start_mode, true))
	_guard_dialog.custom_action.connect(func(action: StringName) -> void:
		if str(action) == "no_mic":
			_guard_dialog.hide()
			_start_recording(_pending_start_mode, false))
	add_child(_guard_dialog)
	_guard_dialog.popup_centered()


func _start_recording(mode: String, with_mic: bool) -> void:
	if _runner_pid > 0:
		return
	_stop_meter()
	_stop_fallback_meter()
	var out_root := ProjectSettings.globalize_path(str(_cfg.get("output_dir", "res://playtests")))
	var stamp := Time.get_datetime_string_from_system().replace("-", "").replace(":", "").replace("T", "-")
	var session := "%s-%d-%d" % [stamp, OS.get_process_id(), Time.get_ticks_usec()]
	var session_path := out_root.path_join(session)
	if DirAccess.make_dir_recursive_absolute(session_path) != OK:
		_status_label.text = "Could not create playtest session folder: " + session_path
		return
	var gdignore := FileAccess.open(out_root.path_join(".gdignore"), FileAccess.WRITE)
	if gdignore:
		gdignore.close()

	var args := [
		_runner_script_path(),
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
		"--quick-seconds", str(int(_cfg.get("quick_seconds", 20))),
		"--max-seconds", str(int(_cfg.get("max_seconds", 3600))),
		"--game-events-subdir", str(_cfg.get("game_events_subdir", "playtests")),
	]
	var main_scene := str(_cfg.get("main_scene", ""))
	if not main_scene.is_empty():
		args.append_array(["--main-scene", main_scene])
	var uid := _selected_device_uid()
	if with_mic and not uid.is_empty() and (OS.get_name() == "macOS" or uid != "Default"):
		args.append_array(["--mic-device", uid])
	var wm := str(_cfg.get("whisper_model", ""))
	if not wm.is_empty():
		args.append_array(["--whisper-model", ProjectSettings.globalize_path(wm) if wm.begins_with("res://") else wm])
	var pre_check := str(_cfg.get("pre_check_script", ""))
	if not pre_check.is_empty():
		args.append_array(["--pre-check-script", ProjectSettings.globalize_path(pre_check) if pre_check.begins_with("res://") else pre_check])

	_runner_pid = OS.create_process(_python_exe(), args)
	if _runner_pid <= 0:
		_status_label.text = "Could not start Playtest Studio runner (check Python 3)."
		if _mic_check.button_pressed:
			_start_meter()
		return

	_session_folder = session_path
	_last_status_raw = ""
	_status_label.text = "Launching game... Tap Select or F8 to mark moments, F9 or close window to finish."
	_detail_label.text = "Session: %s" % session
	_set_recording_ui(true)
	_refresh_header_pill()


func _stop_recording() -> void:
	if _runner_pid <= 0 or _session_folder.is_empty():
		return
	var flag := FileAccess.open(_session_folder.path_join("stop"), FileAccess.WRITE)
	if flag:
		flag.close()
	_btn_stop.disabled = true
	_status_label.text = "Stopping recording and building report..."


func _set_recording_ui(recording: bool) -> void:
	_btn_full.visible = not recording
	_btn_quick.visible = not recording
	_btn_stop.visible = recording
	_btn_stop.disabled = false
	_mic_check.disabled = recording
	_device_option.disabled = recording or not _mic_check.button_pressed or _devices.is_empty()
	_refresh_btn.disabled = recording
	_test_btn.disabled = recording or not _mic_check.button_pressed or _devices.is_empty() or OS.get_name() != "macOS"
	for b: Button in _quick_start_buttons:
		b.disabled = recording
	if recording:
		_btn_play.disabled = true
		_btn_report.disabled = true
		_btn_folder.disabled = false


func _launch_quick_start(entry: Dictionary) -> void:
	if _runner_pid > 0:
		return
	var scene := str(entry.get("scene", ""))
	if scene.is_empty():
		_status_label.text = "Quick start '%s' has no scene configured in playtest.cfg." % str(entry.get("label", ""))
		return
	var cmd_args: Array[String] = ["--path", ProjectSettings.globalize_path("res://"), "--scene", scene]
	var extra: Variant = entry.get("args", [])
	if extra is Array and not (extra as Array).is_empty():
		cmd_args.append("--")
		for a: Variant in (extra as Array):
			cmd_args.append(str(a))
	_quick_preview_pid = OS.create_process(OS.get_executable_path(), cmd_args)
	if _quick_preview_pid > 0:
		_status_label.text = "Opened saving-off preview: %s" % str(entry.get("label", scene))
	else:
		_status_label.text = "Could not launch preview scene: %s" % scene


func _scan_latest_session() -> void:
	var out_root := ProjectSettings.globalize_path(str(_cfg.get("output_dir", "res://playtests")))
	if not DirAccess.dir_exists_absolute(out_root):
		return
	var dirs := DirAccess.get_directories_at(out_root)
	dirs.sort()
	dirs.reverse()
	for d: String in dirs:
		var full := out_root.path_join(d)
		if FileAccess.file_exists(full.path_join("screen.mp4")):
			_session_folder = full
			_update_session_footer(full)
			break


func _update_session_footer(folder: String) -> void:
	var has_mp4 := FileAccess.file_exists(folder.path_join("screen.mp4"))
	var has_rep := FileAccess.file_exists(folder.path_join("report.md"))
	_btn_play.disabled = not has_mp4
	_btn_report.disabled = not has_rep
	_btn_folder.disabled = not DirAccess.dir_exists_absolute(folder)
	var rec_path := folder.path_join("recording.json")
	if FileAccess.file_exists(rec_path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(rec_path))
		if parsed is Dictionary:
			var m: Dictionary = parsed as Dictionary
			var secs := float(m.get("seconds", 0.0))
			var g_db := float(m.get("gameDb", -100.0))
			var mic_txt := "Mic off"
			if bool(m.get("mic", false)):
				var m_db := float(m.get("micDb", -100.0))
				mic_txt = "Mic %.1f dB%s" % [m_db, " (SILENT!)" if m_db < -48.0 else ""]
			var marks := int(m.get("markers", 0))
			_last_session_label.text = "Latest: %s  ·  %.1fs  ·  Game %.1f dB  ·  %s  ·  %d mark%s" % [
				folder.get_file(), secs, g_db, mic_txt, marks, "" if marks == 1 else "s"]
			return
	_last_session_label.text = "Latest session: %s" % folder.get_file()


func _poll_session() -> void:
	if _runner_pid <= 0:
		return
	var running := OS.is_process_running(_runner_pid)
	var st_path := _session_folder.path_join("status.json")
	var raw := FileAccess.get_file_as_string(st_path) if FileAccess.file_exists(st_path) else ""
	var state: Dictionary = {}
	if not raw.is_empty():
		var parsed: Variant = JSON.parse_string(raw)
		if parsed is Dictionary:
			state = parsed as Dictionary
	if raw != _last_status_raw and not state.is_empty():
		_last_status_raw = raw
		_status_label.text = str(state.get("message", ""))
		if bool(state.get("movie", false)):
			_btn_play.disabled = false
			_btn_stop.visible = false
		if state.has("seconds"):
			var mic_part := "Mic off"
			if bool(state.get("mic", false)):
				var mdb := float(state.get("micDb", -100.0))
				mic_part = "Mic quiet (%.1f dB)" % mdb if mdb < -48.0 else "Mic OK (%.1f dB)" % mdb
			var gdb := float(state.get("gameDb", -100.0))
			var game_part := "Game quiet" if gdb < -60.0 else "Game OK (%.1f dB)" % gdb
			_detail_label.text = "%.1fs video  ·  %s  ·  %s  ·  %d actions  ·  %d marks" % [
				float(state.get("seconds", 0.0)), game_part, mic_part,
				int(state.get("actions", 0)), int(state.get("markers", 0))]
	if not running:
		if not bool(state.get("done", false)):
			_status_label.text = "Recorder stopped unexpectedly. Click Open Folder to inspect review.log."
		_runner_pid = -1
		_set_recording_ui(false)
		_update_session_footer(_session_folder)
		if _mic_check.button_pressed and visible:
			_start_meter()
		_refresh_header_pill()
		grab_focus()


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
	if now - _last_pad_poll >= POLL_PAD_MS:
		_last_pad_poll = now
		_update_controller_check()

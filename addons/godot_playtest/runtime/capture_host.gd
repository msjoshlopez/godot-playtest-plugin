extends Node
## Universal runtime capture host for Godot Playtest Studio.
## Launched as the entry scene during a recorded playtest, dynamically loads the
## project's main scene as a sibling under get_tree().root, and stays alive across
## scene transitions while capturing 30 fps video, Master bus audio, frame spikes,
## inputs, and player markers.
##
## If the game defines its own recorder (e.g., writing user://playtests/<session>/events.jsonl)
## and looks for get_node_or_null("Capture").frame_costs(), this host attaches a lightweight
## "Capture" proxy onto the active scene so both custom and zero-config games work cleanly.

const RESERVE_BYTES := 2 * 1024 * 1024 * 1024
const SPIKE_GAP_MS := 50.0
const QUIET_MS := 100  # No sound data for this long means Godot has put the quiet bus to sleep
const MARK_BUTTONS := [JOY_BUTTON_LEFT_STICK, JOY_BUTTON_MISC1]

var _folder: String = ""
var _session_id: String = ""
var _project_name: String = "Godot Game"
var _target_scene: String = ""
var _fps: int = 30
var _target_size: Vector2i = Vector2i(1280, 720)
var _limit_s: int = 3600
var _quick_mode: bool = false
var _mic_on: bool = true

var _video: FileAccess = null
var _audio: FileAccess = null
var _mix := AudioEffectCapture.new()
var _mix_added: bool = false
var _sound_frames: int = 0
var _last_sound_ms: int = 0
var _connected: bool = false

var _start_ms: int = -1
var _ready_ticks_ms: int = 0
var _start_unix: int = 0
var _count: int = 0
var _duplicates: int = 0
var _last_frame: PackedByteArray = PackedByteArray()
var _encoder: int = -1
var _encoded: Array[PackedByteArray] = []
var _pending_frame: int = 0
var _empty_frames: int = 0
var _last_second: int = -1
var _stop_reason: String = "quit"

# Per-frame timing diagnostics exposed via frame_costs()
var _pending_read_us: int = 0
var _pending_write_us: int = 0
var _read_us: int = 0
var _write_us: int = 0
var _housekeeping_us: int = 0

# Generic zero-config event logger (fallback if the game has no custom recorder)
var _event_file: FileAccess = null
var _event_start_ms: int = 0
var _last_scene_name: String = ""
var _last_frame_us: int = 0
var _physics_steps: int = 0
var _first_physics_us: int = 0
var _generic_marks: int = 0
var _last_flush_ms: int = 0
var _tracked_actions: Array[StringName] = []
var _held_actions: Dictionary = {}
var _game_owns_markers: bool = false
var _mic_silent_warning: String = ""

# Subtle corner toast for generic markers
var _toast_layer: CanvasLayer = null
var _toast_label: Label = null
var _toast_until_ms: int = 0

# Lightweight proxy attached as child "Capture" on the active game scene
class CaptureProxy extends Node:
	var host: Node = null
	func frame_costs() -> Dictionary:
		if is_instance_valid(host) and host.has_method("frame_costs"):
			return host.frame_costs()
		return {}


func frame_costs() -> Dictionary:
	return {
		"readbackMs": snappedf(_read_us / 1000.0, 0.01),
		"videoWriteMs": snappedf(_write_us / 1000.0, 0.01),
		"captureProcessMs": snappedf(_housekeeping_us / 1000.0, 0.01),
	}


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	add_to_group("playtest")
	_ready_ticks_ms = Time.get_ticks_msec()
	_project_name = str(ProjectSettings.get_setting("application/config/name", "Godot Game"))
	_target_scene = str(ProjectSettings.get_setting("application/run/main_scene", ""))

	var args := OS.get_cmdline_user_args()
	if not args.has("--record-playtest"):
		push_error("PlaytestCaptureHost: missing --record-playtest argument.")
		get_tree().quit(1)
		return

	var out_dir := ""
	for arg: String in args:
		if arg.begins_with("--playtest-session="):
			_session_id = arg.trim_prefix("--playtest-session=")
		elif arg.begins_with("--playtest-out="):
			out_dir = arg.trim_prefix("--playtest-out=")
		elif arg.begins_with("--playtest-scene="):
			_target_scene = arg.trim_prefix("--playtest-scene=")
		elif arg.begins_with("--playtest-fps="):
			_fps = clampi(int(arg.trim_prefix("--playtest-fps=")), 10, 60)
		elif arg.begins_with("--playtest-size="):
			var parts := arg.trim_prefix("--playtest-size=").split("x")
			if parts.size() == 2:
				_target_size = Vector2i(clampi(int(parts[0]), 320, 3840), clampi(int(parts[1]), 180, 2160))
		elif arg.begins_with("--playtest-limit="):
			_limit_s = maxi(5, int(arg.trim_prefix("--playtest-limit=")))
		elif arg == "--quick":
			_quick_mode = true
		elif arg.begins_with("--playtest-mic="):
			_mic_on = arg.trim_prefix("--playtest-mic=") != "off"

	if _session_id.is_empty() or not _session_id.is_valid_filename():
		push_error("PlaytestCaptureHost: invalid session id.")
		get_tree().quit(1)
		return
	_folder = out_dir if not out_dir.is_empty() else ProjectSettings.globalize_path("res://playtests").path_join(_session_id)
	if not FileAccess.file_exists(_folder.path_join("pending")):
		push_error("PlaytestCaptureHost: missing pending token in " + _folder)
		get_tree().quit(1)
		return

	_video = FileAccess.open(_folder.path_join("frames.mjpg"), FileAccess.WRITE)
	_audio = FileAccess.open(_folder.path_join("mix.f32"), FileAccess.WRITE)
	if _video == null or _audio == null:
		push_error("PlaytestCaptureHost: could not open frames.mjpg or mix.f32.")
		get_tree().quit(1)
		return

	_open_generic_event_log()
	RenderingServer.frame_post_draw.connect(_on_frame_post_draw)
	_connected = true
	_mount_target_scene.call_deferred()


func _mount_target_scene() -> void:
	if _target_scene.is_empty() or not ResourceLoader.exists(_target_scene):
		push_error("PlaytestCaptureHost: target scene not found: " + _target_scene)
		_stop("missing scene")
		return
	var packed := load(_target_scene) as PackedScene
	if packed == null:
		push_error("PlaytestCaptureHost: failed to load scene: " + _target_scene)
		_stop("scene load error")
		return
	var game := packed.instantiate()
	if game == null:
		_stop("scene instantiate error")
		return
	_attach_proxy(game)
	get_tree().root.add_child(game)
	get_tree().current_scene = game
	_last_scene_name = game.name
	_game_owns_markers = _detect_game_recorder(game)
	_log_generic("scene-enter", {"scene": _last_scene_name, "file": _target_scene})


func _attach_proxy(scene_node: Node) -> void:
	if not is_instance_valid(scene_node):
		return
	if scene_node.get_node_or_null("Capture") != null:
		return
	var proxy := CaptureProxy.new()
	proxy.name = "Capture"
	proxy.host = self
	scene_node.add_child(proxy)


func _detect_game_recorder(scene_node: Node) -> bool:
	if not is_instance_valid(scene_node):
		return false
	# Explicit opt-in for games with their own marker handling, or a built-in PlaytestRecorder node
	if scene_node.has_method("owns_playtest_markers") and bool(scene_node.call("owns_playtest_markers")):
		return true
	if scene_node.is_in_group("playtest_custom_markers"):
		return true
	var rec: Variant = scene_node.get("_recorder")
	if rec is Node and (rec as Node).has_method("mark") and (rec as Node).has_method("record"):
		return true
	return false


func _open_generic_event_log() -> void:
	_event_file = FileAccess.open(_folder.path_join("generic_events.jsonl"), FileAccess.WRITE)
	if _event_file == null:
		return
	_event_start_ms = Time.get_ticks_msec()
	_last_flush_ms = _event_start_ms
	for act: StringName in InputMap.get_actions():
		var s := String(act)
		if not s.begins_with("ui_"):
			_tracked_actions.append(act)
	if _tracked_actions.is_empty():
		for act: StringName in InputMap.get_actions():
			_tracked_actions.append(act)
	var eng := Engine.get_version_info()
	var ver := "%d.%d.%d" % [int(eng.get("major", 4)), int(eng.get("minor", 0)), int(eng.get("patch", 0))]
	_event_file.store_line(JSON.stringify({
		"type": "header",
		"schema": 1,
		"sessionId": _session_id,
		"startUnixMs": int(Time.get_unix_time_from_system() * 1000.0),
		"startIso": Time.get_datetime_string_from_system(true),
		"startTicksMs": _event_start_ms,
		"game": _project_name,
		"engine": ver,
		"build": "editor" if OS.has_feature("editor") else "export",
		"generic": true,
	}))
	_event_file.flush()


## Games add their own moments to the report with one line, from any node:
##   get_tree().call_group("playtest", "log_event", "death", {"by": "slime"})
## Outside a recording nobody is in that group, so the line does nothing.
func log_event(kind: String, details: Dictionary = {}) -> void:
	var row := details.duplicate()
	if not row.has("scene"):
		row["scene"] = _last_scene_name
	_log_generic(kind, row)


func _log_generic(kind: String, payload: Dictionary = {}) -> void:
	if _event_file == null:
		return
	var row := {"t": Time.get_ticks_msec() - _event_start_ms, "type": kind}
	row.merge(payload)
	_event_file.store_line(JSON.stringify(row))


func _on_frame_post_draw() -> void:
	var now := Time.get_ticks_msec()
	if _start_ms < 0:
		_start_ms = now
		_start_unix = int(Time.get_unix_time_from_system() * 1000.0)
		_mix.buffer_length = 3.0
		AudioServer.add_bus_effect(0, _mix)
		_mix_added = true
		_last_sound_ms = now
	var target := mini(floori((now - _start_ms) * _fps / 1000.0), _limit_s * _fps - 1)
	if _encoder >= 0:
		if not WorkerThreadPool.is_task_completed(_encoder):
			return
		var write_start := Time.get_ticks_usec()
		_write_frame()
		_pending_write_us += Time.get_ticks_usec() - write_start
	if _count > target:
		return
	var read_start := Time.get_ticks_usec()
	var vp := get_viewport()
	var tex := vp.get_texture() if vp != null else null
	var image := tex.get_image() if tex != null else null
	_pending_read_us += Time.get_ticks_usec() - read_start
	if image == null or image.is_empty():
		_empty_frames += 1
		if _empty_frames >= 30:
			_stop("missing video")
		return
	_empty_frames = 0
	_pending_frame = target
	_encoder = WorkerThreadPool.add_task(_compress.bind(image, _encoded, _target_size))


static func _compress(image: Image, result: Array[PackedByteArray], target_size: Vector2i) -> void:
	if image.get_size() != target_size:
		image.resize(target_size.x, target_size.y, Image.INTERPOLATE_BILINEAR)
	image.convert(Image.FORMAT_RGB8)
	result.append(image.save_jpg_to_buffer(0.88))


func _write_frame() -> void:
	WorkerThreadPool.wait_for_task_completion(_encoder)
	_encoder = -1
	while _count < _pending_frame and not _last_frame.is_empty():
		_video.store_buffer(_last_frame)
		_duplicates += 1
		_count += 1
	if not _encoded.is_empty():
		_last_frame = _encoded.pop_back()
		_video.store_buffer(_last_frame)
		_count += 1


func _physics_process(_delta: float) -> void:
	if _physics_steps == 0:
		_first_physics_us = Time.get_ticks_usec()
	_physics_steps += 1


func _process(_delta: float) -> void:
	var proc_start_us := Time.get_ticks_usec()
	_read_us = _pending_read_us
	_write_us = _pending_write_us
	_pending_read_us = 0
	_pending_write_us = 0

	_housekeeping()
	_housekeeping_us = Time.get_ticks_usec() - proc_start_us

	# Track current scene changes and keep the Capture proxy attached
	var cur := get_tree().current_scene
	if is_instance_valid(cur) and cur != self:
		if cur.get_node_or_null("Capture") == null:
			_attach_proxy(cur)
		if cur.name != _last_scene_name:
			_last_scene_name = cur.name
			_game_owns_markers = _detect_game_recorder(cur)
			_log_generic("scene-enter", {"scene": _last_scene_name, "file": cur.scene_file_path})

	# Measure frame spikes for the generic log
	var now_us := Time.get_ticks_usec()
	var prev_us := _last_frame_us
	_last_frame_us = now_us
	var steps := _physics_steps
	_physics_steps = 0
	if prev_us > 0 and proc_start_us >= prev_us:
		var gap_ms := (now_us - prev_us) / 1000.0
		if gap_ms >= SPIKE_GAP_MS:
			var physics_ms := (proc_start_us - _first_physics_us) / 1000.0 if steps > 0 else 0.0
			var process_ms := (now_us - proc_start_us) / 1000.0
			var detail := {
				"gapMs": snappedf(gap_ms, 0.01),
				"workMs": snappedf(physics_ms + process_ms, 0.01),
				"physicsSteps": steps,
				"physicsMs": snappedf(physics_ms, 0.01),
				"processMs": snappedf(process_ms, 0.01),
				"scene": _last_scene_name,
				"mode": "paused" if get_tree().paused else "playing",
			}
			detail.merge(frame_costs())
			_log_generic("frame-spike", detail)

	# Hide marker toast after 1.6s
	if is_instance_valid(_toast_layer) and _toast_until_ms > 0 and Time.get_ticks_msec() >= _toast_until_ms:
		_toast_layer.visible = false
		_toast_until_ms = 0

	# Periodic flush
	var now_ms := Time.get_ticks_msec()
	if _event_file != null and now_ms - _last_flush_ms >= 1000:
		_last_flush_ms = now_ms
		_event_file.flush()


func _housekeeping() -> void:
	# Always honor stop file and time limit even before the first frame draws (e.g., headless or stalled load)
	if not _folder.is_empty() and FileAccess.file_exists(_folder.path_join("stop")):
		_stop("stopped")
		return
	if _start_ms < 0:
		if _ready_ticks_ms > 0 and floori((Time.get_ticks_msec() - _ready_ticks_ms) / 1000.0) >= _limit_s:
			_stop("timer")
		return
	_drain()
	var elapsed := floori((Time.get_ticks_msec() - _start_ms) / 1000.0)
	if elapsed == _last_second:
		return
	_last_second = elapsed
	if elapsed >= _limit_s:
		_stop("timer")
		return
	var dir := DirAccess.open(_folder)
	if dir != null:
		var free := dir.get_space_left()
		if free > 0 and free < RESERVE_BYTES + int(_video.get_position() * 0.5):
			_stop("low space")
			return
	if _video.get_error() != OK or _audio.get_error() != OK:
		_stop("write error")
		return

	# Check live microphone health written by mac_mic record (including mid-session cutouts!)
	_mic_silent_warning = ""
	if _mic_on and elapsed >= 6:
		var mic_live := _folder.path_join("mic-live.json")
		if FileAccess.file_exists(mic_live):
			var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(mic_live))
			if parsed is Dictionary:
				var d: Dictionary = parsed as Dictionary
				var now_unix := int(Time.get_unix_time_from_system() * 1000.0)
				var last_buf_ms := int(d.get("lastBufferMs", 0))
				var recent_pk := float(d.get("recentPeakDb", -96.0))
				var stalled := (last_buf_ms > 0 and now_unix - last_buf_ms > 2000) or (last_buf_ms == 0 and elapsed >= 8)
				if bool(d.get("muted", false)) or float(d.get("volume", 1.0)) <= 0.01:
					_mic_silent_warning = "[MIC MUTED!]  "
				elif bool(d.get("clamshellClosed", false)) and str(d.get("transport", "")) == "built-in" and recent_pk <= -80.0:
					_mic_silent_warning = "[MIC LID SHUT!]  "
				elif stalled:
					_mic_silent_warning = "[MIC STOPPED!]  "
				elif recent_pk <= -80.0:
					_mic_silent_warning = "[MIC SILENT!]  "

	var clock := "%ds left" % (_limit_s - elapsed) if _quick_mode else "%02d:%02d" % [floori(elapsed / 60.0), elapsed % 60]
	DisplayServer.window_set_title("%sREC  |  %s  %s  |  F8 Mark  |  F9 Finish" % [_mic_silent_warning, _project_name, clock])


func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		var kev := event as InputEventKey
		if kev.pressed and not kev.echo and kev.physical_keycode == KEY_F9:
			get_viewport().set_input_as_handled()
			_stop("F9")
			return
		if kev.pressed and not kev.echo and kev.physical_keycode == KEY_F8 and not _game_owns_markers:
			_emit_generic_marker("key")
			return
	elif event is InputEventJoypadButton:
		var jev := event as InputEventJoypadButton
		if jev.pressed and jev.button_index in MARK_BUTTONS and not _game_owns_markers:
			_emit_generic_marker("pad")
			return

	# Record generic action presses/releases for games without a custom recorder
	if _event_file != null and not (event is InputEventMouseMotion):
		for act: StringName in _tracked_actions:
			if event.is_action_pressed(act, false):
				_held_actions[act] = true
				_log_generic("input", {"action": String(act), "down": true, "device": "pad" if (event is InputEventJoypadButton or event is InputEventJoypadMotion) else "key"})
			elif event.is_action_released(act) and _held_actions.get(act, false):
				_held_actions[act] = false
				_log_generic("input", {"action": String(act), "down": false, "device": "pad" if (event is InputEventJoypadButton or event is InputEventJoypadMotion) else "key"})


func _emit_generic_marker(source: String) -> void:
	_generic_marks += 1
	_log_generic("marker", {"n": _generic_marks, "source": source, "scene": _last_scene_name, "mode": "paused" if get_tree().paused else "playing"})
	_show_marker_toast("Marked #%d" % _generic_marks)


func _show_marker_toast(text: String) -> void:
	if not is_instance_valid(_toast_layer):
		_toast_layer = CanvasLayer.new()
		_toast_layer.layer = 120
		add_child(_toast_layer)
		var panel := PanelContainer.new()
		panel.position = Vector2(18, 18)
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(0.06, 0.09, 0.12, 0.88)
		sb.border_color = Color("2ec4b6")
		sb.set_border_width_all(2)
		sb.set_corner_radius_all(6)
		sb.content_margin_left = 12
		sb.content_margin_right = 12
		sb.content_margin_top = 6
		sb.content_margin_bottom = 6
		panel.add_theme_stylebox_override("panel", sb)
		_toast_layer.add_child(panel)
		_toast_label = Label.new()
		_toast_label.add_theme_font_size_override("font_size", 16)
		_toast_label.add_theme_color_override("font_color", Color("fff6dc"))
		panel.add_child(_toast_label)
	_toast_label.text = text
	_toast_layer.visible = true
	_toast_until_ms = Time.get_ticks_msec() + 1600


func _stop(reason: String) -> void:
	_stop_reason = reason
	get_tree().quit()


func _drain() -> void:
	if _start_ms < 0 or _audio == null:
		return
	var now := Time.get_ticks_msec()
	var frames := _mix.get_frames_available()
	# Godot 4.8 stops feeding capture effects once the bus has been quiet for a few seconds. Write that
	# silence ourselves, or every later sound lands too early against the video.
	if now - _last_sound_ms >= QUIET_MS:
		var rate := AudioServer.get_mix_rate()
		var behind := int((now - _start_ms) * rate / 1000.0) - _sound_frames - frames
		if behind > (0 if frames == 0 else int(rate * QUIET_MS / 1000.0)):
			var silence := PackedByteArray()
			silence.resize(behind * 8)
			_audio.store_buffer(silence)
			_sound_frames += behind
	if frames > 0:
		_audio.store_buffer(_mix.get_buffer(frames).to_byte_array())
		_sound_frames += frames
		_last_sound_ms = now


func _exit_tree() -> void:
	if _connected and RenderingServer.frame_post_draw.is_connected(_on_frame_post_draw):
		RenderingServer.frame_post_draw.disconnect(_on_frame_post_draw)
		_connected = false
	if _mix_added:
		for i: int in AudioServer.get_bus_effect_count(0):
			if AudioServer.get_bus_effect(0, i) == _mix:
				AudioServer.remove_bus_effect(0, i)
				break
		_mix_added = false
	_drain()
	if _encoder >= 0:
		_write_frame()
	if _video != null:
		_video.close()
		_video = null
	if _audio != null:
		_audio.close()
		_audio = null
	if _event_file != null:
		_log_generic("session-end", {"reason": _stop_reason})
		_event_file.flush()
		_event_file.close()
		_event_file = null
	if _start_ms >= 0 and not _folder.is_empty():
		var elapsed_ms := mini(_limit_s * 1000, Time.get_ticks_msec() - _start_ms)
		var meta := FileAccess.open(_folder.path_join("capture.json"), FileAccess.WRITE)
		if meta != null:
			meta.store_string(JSON.stringify({
				"videoStartUnixMs": _start_unix,
				"fps": _fps,
				"frames": _count,
				"elapsedMs": elapsed_ms,
				"repeats": _duplicates,
				"sampleRate": int(AudioServer.get_mix_rate()),
				"audioDropped": _mix.get_discarded_frames(),
				"reason": _stop_reason,
				"projectName": _project_name,
			}))
			meta.close()

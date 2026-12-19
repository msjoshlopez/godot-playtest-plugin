@tool
extends RefCounted
## Configuration and local user preferences loader for Godot Playtest Studio.
## Zero-config by default; reads optional res://playtest.cfg for per-game hooks and quick-start scenes.

const PROJECT_CONFIG_PATH := "res://playtest.cfg"
const PREFS_FILENAME := "godot_playtest_prefs.cfg"


static func load_project_config() -> Dictionary:
	var project_name := str(ProjectSettings.get_setting("application/config/name", "Godot Game"))
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	var out := {
		"project_name": project_name,
		"main_scene": main_scene,
		"output_dir": "res://playtests",
		"fps": 30,
		"width": 1280,
		"height": 720,
		"quick_seconds": 20,
		"max_seconds": 3600,
		"whisper_model": "",
		"pre_check_script": "",
		"game_events_subdir": "playtests",
		"controls_hint": "Talk and play as usual. Press F8 or L3 to mark a moment. Press F9 or close the window to finish.",
		"quick_starts": [],
		"quick_start_scene": "",
	}
	if not FileAccess.file_exists(PROJECT_CONFIG_PATH):
		return out
	var cfg := ConfigFile.new()
	if cfg.load(PROJECT_CONFIG_PATH) != OK:
		return out
	if cfg.has_section("playtest"):
		for key: String in [
			"project_name", "main_scene", "output_dir", "whisper_model",
			"pre_check_script", "game_events_subdir", "controls_hint", "quick_start_scene"
		]:
			if cfg.has_section_key("playtest", key):
				var val := str(cfg.get_value("playtest", key, out[key]))
				if not val.is_empty():
					out[key] = val
		for key: String in ["fps", "width", "height", "quick_seconds", "max_seconds"]:
			if cfg.has_section_key("playtest", key):
				out[key] = int(cfg.get_value("playtest", key, out[key]))
	if cfg.has_section("quick_starts"):
		var starts: Array[Dictionary] = []
		for key: String in cfg.get_section_keys("quick_starts"):
			var raw: Variant = cfg.get_value("quick_starts", key)
			if raw is Dictionary:
				var entry: Dictionary = (raw as Dictionary).duplicate(true)
				entry["id"] = str(entry.get("id", key))
				entry["label"] = str(entry.get("label", key))
				entry["scene"] = str(entry.get("scene", out.quick_start_scene))
				entry["tooltip"] = str(entry.get("tooltip", ""))
				entry["args"] = entry.get("args", [])
				starts.append(entry)
			elif raw is String:
				starts.append({
					"id": key,
					"label": key,
					"scene": str(raw),
					"tooltip": "",
					"args": [],
				})
		out["quick_starts"] = starts
	return out


static func _prefs_path() -> String:
	var base := OS.get_cache_dir()
	if base.is_empty():
		base = OS.get_user_data_dir()
	var dir := base.path_join("godot-playtest")
	DirAccess.make_dir_recursive_absolute(dir)
	return dir.path_join(PREFS_FILENAME)


static func load_prefs() -> Dictionary:
	var out := {
		"mic_enabled": true,
		"mic_device_uid": "",
		"mic_device_name": "",
	}
	var cfg := ConfigFile.new()
	if cfg.load(_prefs_path()) == OK:
		out["mic_enabled"] = bool(cfg.get_value("prefs", "mic_enabled", true))
		out["mic_device_uid"] = str(cfg.get_value("prefs", "mic_device_uid", ""))
		out["mic_device_name"] = str(cfg.get_value("prefs", "mic_device_name", ""))
	return out


static func save_prefs(prefs: Dictionary) -> void:
	var cfg := ConfigFile.new()
	cfg.load(_prefs_path())
	for k: String in ["mic_enabled", "mic_device_uid", "mic_device_name"]:
		if prefs.has(k):
			cfg.set_value("prefs", k, prefs[k])
	cfg.save(_prefs_path())


static func plugin_dir() -> String:
	return ProjectSettings.globalize_path("res://addons/godot_playtest")


static func cache_dir() -> String:
	var base := OS.get_cache_dir()
	if base.is_empty():
		base = OS.get_user_data_dir()
	var dir := base.path_join("godot-playtest")
	DirAccess.make_dir_recursive_absolute(dir)
	return dir

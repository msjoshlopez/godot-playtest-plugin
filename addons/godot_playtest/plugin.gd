@tool
extends EditorPlugin
## Adds the Playtest button to the editor's top bar and opens the Playtest Studio window.

const PreflightWindow = preload("res://addons/godot_playtest/preflight_window.gd")
const RECORDING_COLOR := Color("f2656a")

var _toolbar_button: Button = null
var _window: Window = null


func _enter_tree() -> void:
	if DisplayServer.get_name() == "headless":
		set_process(false)
		return
	_toolbar_button = Button.new()
	_toolbar_button.flat = true
	_toolbar_button.pressed.connect(_open_window)
	_show_recording(false)
	add_control_to_container(CONTAINER_TOOLBAR, _toolbar_button)


func _open_window() -> void:
	# After an update the open editor can still hold a window built by the old version. Replace it.
	if is_instance_valid(_window) and _window.get("_shelf") == null:
		if _window.has_method("shutdown"):
			_window.call("shutdown")
		_window.queue_free()
		_window = null
	if not is_instance_valid(_window):
		_window = PreflightWindow.new()
		_window.connect("recording_changed", _show_recording)
		EditorInterface.get_base_control().add_child(_window)
	_window.call("open")


## The top bar says so while a playtest is being recorded or saved, even with the window closed.
func _show_recording(active: bool) -> void:
	_toolbar_button.text = "Recording" if active else "Playtest"
	_toolbar_button.tooltip_text = "Show the playtest being recorded" if active else "Record yourself playing: video, game sound, your voice and every button press"
	var base := EditorInterface.get_base_control()
	_toolbar_button.icon = base.get_theme_icon("DebugSkipBreakpointsOff" if active else "Play", "EditorIcons")
	for key: String in ["font_color", "font_hover_color", "font_focus_color"]:
		if active:
			_toolbar_button.add_theme_color_override(key, RECORDING_COLOR)
		else:
			_toolbar_button.remove_theme_color_override(key)


func _exit_tree() -> void:
	if is_instance_valid(_window):
		_window.call("shutdown")
		_window.queue_free()
		_window = null
	if is_instance_valid(_toolbar_button):
		remove_control_from_container(CONTAINER_TOOLBAR, _toolbar_button)
		_toolbar_button.queue_free()
		_toolbar_button = null

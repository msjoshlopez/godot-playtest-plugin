@tool
extends EditorPlugin
## Godot Playtest Studio EditorPlugin.
## Adds a toolbar "Playtest" button that opens the native pre-flight check and recording window.

const PreflightWindow = preload("res://addons/godot_playtest/preflight_window.gd")

var _toolbar_button: Button = null
var _window: Window = null


func _enter_tree() -> void:
	if DisplayServer.get_name() == "headless":
		set_process(false)
		return
	_toolbar_button = Button.new()
	_toolbar_button.text = "Playtest"
	_toolbar_button.tooltip_text = "Open Playtest Studio (mic check, audio/controller pre-flight, and playtest recording)"
	var base := EditorInterface.get_base_control()
	if base != null:
		_toolbar_button.icon = base.get_theme_icon("Play", "EditorIcons")
	_toolbar_button.flat = true
	_toolbar_button.pressed.connect(_open_window)
	add_control_to_container(CONTAINER_TOOLBAR, _toolbar_button)


func _open_window() -> void:
	if is_instance_valid(_window):
		if not _window.visible:
			_window.popup_centered(Vector2i(760, 690))
		_window.grab_focus()
		if _window.has_method("on_reopened"):
			_window.call("on_reopened")
		return
	_window = PreflightWindow.new()
	var base := EditorInterface.get_base_control()
	if base != null:
		base.add_child(_window)
	else:
		add_child(_window)
	_window.popup_centered(Vector2i(760, 690))


func _exit_tree() -> void:
	if is_instance_valid(_window):
		if _window.has_method("shutdown"):
			_window.call("shutdown")
		_window.queue_free()
		_window = null
	if is_instance_valid(_toolbar_button):
		remove_control_from_container(CONTAINER_TOOLBAR, _toolbar_button)
		_toolbar_button.queue_free()
		_toolbar_button = null

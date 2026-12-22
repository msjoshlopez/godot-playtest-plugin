@tool
extends EditorPlugin
## Presses the Playtest window's own buttons, the way a new user would, and saves pictures. Started by real_window.py.

var _out := OS.get_environment("WINDOW_CHECK_OUT")
var _bad := 0


func _enter_tree() -> void:
	if DisplayServer.get_name() != "headless":
		_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	print("PASS: " if ok else "FAIL: ", what)
	_bad += int(not ok)


func _until(test: Callable, seconds: float) -> bool:
	var end := Time.get_ticks_msec() + int(seconds * 1000)
	while Time.get_ticks_msec() < end:
		if test.call():
			return true
		await get_tree().create_timer(0.1).timeout
	return false


func _picture(w: Window, title: String) -> void:
	await get_tree().create_timer(0.5).timeout
	await RenderingServer.frame_post_draw
	w.get_texture().get_image().save_png(_out.path_join(title + ".png"))


func _run() -> void:
	print("window check: started")
	await get_tree().create_timer(4.0).timeout
	var base := EditorInterface.get_base_control()
	var buttons := base.find_children("*", "Button", true, false).filter(func(b: Button) -> bool: return b.text == "Playtest")
	_check(buttons.size() == 1, "the Playtest button is in the top bar")
	(buttons[0] as Button).pressed.emit()
	var w: Window = null
	for child: Node in base.get_children():
		if child is Window and child.has_method("open"):
			w = child
	var idle := func() -> bool: return w._install_pid <= 0 and w._preflight_pid <= 0
	await get_tree().create_timer(1.0).timeout
	_check(await _until(idle, 30), "the window finishes checking")
	print("missing: ", w._missing(), " python: ", w._python)
	await _picture(w, "1-opened")
	if not w._missing().is_empty():
		_check(w._stage == w.Stage.GUIDE, "it opens on the setup steps")
		w._buttons[0].pressed.emit()
		await _picture(w, "2-installing")
		await _until(func() -> bool: return idle.call() and (w._missing().is_empty() or not w._install_notes.is_empty()), 420)
		_check(w._missing().is_empty(), "Install what's needed got everything %s" % w._install_notes)
		await _picture(w, "3-ready")
	if not w._has("speech"):
		w._install_all(["speech"])
		await get_tree().create_timer(1.0).timeout
		await _until(idle, 420)
		_check(w._has("speech"), "Install got speech to text %s" % w._install_notes)
		await _picture(w, "4-speech")
	if w._stage == w.Stage.GUIDE:
		w._buttons[0].pressed.emit()
	_check(await _until(func() -> bool: return w._stage == w.Stage.SETUP and idle.call(), 30), "then it's ready for a recording")
	if OS.get_environment("WINDOW_CHECK_TALK") != "":
		_check(await _until(func() -> bool: return w._mic == "heard", 15), "it hears someone talking (%s)" % w._mic)
		await _picture(w, "5-record")
		w._test_btn.pressed.emit()
		_check(await _until(func() -> bool: return w._mic == "counting", 2), "Hear yourself counts down")
		_check(await _until(func() -> bool: return w._mic == "testing", 12), "then records")
		await _picture(w, "6-talk-now")
		_check(await _until(func() -> bool: return w._mic == "playback", 8), "and plays it back (%s)" % w._mic)
		_check(await _until(func() -> bool: return w._mic == "heard", 8), "then it's ready again")
	else:
		await get_tree().create_timer(3.0).timeout
		await _picture(w, "5-record")
	print("microphone: ", w._mic, ", devices: ", w._devices)
	print("Real window: %d problem(s)" % _bad)
	w._on_close_requested()
	get_tree().quit(1 if _bad else 0)

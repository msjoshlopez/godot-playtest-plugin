extends SceneTree
## Runs the setup steps for real, the way the window's Install buttons do, on a computer that can be thrown away.
## It installs software, so it only runs with --really-install after "--".

const Guide = preload("res://addons/godot_playtest/setup_guide.gd")


func _init() -> void:
	if not "--really-install" in OS.get_cmdline_user_args():
		print("This installs software. Add -- --really-install to go ahead.")
		quit(1)
		return
	var os := OS.get_name()
	var have := Guide.on_this_computer()
	print("%s, %s. Python: '%s'. ffmpeg: %s" % [os, have, Guide.find_python(), Guide.has_ffmpeg()])
	var bad := 0
	for id: String in ["python", "ffmpeg"]:
		var how := Guide.plan(id, os, have)
		# Nobody is there to type a password, so sudo stands in for pkexec. The rest of the command is the same.
		var program: String = "sudo" if os == "Linux" else how.program
		print("\n%s: %s" % [id, how.command])
		var said: Array = []
		var code := OS.execute(program, how.args, said, true)
		var found: bool = Guide.find_python() != "" if id == "python" else Guide.has_ffmpeg()
		print("".join(PackedStringArray(said)).right(500))
		print("%s: %s, exit %d, Python is '%s'" % ["PASS" if found else "FAIL", id, code, Guide.find_python()])
		bad += int(not found)

	var python := Guide.find_python()
	if not python.is_empty():
		var tool := ProjectSettings.globalize_path("res://addons/godot_playtest/tools/setup_speech.py")
		var status := OS.get_cache_dir().path_join("speech-status.json")
		var said: Array = []
		var code := OS.execute(python, ["-X", "utf8", tool, "--status", status], said, true)
		print("\n%s: speech, exit %d, %s %s" % ["PASS" if code == 0 else "FAIL", code, FileAccess.get_file_as_string(status), "".join(PackedStringArray(said)).right(500)])
		bad += int(code != 0)
		var out := FileAccess.open(OS.get_environment("PYTHON_PATH_FILE"), FileAccess.WRITE)
		if out != null:
			out.store_string(python)
	print("\nReal setup: %d problem(s)" % bad)
	quit(1 if bad else 0)

@tool
extends RefCounted
## What recording needs on this computer, and how to get each piece on Windows, macOS and Linux.
## Installs use the system's own installer, and only ever start when someone presses the button.

const PYTHON_TEST := "import sys; print(sys.version_info >= (3, 9))"
const WINGET := ["install", "-e", "--silent", "--accept-source-agreements", "--accept-package-agreements", "--id"]
const LINUX_INSTALL := {
	"apt-get": ["install", "-y"],
	"dnf": ["install", "-y"],
	"pacman": ["-S", "--needed", "--noconfirm"],
	"zypper": ["--non-interactive", "install"],
}
const LINUX_PYTHON := {"apt-get": ["python3", "python3-venv"], "pacman": ["python"]}


## The pieces to show, in the order to install them: [id, name, what it's for, needed to record].
static func pieces(os: String) -> Array:
	var base := ["python", "Python", "Runs the recorder.", true]
	if os == "macOS":
		base = ["python", "Apple's Command Line Tools", "Runs the recorder and listens to your microphone.", true]
	return [
		base,
		["ffmpeg", "ffmpeg", "Turns the recording into a video.", true],
		["speech", "Speech to text", "Writes what you say into the report. Free, stays on this computer, about 700 MB.", false],
	]


## How to install one piece. `have` says what this computer has: {"brew": path, "linux": manager, "pkexec": bool}.
## program and args run it. command is the same thing to paste by hand. link and note cover the rest.
static func plan(id: String, os: String, have: Dictionary) -> Dictionary:
	var how := {"program": "", "args": [], "command": "", "link": "", "note": ""}
	match os:
		"Windows":
			how.program = "winget"
			how.args = WINGET + ["Python.Python.3.13" if id == "python" else "Gyan.FFmpeg"]
			how.command = "winget " + " ".join(PackedStringArray(how.args))
			how.link = "https://www.python.org/downloads/windows/" if id == "python" else "https://www.gyan.dev/ffmpeg/builds/"
		"macOS":
			if id == "python":
				how.program = "/usr/bin/xcode-select"
				how.args = ["--install"]
				how.command = "xcode-select --install"
				how.note = "Click Install in Apple's window. When it finishes, come back here."
			elif str(have.get("brew", "")).is_empty():
				how.link = "https://brew.sh"
				how.note = "First get Homebrew, a free installer for Mac tools. Then come back here."
			else:
				how.program = have.brew
				how.args = ["install", "ffmpeg"]
				how.command = "brew install ffmpeg"
		_:
			var manager := str(have.get("linux", ""))
			if manager.is_empty():
				how.note = "Install %s with your system's package manager, then check again." % ("Python 3.9 or newer" if id == "python" else "ffmpeg")
				return how
			var names: Array = ["ffmpeg"] if id == "ffmpeg" else LINUX_PYTHON.get(manager, ["python3"])
			how.args = [manager] + LINUX_INSTALL[manager] + names
			how.command = "sudo " + " ".join(PackedStringArray(how.args))
			if id == "ffmpeg" and manager == "dnf":
				how.link = "https://rpmfusion.org/Configuration"
				how.note = "Fedora's own ffmpeg can't make this kind of video. Turn on RPM Fusion first, then run the command."
			elif bool(have.get("pkexec", false)):
				how.program = "pkexec"  # Asks for the password in a normal window.
	return how


static func on_this_computer() -> Dictionary:
	var have := {"brew": "", "linux": "", "pkexec": false}
	for path: String in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]:
		if have.brew == "" and FileAccess.file_exists(path):
			have.brew = path
	if OS.get_name() == "Linux":
		for manager: String in LINUX_INSTALL:
			if have.linux == "" and FileAccess.file_exists("/usr/bin/" + manager):
				have.linux = manager
		have.pkexec = FileAccess.file_exists("/usr/bin/pkexec")
	return have


## Looks where installers put things, so a fresh install works without restarting Godot.
static func find_python() -> String:
	var tries: Array[String] = []
	match OS.get_name():
		"Windows":
			for root: String in [OS.get_environment("LOCALAPPDATA").path_join("Programs/Python"), OS.get_environment("ProgramFiles")]:
				var found := Array(DirAccess.get_directories_at(root)) if DirAccess.dir_exists_absolute(root) else []
				found = found.filter(func(n: String) -> bool: return n.begins_with("Python3"))
				found.sort_custom(func(a: String, b: String) -> bool: return a.naturalnocasecmp_to(b) > 0)
				for folder: String in found:
					tries.append(root.path_join(folder).path_join("python.exe"))
			tries.append_array(["py", "python"])
		"macOS":
			# Not /usr/bin/python3: without Apple's tools it only opens their installer.
			for path: String in [
				"/Library/Developer/CommandLineTools/usr/bin/python3", "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
				"/opt/homebrew/bin/python3", "/usr/local/bin/python3",
			]:
				if FileAccess.file_exists(path):
					tries.append(path)
		_:
			tries = ["python3", "python"]
	for path: String in tries:
		var said: Array = []
		if OS.execute(path, ["-c", PYTHON_TEST], said) == 0 and "True" in "".join(PackedStringArray(said)):
			return path
	return ""


## Only used before Python is there to look for it properly.
static func has_ffmpeg() -> bool:
	for path: String in ["ffmpeg", OS.get_environment("LOCALAPPDATA").path_join("Microsoft/WinGet/Links/ffmpeg.exe"), "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]:
		if (path == "ffmpeg" or FileAccess.file_exists(path)) and OS.execute(path, ["-version"], []) == 0:
			return true
	return false


## A message for whatever AI someone uses, so it can add the game's own moments to the report.
static func events_prompt(project_name: String, project_folder: String) -> String:
	return """Please help me log what happens in my Godot game, "%s", so my playtest reports are more useful.

I record playtests with the Playtest Studio plugin (addons/godot_playtest). Its report already has scene changes, button presses and slow frames. I want it to also show what happened in the game, like deaths and finished levels.

The project folder:
%s

Logging something takes one line, from any node in the game:

GDScript:
get_tree().call_group("playtest", "log_event", "death", {"by": "slime"})

C#:
GetTree().CallGroup("playtest", "log_event", "death", new Godot.Collections.Dictionary { { "by", "slime" } });

How it works:
- It only does something while a playtest is being recorded. The rest of the time, and in the finished game, it does nothing, so it can stay in.
- The first word is the event's name. Any short name works, like "level-up" or "door-opened". The details after it are optional. The time and the scene are added for you.
- "death" also gets its own video clip in the report.
- Log moments, not every frame. Anything that happens more than 25 times in a recording is only counted.
- If the game already writes its own playtest log, add to that one instead.

Please do this in order:
1. Look through the project and find the moments worth logging. For example: dying and what caused it, starting and finishing a level or quest, getting or unlocking something, trying and solving a puzzle, buying, saving, and quitting to the menu.
2. Show me the list, with the file each one would go in. Wait for my OK before you change anything.
3. Add them where each thing already happens, one line each. Don't change how the game plays.
4. Then tell me to open Playtest, do a short check and make a few of them happen. They should be on the report's timeline.
""" % [project_name, project_folder]

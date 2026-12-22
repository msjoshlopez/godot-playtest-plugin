@tool
extends RefCounted
## Reads recorded playtest folders into plain facts and plain words. No UI, no writing.

const BUILT_IN_EVENTS := ["header", "scene-enter", "room-enter", "input", "marker", "frame-spike", "session-end"]
const MONTHS := ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

static var _own_events: Dictionary = {}


static func list(root: String, limit: int = 40) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if not DirAccess.dir_exists_absolute(root):
		return out
	var names := Array(DirAccess.get_directories_at(root))
	names.sort()
	names.reverse()
	for id: String in names:
		var folder := root.path_join(id)
		if FileAccess.file_exists(folder.path_join("screen.mp4")):
			out.append(read(folder))
			if out.size() >= limit:
				break
	return out


static func read(folder: String) -> Dictionary:
	var facts := read_json(folder.path_join("recording.json"))
	var issues: Array[String] = []
	var checks := folder.path_join("checks.txt")
	if FileAccess.file_exists(checks):
		for raw: String in FileAccess.get_file_as_string(checks).split("\n", false):
			issues.append(plain_issue(raw))
	return {
		"id": folder.get_file(),
		"folder": folder,
		"when": when_text(folder.get_file(), Time.get_datetime_dict_from_system()),
		"seconds": float(facts.get("seconds", 0.0)),
		"marks": int(facts.get("markers", 0)),
		"mic": bool(facts.get("mic", false)),
		"issues": issues,
		"movie": folder.path_join("screen.mp4"),
		"report": folder.path_join("report.md") if FileAccess.file_exists(folder.path_join("report.md")) else "",
		"still": _still(folder),
	}


static func read_json(path: String) -> Dictionary:
	if path.is_empty() or not FileAccess.file_exists(path):
		return {}
	var parser := JSON.new()
	if parser.parse(FileAccess.get_file_as_string(path)) == OK and parser.data is Dictionary:
		return parser.data
	return {}


## The middle still. The first ones tend to be menus and loading.
static func _still(folder: String) -> String:
	var frames := folder.path_join("frames")
	if not DirAccess.dir_exists_absolute(frames):
		return ""
	var names: Array[String] = []
	for file: String in DirAccess.get_files_at(frames):
		if file.get_extension() == "jpg":
			names.append(file)
	if names.is_empty():
		return ""
	names.sort()
	return frames.path_join(names[names.size() / 2])


## "20261221-211141-..." becomes "Today, 9:11 PM", "Yesterday, 9:11 PM" or "Dec 20, 3:48 PM".
static func when_text(id: String, now: Dictionary) -> String:
	var stamp := id.substr(0, 15)
	if stamp.length() < 15 or not (stamp.substr(0, 8) + stamp.substr(9, 6)).is_valid_int():
		return id
	var year := int(stamp.substr(0, 4))
	var month := clampi(int(stamp.substr(4, 2)), 1, 12)
	var day := int(stamp.substr(6, 2))
	var hour := int(stamp.substr(9, 2))
	var clock := "%d:%s %s" % [(hour + 11) % 12 + 1, stamp.substr(11, 2), "PM" if hour >= 12 else "AM"]
	var then_day := Time.get_unix_time_from_datetime_dict({"year": year, "month": month, "day": day})
	var this_day := Time.get_unix_time_from_datetime_dict({"year": now.year, "month": now.month, "day": now.day})
	var days := roundi((this_day - then_day) / 86400.0)
	if days == 0:
		return "Today, " + clock
	if days == 1:
		return "Yesterday, " + clock
	var date := "%s %d" % [MONTHS[month - 1], day]
	return "%s, %s" % [date if year == int(now.year) else "%s, %d" % [date, year], clock]


static func length_text(seconds: float) -> String:
	var total := roundi(seconds)
	if total < 60:
		return "%d sec" % total
	if total < 3600:
		return "%d min %d sec" % [total / 60, total % 60]
	return "%d hr %d min" % [total / 3600, (total % 3600) / 60]


static func clock_text(seconds: int) -> String:
	var s := maxi(0, seconds)
	if s >= 3600:
		return "%d:%02d:%02d" % [s / 3600, (s % 3600) / 60, s % 60]
	return "%d:%02d" % [s / 60, s % 60]


static func short_length_text(seconds: float) -> String:
	var total := roundi(seconds)
	if total < 60:
		return "%ds" % total
	return "%dm %ds" % [total / 60, total % 60] if total < 3600 else "%dh %dm" % [total / 3600, (total % 3600) / 60]


static func facts_text(session: Dictionary, short: bool = false) -> String:
	var marks := int(session.get("marks", 0))
	var seconds := float(session.get("seconds", 0.0))
	var text := short_length_text(seconds) if short else length_text(seconds)
	if marks > 0:
		text += ", %d mark%s" % [marks, "" if marks == 1 else "s"]
	if not short and not bool(session.get("mic", false)):
		text += ", no voice"
	return text


## The recorder's own notes, in words that say what you will notice.
static func plain_issue(raw: String) -> String:
	var note := raw.strip_edges()
	for pair: Array in [
		["game audio short by ", "%s of game sound is missing."],
		["mic audio short by ", "Your voice stops %s before the end."],
		["last video frame held for ", "The picture freezes for the last %s."],
	]:
		if note.begins_with(pair[0]):
			var secs := note.trim_prefix(pair[0]).trim_suffix("s").to_float()
			return str(pair[1]) % (("%.1f sec" % secs) if secs < 1.95 else length_text(secs))
	var known := {
		"check microphone": "Your voice was missing or very quiet.",
		"frequent mic gaps": "Your voice drops out in places.",
		"check game sound": "Game sound was missing, quiet or skipping.",
		"no input recorded": "No button presses were recorded.",
		"no clear speech detected": "No clear speech was found.",
		"ended early": "It stopped before the time was up.",
		"game error": "The game closed with an error.",
		"low space": "It stopped because the disk was nearly full.",
	}
	if known.has(note):
		return known[note]
	if note.begins_with("see review.log for "):
		return "The %s step failed. Details are in review.log." % note.trim_prefix("see review.log for ")
	return note


## A message to paste into any AI, even one that has never seen this project or this plugin.
## It only mentions files that are really there.
static func ai_prompt(session: Dictionary, project_name: String, project_folder: String) -> String:
	var folder := str(session.folder)
	var about := [
		["report.md", "start here. It has the timeline, plus the moments worth checking and their clips"],
		["transcript.json", "what I said out loud while playing, with times in the video"],
		["mic.wav", "my voice on its own"],
		["screen.mp4", "the whole video, with the game's sound and my voice"],
		["clips", "short videos of the moments in the report"],
		["frames", "pictures from those moments"],
		["events.jsonl", "every button press and game event, one per line. t is in milliseconds, and report.md says how it lines up with the video"],
		["checks.txt", "problems with the recording itself, not the game"],
	]
	var files := PackedStringArray()
	for pair: Array in about:
		var path := folder.path_join(pair[0])
		if FileAccess.file_exists(path) or DirAccess.dir_exists_absolute(path):
			files.append("- %s: %s." % pair)
	var heard := FileAccess.file_exists(folder.path_join("transcript.json"))
	if not heard and FileAccess.file_exists(folder.path_join("mic.wav")):
		files.append("There's no transcript, so please transcribe mic.wav first if you can.")
	return """I just playtested my Godot game, "%s". Please go through the recording and tell me what to improve.

The recording is in this folder on my computer:
%s

What's in it:
%s

The game's project folder:
%s

Please tell me:
1. Where I got stuck, confused or annoyed, and where I had fun. Give the time in the video%s.
2. Bugs, slowdowns and anything that looked wrong.
3. The three changes that would help most, and where in the project to make them.

Go by what the recording shows, and say when you're guessing. Don't change any files yet.
If you can't open files on my computer, tell me which ones to attach.
""" % [project_name, folder, "\n".join(files), project_folder, " and quote what I said" if heard else ""]


## Whether the game adds moments of its own to its recordings, going by the newest few.
static func has_own_events(root: String) -> bool:
	for session: Dictionary in list(root, 3):
		if not _own_events.has(session.folder):  # A finished log never changes, so once is enough.
			_own_events[session.folder] = _find_own_event(str(session.folder).path_join("events.jsonl"))
		if _own_events[session.folder]:
			return true
	return false


static func _find_own_event(path: String) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	var kind := RegEx.create_from_string('"type"\\s*:\\s*"([^"]+)"')
	for i: int in 4000:
		if file == null or file.eof_reached():
			return false
		var found := kind.search(file.get_line())
		if found != null and not found.get_string(1) in BUILT_IN_EVENTS:
			return true
	return false

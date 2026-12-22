@tool
extends PanelContainer
## Every recorded playtest, newest first. The selected one shows its picture, facts and buttons.

const SessionStore = preload("res://addons/godot_playtest/session_store.gd")
const StatusMark = preload("res://addons/godot_playtest/status_mark.gd")
const WIDTH := 304.0
const PAD := 18.0

var project_name: String = ""
var _style: RefCounted
var _sessions: Array[Dictionary] = []
var _chosen: Dictionary = {}
var _rows: Dictionary = {}
var _group: ButtonGroup
var _pictures: Dictionary = {}
var _waiting: Array[Dictionary] = []

var _empty: Label
var _detail: VBoxContainer
var _cover: TextureButton
var _when: Label
var _facts: Label
var _issues: VBoxContainer
var _watch: Button
var _report: Button
var _hidden_id: String = ""
var _list: VBoxContainer


func _init(style: RefCounted) -> void:
	_style = style
	custom_minimum_size = style.size(WIDTH, 0)
	var back: StyleBoxFlat = style.box(style.side)
	add_theme_stylebox_override("panel", back)

	var pad: MarginContainer = style.padded(PAD, 20, PAD, 0)
	add_child(pad)
	var col: VBoxContainer = style.column(12)
	pad.add_child(col)
	col.add_child(style.label("Your playtests", "Title"))

	_empty = style.label("Nothing here yet. Try a quick check first. It shows up here with its video and report.", "Muted", true)
	col.add_child(_empty)

	_detail = style.column(8)
	col.add_child(_detail)
	_cover = TextureButton.new()
	_cover.custom_minimum_size = style.size(WIDTH - PAD * 2.0, (WIDTH - PAD * 2.0) * 9.0 / 16.0)
	_cover.ignore_texture_size = true
	_cover.stretch_mode = TextureButton.STRETCH_SCALE
	_cover.tooltip_text = "Watch this playtest"
	_cover.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_cover.focus_mode = Control.FOCUS_NONE  # The Watch button below is the keyboard way in.
	_cover.pressed.connect(open_movie)
	_cover.draw.connect(_draw_cover)
	_cover.mouse_entered.connect(_cover.queue_redraw)
	_cover.mouse_exited.connect(_cover.queue_redraw)
	_detail.add_child(_cover)

	var words: VBoxContainer = style.column(1)
	_detail.add_child(words)
	_when = style.label("", "Title")
	words.add_child(_when)
	_facts = style.label("", "Muted")
	words.add_child(_facts)
	_issues = style.column(4)
	_detail.add_child(_issues)

	var buttons: HBoxContainer = style.row(6)
	_detail.add_child(buttons)
	_watch = style.button("Watch", "SmallButton", "play")
	_watch.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_watch.pressed.connect(open_movie)
	buttons.add_child(_watch)
	_report = style.button("Report", "SmallButton", "report")
	_report.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_report.pressed.connect(open_report)
	buttons.add_child(_report)
	var folder: Button = style.button("", "SmallButton", "folder", "Show the files")
	folder.pressed.connect(open_folder)
	buttons.add_child(folder)
	_detail.add_child(_style.ask_ai_button(func() -> String:
		return SessionStore.ai_prompt(_chosen, project_name, ProjectSettings.globalize_path("res://"))))

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.follow_focus = true
	col.add_child(scroll)
	_list = style.column(2)
	_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_list)


func refresh(root: String, choose_id: String = "") -> void:
	var keep := choose_id if not choose_id.is_empty() else str(_chosen.get("id", ""))
	_sessions = SessionStore.list(root)
	_group = ButtonGroup.new()
	_rows.clear()
	_waiting.clear()
	for child: Node in _list.get_children():
		child.queue_free()
	_empty.visible = _sessions.is_empty()
	_detail.visible = not _sessions.is_empty()
	_chosen = {}
	for session: Dictionary in _sessions:
		_add_row(session)
		if session.id == keep:
			_chosen = session
	if _chosen.is_empty() and not _sessions.is_empty():
		_chosen = _sessions[0]
	if not _chosen.is_empty():
		(_rows[_chosen.id].button as Button).set_pressed_no_signal(true)
	_show_chosen()
	set_process(not _waiting.is_empty())


func _add_row(session: Dictionary) -> void:
	var b := Button.new()
	b.theme_type_variation = "Row"
	b.toggle_mode = true
	b.button_group = _group
	b.custom_minimum_size = _style.size(0, 52)
	b.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_style.name_for_reader(b, "%s, %s" % [session.when, SessionStore.facts_text(session)])
	b.pressed.connect(func() -> void:
		_chosen = session
		_show_chosen())
	_list.add_child(b)

	var line: HBoxContainer = _style.row(10)
	line.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT, Control.PRESET_MODE_MINSIZE, _style.px(6))
	line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	b.add_child(line)
	var thumb := TextureRect.new()
	thumb.custom_minimum_size = _style.size(71, 40)
	thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	thumb.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	thumb.mouse_filter = Control.MOUSE_FILTER_IGNORE
	thumb.texture = _blank(thumb.custom_minimum_size)
	line.add_child(thumb)
	var words: VBoxContainer = _style.column(0)
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.mouse_filter = Control.MOUSE_FILTER_IGNORE
	line.add_child(words)
	for pair: Array in [[str(session.when), ""], [SessionStore.facts_text(session, true), "Muted"]]:
		var l: Label = _style.label(pair[0], pair[1])
		l.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		words.add_child(l)
	if not (session.issues as Array).is_empty():
		var mark := StatusMark.new(_style, 14)
		mark.kind = "warn"
		line.add_child(mark)
		b.tooltip_text = "\n".join(PackedStringArray(session.issues))
	_rows[session.id] = {"button": b, "thumb": thumb}
	if not str(session.still).is_empty():
		_waiting.append(session)


## The stage already shows the playtest that just finished, so the shelf doesn't repeat it.
func hide_detail_of(id: String) -> void:
	_hidden_id = id
	_detail.visible = not _chosen.is_empty() and _chosen.id != _hidden_id


func _show_chosen() -> void:
	if _chosen.is_empty():
		return
	_detail.visible = _chosen.id != _hidden_id
	_when.text = _chosen.when
	_facts.text = SessionStore.facts_text(_chosen)
	_report.disabled = str(_chosen.report).is_empty()
	_report.tooltip_text = "No report was made for this one" if _report.disabled else ""
	for child: Node in _issues.get_children():
		child.queue_free()
	for note: String in _chosen.issues:
		var line: HBoxContainer = _style.row(8)
		var mark := StatusMark.new(_style, 14)
		mark.kind = "warn"
		line.add_child(mark)
		line.add_child(_style.label(note, "Muted", true))
		_issues.add_child(line)
	_issues.visible = not (_chosen.issues as Array).is_empty()
	_cover.texture_normal = picture(str(_chosen.still), _cover.custom_minimum_size)
	_cover.queue_redraw()


## One thumbnail per frame, so opening the window never stalls the editor.
func _process(_delta: float) -> void:
	if _waiting.is_empty():
		set_process(false)
		return
	var session: Dictionary = _waiting.pop_front()
	var thumb: TextureRect = _rows[session.id].thumb
	thumb.texture = picture(str(session.still), thumb.custom_minimum_size)


func picture(path: String, target: Vector2) -> Texture2D:
	var key := "%s@%d" % [path, int(target.x)]
	if _pictures.has(key):
		return _pictures[key]
	var image := Image.load_from_file(path) if not path.is_empty() and FileAccess.file_exists(path) else null
	if image == null or image.is_empty():
		return _blank(target)
	var fit := maxf(target.x / image.get_width(), target.y / image.get_height())
	image.resize(maxi(int(target.x), ceili(image.get_width() * fit)), maxi(int(target.y), ceili(image.get_height() * fit)), Image.INTERPOLATE_LANCZOS)
	var cut := Vector2i(target)
	image = image.get_region(Rect2i((image.get_size() - cut) / 2, cut))
	_round_corners(image, _style.px(5))
	_pictures[key] = ImageTexture.create_from_image(image)
	return _pictures[key]


func _blank(target: Vector2) -> Texture2D:
	var key := "blank@%d" % int(target.x)
	if not _pictures.has(key):
		var image := Image.create_empty(int(target.x), int(target.y), false, Image.FORMAT_RGBA8)
		image.fill(_style.tile)
		_round_corners(image, _style.px(5))
		_pictures[key] = ImageTexture.create_from_image(image)
	return _pictures[key]


static func _round_corners(image: Image, radius: int) -> void:
	image.convert(Image.FORMAT_RGBA8)
	var last := image.get_size() - Vector2i.ONE
	for y: int in radius:
		for x: int in radius:
			var gap := Vector2(radius - x - 0.5, radius - y - 0.5).length()
			var cover := clampf(radius - gap + 0.5, 0.0, 1.0)
			if cover >= 1.0:
				continue
			for p: Vector2i in [Vector2i(x, y), Vector2i(last.x - x, y), Vector2i(x, last.y - y), Vector2i(last.x - x, last.y - y)]:
				var c := image.get_pixelv(p)
				c.a *= cover
				image.set_pixelv(p, c)


func _draw_cover() -> void:
	var c := _cover.size * 0.5
	var r: float = _style.px(22)
	_cover.draw_circle(c, r, Color(0, 0, 0, 0.78 if _cover.is_hovered() else 0.58), true, -1.0, true)
	_cover.draw_colored_polygon(PackedVector2Array([c + Vector2(-0.28, -0.42) * r, c + Vector2(0.46, 0.0) * r, c + Vector2(-0.28, 0.42) * r]), Color.WHITE)


func open_movie() -> void:
	if not _chosen.is_empty():
		OS.shell_open(_chosen.movie)


func open_report() -> void:
	if not str(_chosen.get("report", "")).is_empty():
		OS.shell_open(_chosen.report)


func open_folder() -> void:
	if not _chosen.is_empty():
		OS.shell_show_in_file_manager(_chosen.folder, true)

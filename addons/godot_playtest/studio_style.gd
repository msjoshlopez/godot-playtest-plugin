@tool
extends RefCounted
## Colors, sizes, icons and button looks for Playtest Studio.
## Everything starts from the editor's own theme, so the window follows light, dark and custom
## themes and the editor's display scale. Red is only ever used for recording.

const StudioButton = preload("res://addons/godot_playtest/studio_button.gd")

const ICONS := {
	"record": '<circle cx="12" cy="12" r="7" fill="#fff" stroke="none"/>',
	"stop": '<rect x="6" y="6" width="12" height="12" rx="2" fill="#fff" stroke="none"/>',
	"play": '<path d="M8 5.5v13l10.5-6.5z" fill="#fff"/>',
	"mic": '<rect x="9" y="3" width="6" height="11" rx="3"/><path d="M5.5 11.5a6.5 6.5 0 0 0 13 0M12 18v3"/>',
	"report": '<path d="M6 3.5h8l4 4v13H6zM9.5 12h5M9.5 16h5"/>',
	"folder": '<path d="M3.5 6.5v12h17v-10h-8.5l-2-2.5h-6.5z"/>',
	"refresh": '<path d="M19.5 12a7.5 7.5 0 1 1-2.4-5.5M19.5 3.5v4.5h-4.5"/>',
	"ask": '<path d="M12 3.5l1.9 5.1 5.1 1.9-5.1 1.9-1.9 5.1-1.9-5.1-5.1-1.9 5.1-1.9zM18.5 16v4.5M16.25 18.25h4.5"/>',
	"copy": '<rect x="8.5" y="8.5" width="11" height="11" rx="2"/><path d="M15.5 8.5v-4h-11v11h4"/>',
	"listen": '<path d="M4 9.5v5h3.5l4.5 4v-13l-4.5 4zM15.5 9a4 4 0 0 1 0 6M18 6.5a8 8 0 0 1 0 11"/>',
	"settings": '<path d="M4 7h9M17 7h3M4 17h3M11 17h9"/><circle cx="15" cy="7" r="2"/><circle cx="9" cy="17" r="2"/>',
}

var scale: float = 1.0
var dark: bool = true
var calm: bool = false  # The system asks for less motion.

var ink: Color
var muted: Color
var ground: Color
var side: Color
var stage: Color
var stage_recording: Color
var tile: Color
var line: Color
var accent: Color
var red: Color
var green: Color
var amber: Color
const RED_FILL := Color("cf2e38")

var bold: Font
var digits: Font
var _icon_cache: Dictionary = {}


func _init(host: Window, editor_scale: float) -> void:
	scale = maxf(0.75, editor_scale)
	ground = _editor_color(host, "base_color", Color(0.16, 0.16, 0.16))
	accent = _editor_color(host, "accent_color", Color(0.34, 0.62, 1.0))
	dark = ground.get_luminance() < 0.5
	ink = Color(0.93, 0.93, 0.93) if dark else Color(0.12, 0.12, 0.13)
	muted = ink.lerp(ground, 0.34 if dark else 0.2)
	side = ground.darkened(0.2 if dark else 0.05)
	stage = ground.darkened(0.36 if dark else 0.09)
	tile = ground.lerp(ink, 0.07) if dark else ground.lightened(0.6)
	line = Color(ink, 0.12)
	red = Color("f2656a") if dark else Color("b3242d")
	green = Color("4cc38a") if dark else Color("18794e")
	amber = Color("f0b429") if dark else Color("7d5200")
	stage_recording = stage.lerp(RED_FILL, 0.2 if dark else 0.12)
	if DisplayServer.has_method("accessibility_should_reduce_animation"):
		calm = int(DisplayServer.call("accessibility_should_reduce_animation")) == 1

	bold = host.get_theme_font("bold", "EditorFonts") if host.has_theme_font("bold", "EditorFonts") else host.get_theme_default_font()
	var tabular := FontVariation.new()
	tabular.base_font = bold
	tabular.opentype_features = {TextServerManager.get_primary_interface().name_to_tag("tnum"): 1}
	digits = tabular


func _editor_color(host: Window, key: String, fallback: Color) -> Color:
	return host.get_theme_color(key, "Editor") if host.has_theme_color(key, "Editor") else fallback


func px(value: float) -> int:
	return roundi(value * scale)


func size(w: float, h: float) -> Vector2:
	return Vector2(px(w), px(h))


func box(color: Color, radius: float = 0.0, pad_x: float = 0.0, pad_y: float = 0.0) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(px(radius))
	s.content_margin_left = px(pad_x)
	s.content_margin_right = px(pad_x)
	s.content_margin_top = px(pad_y)
	s.content_margin_bottom = px(pad_y)
	return s


func icon(id: String, points: float = 18.0) -> Texture2D:
	var key := "%s@%d" % [id, px(points)]
	if not _icon_cache.has(key):
		var svg := '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">%s</svg>' % str(ICONS[id])
		var image := Image.new()
		image.load_svg_from_string(svg, px(points) / 24.0)
		_icon_cache[key] = ImageTexture.create_from_image(image)
	return _icon_cache[key]


## A theme holding only what this window changes. Everything else falls through to the editor's.
func build_theme() -> Theme:
	var t := Theme.new()
	t.default_font_size = px(14)
	t.set_font_size("font_size", "Label", px(14))
	t.set_color("font_color", "Label", ink)
	t.set_stylebox("normal", "Label", StyleBoxEmpty.new())  # The editor pads labels, which breaks left edges.
	t.set_stylebox("panel", "PopupPanel", _popup_box())
	t.set_font_size("font_size", "Button", px(14))
	t.set_font_size("font_size", "OptionButton", px(14))

	_label(t, "Headline", 24, ink, bold)
	_label(t, "Title", 15, ink, bold)
	_label(t, "Muted", 13, muted)
	_label(t, "Clock", 34, ink, digits)
	_label(t, "Count", 72, ink, digits)

	var on_accent := Color.BLACK if accent.get_luminance() > 0.32 else Color.WHITE
	_button(t, "RecordButton", RED_FILL, Color.WHITE, 16, bold)
	_button(t, "MainButton", accent, on_accent, 16, bold)
	_button(t, "FixButton", accent, on_accent, 14, bold, 12, 6)
	_button(t, "BigButton", tile, ink, 15)
	_button(t, "SmallButton", tile, ink, 14, null, 10, 6)
	_button(t, "Quiet", Color(ink, 0.0), muted, 13, null, 6, 4)
	_button(t, "Row", Color(ink, 0.0), ink, 14, null, 8, 6)
	t.set_stylebox("pressed", "Row", box(Color(ink, 0.1), 6, 8, 6))
	t.set_stylebox("hover_pressed", "Row", box(Color(ink, 0.13), 6, 8, 6))

	for state: String in ["normal", "hover", "pressed", "disabled"]:
		var amount: float = {"normal": 0.07, "hover": 0.12, "pressed": 0.05, "disabled": 0.03}[state]
		t.set_stylebox(state, "OptionButton", box(Color(ink, amount), 6, 12, 7))
	t.set_stylebox("focus", "OptionButton", _focus_ring())
	for state: String in ["icon_normal_color", "icon_hover_color", "icon_pressed_color", "icon_focus_color"]:
		t.set_color(state, "OptionButton", ink)
	return t


func _label(t: Theme, id: String, points: float, color: Color, font: Font = null) -> void:
	t.set_type_variation(id, "Label")
	t.set_font_size("font_size", id, px(points))
	t.set_color("font_color", id, color)
	if font != null:
		t.set_font("font", id, font)


func _button(t: Theme, id: String, fill: Color, text: Color, points: float, font: Font = null, pad_x: float = 18, pad_y: float = 10) -> void:
	t.set_type_variation(id, "Button")
	var clear := fill.a < 0.01
	# White text has to stay readable, so filled red darkens on hover instead of glowing.
	var hover := Color(ink, 0.07) if clear else (fill.darkened(0.1) if fill == RED_FILL else fill.lerp(ink, 0.09))
	var press := Color(ink, 0.04) if clear else fill.darkened(0.2)
	t.set_stylebox("normal", id, box(fill, 6, pad_x, pad_y))
	t.set_stylebox("hover", id, box(hover, 6, pad_x, pad_y))
	t.set_stylebox("pressed", id, box(press, 6, pad_x, pad_y))
	t.set_stylebox("hover_pressed", id, box(press, 6, pad_x, pad_y))
	t.set_stylebox("disabled", id, box(Color(ink, 0.0 if clear else 0.05), 6, pad_x, pad_y))
	t.set_stylebox("focus", id, _focus_ring())
	for state: String in ["font_color", "font_hover_color", "font_pressed_color", "font_focus_color", "font_hover_pressed_color"]:
		t.set_color(state, id, ink if clear and "hover" in state else text)
	t.set_color("font_disabled_color", id, Color(ink, 0.38))
	t.set_font_size("font_size", id, px(points))
	t.set_constant("h_separation", id, px(8))
	if font != null:
		t.set_font("font", id, font)


func _popup_box() -> StyleBoxFlat:
	var s := box(ground.lerp(ink, 0.05), 8, 14, 12)
	s.border_color = line
	s.set_border_width_all(1)
	return s


func _focus_ring() -> StyleBoxFlat:
	var s := box(Color.TRANSPARENT, 8)
	s.draw_center = false
	s.border_color = ink
	s.set_border_width_all(px(2))
	s.set_expand_margin_all(px(2))
	return s


func label(text: String, kind: String = "", wrap: bool = false) -> Label:
	var l := Label.new()
	l.text = text
	l.theme_type_variation = kind
	if wrap:
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return l


func button(text: String, kind: String, icon_id: String = "", tip: String = "") -> StudioButton:
	var b := StudioButton.new()
	b.words = text
	b.theme_type_variation = kind
	b.tooltip_text = tip
	b.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	if not icon_id.is_empty():
		b.glyph = icon(icon_id)
	name_for_reader(b, text if not text.is_empty() else tip)
	return b


## Copies a message about one playtest, for whatever AI someone uses.
func ask_ai_button(get_prompt: Callable) -> StudioButton:
	var b := button("Copy prompt for AI", "SmallButton", "ask", "Paste it into any AI. It says where this playtest is, how to read it and what to look for.")
	b.pressed.connect(func() -> void:
		DisplayServer.clipboard_set(get_prompt.call())
		b.words = "Copied. Paste it into your AI"
		await b.get_tree().create_timer(3.0).timeout
		if is_instance_valid(b):
			b.words = "Copy prompt for AI")
	return b


## Screen reader name. The property arrived in Godot 4.5, so older versions skip it.
func name_for_reader(control: Control, text: String) -> void:
	if "accessibility_name" in control:
		control.set("accessibility_name", text)


## Puts the keyboard on a control. The ring stays hidden until a key is used, where Godot can do that.
func focus(control: Control) -> void:
	if Engine.get_version_info().hex >= 0x040600:
		control.call("grab_focus", true)
	else:
		control.grab_focus()


func row(gap: float = 8.0) -> HBoxContainer:
	var c := HBoxContainer.new()
	c.add_theme_constant_override("separation", px(gap))
	return c


func column(gap: float = 8.0) -> VBoxContainer:
	var c := VBoxContainer.new()
	c.add_theme_constant_override("separation", px(gap))
	return c


func padded(left: float, top: float, right: float, bottom: float) -> MarginContainer:
	var m := MarginContainer.new()
	m.add_theme_constant_override("margin_left", px(left))
	m.add_theme_constant_override("margin_top", px(top))
	m.add_theme_constant_override("margin_right", px(right))
	m.add_theme_constant_override("margin_bottom", px(bottom))
	return m

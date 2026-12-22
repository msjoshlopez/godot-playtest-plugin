@tool
extends Button
## A button whose icon stays right beside its words at any width. (A plain Button pins the icon
## to its left edge and centers the words on their own.)

var words: String = "":
	set(value):
		words = value
		_label.text = value
		_label.visible = not value.is_empty()

var glyph: Texture2D = null:
	set(value):
		glyph = value
		_picture.texture = value
		_picture.visible = value != null

## Smallest size in pixels, for buttons that hold something other than words.
var tall: float = 0.0:
	set(value):
		tall = value
		_fit()
var wide: float = 0.0:
	set(value):
		wide = value
		_fit()

var _face := HBoxContainer.new()
var _picture := TextureRect.new()
var _label := Label.new()
var _shown_color := Color.TRANSPARENT


func _init() -> void:
	_face.alignment = BoxContainer.ALIGNMENT_CENTER
	_face.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_face.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_picture.stretch_mode = TextureRect.STRETCH_KEEP_CENTERED
	_picture.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_picture.visible = false
	_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_label.visible = false
	_face.add_child(_picture)
	_face.add_child(_label)
	add_child(_face, false, Node.INTERNAL_MODE_FRONT)
	_face.minimum_size_changed.connect(_fit)


func _notification(what: int) -> void:
	if what == NOTIFICATION_THEME_CHANGED:
		_label.add_theme_font_override("font", get_theme_font("font"))
		_label.add_theme_font_size_override("font_size", get_theme_font_size("font_size"))
		_face.add_theme_constant_override("separation", get_theme_constant("h_separation"))
		_shown_color = Color.TRANSPARENT
		_fit()
		queue_redraw()


func _fit() -> void:
	var need := _face.get_combined_minimum_size() + get_theme_stylebox("normal").get_minimum_size()
	custom_minimum_size = need.max(Vector2(wide, tall))


func _draw() -> void:
	var state: String = {
		DRAW_NORMAL: "font_color", DRAW_HOVER: "font_hover_color", DRAW_PRESSED: "font_pressed_color",
		DRAW_HOVER_PRESSED: "font_hover_pressed_color", DRAW_DISABLED: "font_disabled_color",
	}[get_draw_mode()]
	var color := get_theme_color(state)
	if color != _shown_color:
		_shown_color = color
		_label.add_theme_color_override("font_color", color)
		_picture.modulate = color

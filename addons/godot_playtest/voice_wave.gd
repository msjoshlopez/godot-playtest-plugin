@tool
extends Control
## Your voice, scrolling past. Bars light up when the mic hears speech, so one look answers
## "is my mic working?" without reading a number.

const STEP := 0.055
const FLOOR_DB := -60.0
const TOP_DB := -8.0
const VOICE_DB := -45.0
const BAR := 3.0
const PITCH := 7.0
const FADE_STEPS := 6

var voice_color: Color:
	set(value):
		if voice_color != value:
			voice_color = value
			_boxes.clear()
			queue_redraw()
## False draws only when a new bar arrives, which costs far less beside a running game.
var smooth: bool = true
var live: bool = false:
	set(value):
		live = value
		set_process(value)
		if not value:
			_now = 0.0
		queue_redraw()

var _style: RefCounted
var _bars := PackedFloat32Array()
var _now: float = 0.0
var _clock: float = 0.0
var _boxes: Dictionary = {}


func _init(style: RefCounted) -> void:
	_style = style
	voice_color = style.green
	custom_minimum_size = style.size(200, 84)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	style.name_for_reader(self, "Microphone level")
	set_process(false)


func feed(peak_db: float) -> void:
	_now = maxf(_now, _height_of(peak_db))


func clear() -> void:
	_bars.clear()
	_now = 0.0
	queue_redraw()


static func _height_of(db: float) -> float:
	return clampf((db - FLOOR_DB) / (TOP_DB - FLOOR_DB), 0.0, 1.0)


func _process(delta: float) -> void:
	if not is_visible_in_tree():
		return
	_clock += delta
	var pushed := false
	while _clock >= STEP:
		_clock -= STEP
		_bars.append(_now)
		_now *= 0.55
		pushed = true
	var keep := ceili(size.x / (PITCH * _style.scale)) + 2
	if _bars.size() > keep:
		_bars = _bars.slice(_bars.size() - keep)
	if pushed or (smooth and not _style.calm):
		queue_redraw()


func _box(voice: bool, fade: int) -> StyleBoxFlat:
	var key := fade + (FADE_STEPS + 1 if voice else 0)
	if not _boxes.has(key):
		var color := voice_color if voice else Color(_style.ink, 0.28)
		color.a *= float(fade) / FADE_STEPS
		_boxes[key] = _style.box(color, BAR * 0.5)
	return _boxes[key]


func _draw() -> void:
	var pitch: float = PITCH * _style.scale
	var bar: float = maxf(2.0, roundf(BAR * _style.scale))
	var slide := (_clock / STEP) * pitch if live and smooth and not _style.calm else 0.0
	var voice_height := _height_of(VOICE_DB)
	for i: int in ceili(size.x / pitch) + 1:
		var x := size.x - bar - i * pitch - slide
		if x < 0.0:
			break
		var at := _bars.size() - 1 - i
		var level := _bars[at] if at >= 0 else 0.0
		var h := maxf(bar, level * size.y)
		var fade := clampi(ceili(x / (size.x * 0.3) * FADE_STEPS), 1, FADE_STEPS)
		draw_style_box(_box(level > voice_height, fade), Rect2(x, (size.y - h) * 0.5, bar, h))

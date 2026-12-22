@tool
extends Control
## One small mark with one meaning everywhere in Playtest Studio:
## idle (hollow), work (turning), done (check), warn (!), rec (red dot).

const TURNS_PER_SECOND := 0.9
const BLINK_SECONDS := 0.6

var kind: String = "idle":
	set(value):
		if kind == value:
			return
		kind = value
		_clock = 0.0
		_lit = true
		set_process(kind in ["work", "rec"])
		queue_redraw()

var _style: RefCounted
var _clock: float = 0.0
var _lit: bool = true


func _init(style: RefCounted, points: float = 16.0) -> void:
	_style = style
	custom_minimum_size = style.size(points, points)
	size_flags_vertical = Control.SIZE_SHRINK_CENTER
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_process(false)


func _process(delta: float) -> void:
	if not is_visible_in_tree() or _style.calm:
		return
	_clock += delta
	if kind == "work":
		queue_redraw()
	elif _clock >= BLINK_SECONDS:
		# A blink redraws twice a second. A smooth pulse would redraw every frame during a recording.
		_clock = 0.0
		_lit = not _lit
		queue_redraw()


func _draw() -> void:
	var c := size * 0.5
	var r := minf(size.x, size.y) * 0.5 - 1.0
	var w := maxf(1.5, r * 0.24)
	var cut: Color = _style.stage
	match kind:
		"done":
			draw_circle(c, r, _style.green, true, -1.0, true)
			draw_polyline(PackedVector2Array([c + Vector2(-0.45, 0.02) * r, c + Vector2(-0.12, 0.36) * r, c + Vector2(0.46, -0.32) * r]), cut, w, true)
		"warn":
			draw_circle(c, r, _style.amber, true, -1.0, true)
			draw_line(c + Vector2(0, -0.5) * r, c + Vector2(0, 0.12) * r, cut, w, true)
			draw_circle(c + Vector2(0, 0.48) * r, w * 0.6, cut, true, -1.0, true)
		"rec":
			draw_circle(c, r, Color(_style.red, 1.0 if _lit else 0.35), true, -1.0, true)
		"work":
			var turn := _clock * TAU * TURNS_PER_SECOND
			draw_arc(c, r - w * 0.5, 0.0, TAU, 32, Color(_style.ink, 0.15), w, true)
			draw_arc(c, r - w * 0.5, turn, turn + TAU * 0.3, 16, _style.ink, w, true)
		_:
			draw_arc(c, r - w * 0.5, 0.0, TAU, 32, Color(_style.ink, 0.35), maxf(1.2, w * 0.7), true)

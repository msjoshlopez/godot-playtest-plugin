@tool
extends Control
## Real-time horizontal dB VU meter with peak hold and voice-threshold tick for Playtest Studio.

const MIN_DB := -60.0
const MAX_DB := 0.0
const VOICE_THRESHOLD_DB := -45.0

var rms_db: float = -96.0
var peak_db: float = -96.0
var hold_db: float = -96.0
var _smooth_db: float = -60.0
var _hold_timer: float = 0.0
var active: bool = false
var status_tag: String = "OFF"


func _init() -> void:
	custom_minimum_size = Vector2(260, 28)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL


func set_levels(p_rms_db: float, p_peak_db: float, p_active: bool, p_tag: String = "") -> void:
	rms_db = p_rms_db
	peak_db = p_peak_db
	active = p_active
	status_tag = p_tag
	if p_active:
		if p_peak_db >= hold_db:
			hold_db = p_peak_db
			_hold_timer = 1.1
	else:
		hold_db = -96.0
		_smooth_db = MIN_DB
	queue_redraw()


func _process(delta: float) -> void:
	var target: float = clampf(peak_db if active else MIN_DB, MIN_DB, MAX_DB)
	var rate: float = 22.0 if target > _smooth_db else 10.0
	var next_smooth: float = lerpf(_smooth_db, target, clampf(delta * rate, 0.0, 1.0))
	var changed := absf(next_smooth - _smooth_db) > 0.05
	_smooth_db = next_smooth
	if active and hold_db > MIN_DB:
		if _hold_timer > 0.0:
			_hold_timer -= delta
		else:
			hold_db = maxf(MIN_DB, hold_db - delta * 26.0)
			changed = true
	if changed:
		queue_redraw()


func _db_norm(db: float) -> float:
	return clampf((db - MIN_DB) / (MAX_DB - MIN_DB), 0.0, 1.0)


func _draw() -> void:
	var rect := Rect2(Vector2.ZERO, size)
	if rect.size.x <= 4.0 or rect.size.y <= 4.0:
		return
	# Dark recessed chassis
	draw_rect(rect, Color("11161c"), true)
	draw_rect(rect, Color("334150"), false, 1.5)

	var inner := rect.grow(-3.0)
	var segments := 36
	var gap := 2.0
	var seg_w := (inner.size.x - gap * float(segments - 1)) / float(segments)
	var fill_n := _db_norm(_smooth_db)

	for i: int in segments:
		var frac := float(i + 1) / float(segments)
		var seg_rect := Rect2(inner.position.x + float(i) * (seg_w + gap), inner.position.y, seg_w, inner.size.y)
		var lit := active and frac <= fill_n and _smooth_db > MIN_DB + 0.4
		var col: Color
		if frac > 0.90:
			col = Color("ef476f") if lit else Color("2a1a20")
		elif frac > 0.72:
			col = Color("ffd166") if lit else Color("292418")
		else:
			col = Color("2ec4b6") if lit else Color("172429")
		draw_rect(seg_rect, col, true)

	# Voice threshold line (-45 dB)
	var tx := inner.position.x + inner.size.x * _db_norm(VOICE_THRESHOLD_DB)
	draw_line(Vector2(tx, inner.position.y), Vector2(tx, inner.end.y), Color(1.0, 0.85, 0.4, 0.65), 1.5)

	# Peak-hold marker
	if active and hold_db > MIN_DB + 0.5:
		var hx := inner.position.x + inner.size.x * _db_norm(hold_db)
		var hcol := Color("ff5c78") if hold_db > -4.0 else Color("fff6dc")
		draw_rect(Rect2(hx - 1.5, inner.position.y, 3.0, inner.size.y), hcol, true)

	# Optional crisp overlay tag on far right
	if not status_tag.is_empty():
		var font := ThemeDB.fallback_font
		var fsize := 11
		var tw := font.get_string_size(status_tag, HORIZONTAL_ALIGNMENT_LEFT, -1, fsize).x
		var pad := 6.0
		var badge := Rect2(inner.end.x - tw - pad * 2.0, inner.position.y + 2.0, tw + pad * 2.0, inner.size.y - 4.0)
		draw_rect(badge, Color(0.05, 0.08, 0.11, 0.82), true)
		var text_col := Color("2ec4b6") if status_tag == "LIVE" else (Color("ffd166") if status_tag == "SPEAK" else (Color("ef476f") if status_tag in ["SILENT", "MUTED", "BLOCKED"] else Color("94a3b8")))
		draw_string(font, Vector2(badge.position.x + pad, badge.position.y + badge.size.y * 0.75), status_tag, HORIZONTAL_ALIGNMENT_LEFT, -1, fsize, text_col)

extends CanvasLayer

const Loc = preload("res://scripts/localization.gd")

const CLOSE_TIME := 0.32
const OPEN_TIME := 0.34
const COVERED_FRAMES := 2
const DRAFT_SCENE := "res://scenes/draft.tscn"
const DRAFT_HOLD_TIME := 4.0
const TITLE_FADE_IN := 0.22
const TITLE_FADE_OUT := 0.2
const TITLE_FONT_SIZE := 180
const TITLE_COLOR := Color(1.0, 0.957, 0.761, 1.0)
const TITLE_OUTLINE_COLOR := Color(0.027, 0.192, 0.286, 1.0)
const TITLE_OUTLINE_SIZE := 24
const TITLE_SHADOW_COLOR := Color(0.0, 0.0, 0.0, 0.35)

var _curtains: Curtains
var _title_label: Label
var _busy := false
var _pending_scene := ""


func _ready() -> void:
	layer = 100
	process_mode = Node.PROCESS_MODE_ALWAYS
	_curtains = Curtains.new()
	_curtains.visible = false
	add_child(_curtains)
	_curtains.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_curtains.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_curtains.resized.connect(_curtains.queue_redraw)
	_build_title()


func change_scene(scene_path: String) -> void:
	if scene_path.is_empty():
		return
	if _busy:
		_pending_scene = scene_path
		return
	_run_transition(scene_path)


func _run_transition(scene_path: String) -> void:
	_busy = true
	_reset_title()
	_curtains.mouse_filter = Control.MOUSE_FILTER_STOP
	await _animate_curtains(1.0, CLOSE_TIME, Tween.TRANS_CUBIC, Tween.EASE_IN_OUT)

	# A later request made while the curtains were closing takes priority.
	var target := (
		_pending_scene if not _pending_scene.is_empty() else scene_path
	)
	_pending_scene = ""
	# Before a draft the curtain stays closed for a while with a big round
	# title. The scene is swapped only after this pause, so the draft rules
	# and timers start once the curtain opens.
	if target == DRAFT_SCENE:
		await _play_round_title(GameState.get_current_round(GameState.game_code))
	while not target.is_empty():
		var error := get_tree().change_scene_to_file(target)
		if error != OK:
			push_error("Не удалось открыть сцену: %s" % target)
		# Let the new scene initialize (and queue a redirect from _ready,
		# if it needs one) while the screen is still covered.
		for _frame in range(COVERED_FRAMES):
			await get_tree().process_frame
		target = _pending_scene
		_pending_scene = ""

	await _animate_curtains(0.0, OPEN_TIME, Tween.TRANS_CUBIC, Tween.EASE_IN_OUT)

	_curtains.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_busy = false
	if not _pending_scene.is_empty():
		var next_scene := _pending_scene
		_pending_scene = ""
		_run_transition(next_scene)


func _animate_curtains(
	target: float,
	duration: float,
	trans: Tween.TransitionType,
	ease_type: Tween.EaseType,
) -> void:
	_curtains.visible = true
	var tween := create_tween()
	tween.tween_method(
		_set_closed, _curtains.closed, target, duration
	).set_trans(trans).set_ease(ease_type)
	await tween.finished


func _set_closed(value: float) -> void:
	_curtains.closed = clampf(value, 0.0, 1.0)
	_curtains.visible = _curtains.closed > 0.0005
	_curtains.queue_redraw()


func _build_title() -> void:
	_title_label = Label.new()
	_title_label.name = "RoundTitle"
	_title_label.visible = false
	_title_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_title_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_title_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_title_label.modulate = Color(1, 1, 1, 0)
	_title_label.add_theme_font_size_override("font_size", TITLE_FONT_SIZE)
	_title_label.add_theme_color_override("font_color", TITLE_COLOR)
	_title_label.add_theme_color_override(
		"font_outline_color", TITLE_OUTLINE_COLOR
	)
	_title_label.add_theme_constant_override("outline_size", TITLE_OUTLINE_SIZE)
	_title_label.add_theme_color_override(
		"font_shadow_color", TITLE_SHADOW_COLOR
	)
	_title_label.add_theme_constant_override("shadow_offset_x", 0)
	_title_label.add_theme_constant_override("shadow_offset_y", 12)
	_title_label.add_theme_constant_override(
		"shadow_outline_size", TITLE_OUTLINE_SIZE
	)
	add_child(_title_label)
	_title_label.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_title_label.resized.connect(_update_title_pivot)


func _update_title_pivot() -> void:
	if _title_label == null:
		return
	_title_label.pivot_offset = _title_label.size * 0.5


func _reset_title() -> void:
	if _title_label == null:
		return
	_title_label.visible = false
	_title_label.text = ""
	_title_label.modulate = Color(1, 1, 1, 0)
	_title_label.scale = Vector2.ONE


func _play_round_title(round_number: int) -> void:
	_update_title_pivot()
	_title_label.text = Loc.t(
		"round_title", [maxi(round_number, 1)]
	)
	_title_label.modulate = Color(1, 1, 1, 0)
	_title_label.scale = Vector2(0.9, 0.9)
	_title_label.visible = true

	var hold := maxf(
		DRAFT_HOLD_TIME - TITLE_FADE_IN - TITLE_FADE_OUT, 0.0
	)
	var tween := create_tween()
	tween.tween_property(_title_label, "modulate:a", 1.0, TITLE_FADE_IN)
	tween.parallel().tween_property(
		_title_label, "scale", Vector2.ONE, TITLE_FADE_IN
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.tween_interval(hold)
	tween.tween_property(_title_label, "modulate:a", 0.0, TITLE_FADE_OUT)
	tween.parallel().tween_property(
		_title_label, "scale", Vector2(0.97, 0.97), TITLE_FADE_OUT
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	await tween.finished
	_title_label.visible = false
	_title_label.scale = Vector2.ONE


class Curtains:
	extends Control

	const OVERLAP := 8.0
	const FOLD_STEP := 4.0
	const FOLD_LENGTH := 56.0
	const TRIM_WIDTH := 14.0
	const PELMET_HEIGHT := 46.0
	const HEM_HEIGHT := 8.0
	const SHADOW_STRIP := 7.0
	const SHADOW_ALPHAS := [0.14, 0.10, 0.06, 0.03]
	const TOP_COLOR := Color(0.169, 0.561, 0.659, 1.0)
	const BOTTOM_COLOR := Color(0.055, 0.243, 0.361, 1.0)
	const PELMET_COLOR := Color(0.027, 0.192, 0.286, 0.55)
	const PELMET_SHEEN := Color(0.784, 0.984, 0.969, 0.28)
	const FOLD_LIGHT := Color(0.843, 0.984, 0.984, 1.0)
	const FOLD_DARK := Color(0.016, 0.157, 0.239, 1.0)
	const GOLD_COLOR := Color(0.988, 0.847, 0.376, 1.0)
	const GOLD_LIGHT := Color(1.0, 0.957, 0.761, 1.0)
	const GOLD_DARK := Color(0.722, 0.522, 0.078, 1.0)
	const LILAC_COLOR := Color(0.706, 0.565, 0.941, 1.0)
	const LILAC_LIGHT := Color(0.851, 0.784, 1.0, 1.0)
	const LILAC_DARK := Color(0.486, 0.361, 0.769, 1.0)
	const EDGE_SHADOW := Color(0.012, 0.11, 0.18, 1.0)

	var closed := 0.0

	func _draw() -> void:
		if closed <= 0.0005:
			return
		var view := size
		if view.x <= 0.0 or view.y <= 0.0:
			return

		var panel_width := view.x * 0.5 + OVERLAP * 0.5
		var left_x := -panel_width * (1.0 - closed)
		var right_x := view.x - panel_width * closed
		var left_rect := Rect2(left_x, 0.0, panel_width, view.y)
		var right_rect := Rect2(right_x, 0.0, panel_width, view.y)

		_draw_edge_shadow(left_rect.end.x, 1.0, view)
		_draw_edge_shadow(right_rect.position.x, -1.0, view)
		_draw_panel(left_rect, true, view)
		_draw_panel(right_rect, false, view)

	func _draw_edge_shadow(edge_x: float, direction: float, view: Vector2) -> void:
		for index in range(SHADOW_ALPHAS.size()):
			var alpha: float = SHADOW_ALPHAS[index]
			var offset := SHADOW_STRIP * float(index)
			var x := (
				edge_x + offset if direction > 0.0
				else edge_x - offset - SHADOW_STRIP
			)
			draw_rect(
				Rect2(x, 0.0, SHADOW_STRIP + 0.5, view.y),
				Color(EDGE_SHADOW, alpha),
			)

	func _draw_panel(rect: Rect2, is_left: bool, view: Vector2) -> void:
		var x0 := rect.position.x
		var x1 := rect.end.x
		var height := rect.size.y
		var vis_x0 := maxf(x0, 0.0)
		var vis_x1 := minf(x1, view.x)
		if vis_x1 <= vis_x0:
			return
		var inner_x := x1 if is_left else x0

		# Base velvet gradient.
		draw_polygon(
			PackedVector2Array([
				Vector2(x0, 0.0), Vector2(x1, 0.0),
				Vector2(x1, height), Vector2(x0, height),
			]),
			PackedColorArray([TOP_COLOR, TOP_COLOR, BOTTOM_COLOR, BOTTOM_COLOR]),
		)

		# Vertical pleats, mirrored around the inner edge of each panel.
		var strip_start := (
			x0 + floorf((vis_x0 - x0) / FOLD_STEP) * FOLD_STEP
		)
		var x := strip_start
		while x < vis_x1:
			var strip_end := minf(x + FOLD_STEP, x1)
			var center_x := (x + strip_end) * 0.5
			var distance := (
				(inner_x - center_x) if is_left else (center_x - inner_x)
			)
			var wave := sin(distance / FOLD_LENGTH * TAU)
			var color := (
				Color(FOLD_LIGHT, 0.10 + 0.14 * wave) if wave >= 0.0
				else Color(FOLD_DARK, 0.12 - 0.26 * wave)
			)
			draw_rect(Rect2(x, 0.0, strip_end - x, height), color)
			x += FOLD_STEP

		# Top pelmet with golden band.
		var pelmet := minf(PELMET_HEIGHT, height)
		draw_rect(Rect2(x0, 0.0, x1 - x0, pelmet), PELMET_COLOR)
		draw_rect(
			Rect2(x0, 0.0, x1 - x0, 2.0), PELMET_SHEEN
		)
		var band_y := pelmet - 10.0
		draw_rect(Rect2(x0, band_y, x1 - x0, 8.0), GOLD_COLOR)
		draw_rect(Rect2(x0, band_y, x1 - x0, 2.0), GOLD_LIGHT)
		draw_rect(Rect2(x0, band_y + 6.0, x1 - x0, 2.0), GOLD_DARK)
		draw_rect(Rect2(x0, band_y + 8.0, x1 - x0, 2.0), LILAC_COLOR)

		# Bottom golden hem.
		var hem_y := height - HEM_HEIGHT
		draw_rect(Rect2(x0, hem_y, x1 - x0, HEM_HEIGHT), GOLD_DARK)
		draw_rect(Rect2(x0, hem_y, x1 - x0, 2.0), GOLD_COLOR)

		# Golden trim along the inner edge of the curtain.
		var trim_x := (x1 - TRIM_WIDTH) if is_left else x0
		draw_rect(Rect2(trim_x, 0.0, TRIM_WIDTH, height), GOLD_COLOR)
		var light_x := (
			trim_x + 2.0 if is_left else trim_x + TRIM_WIDTH - 4.0
		)
		draw_rect(Rect2(light_x, 0.0, 2.0, height), GOLD_LIGHT)
		var dark_x := (
			trim_x + TRIM_WIDTH - 3.0 if is_left else trim_x
		)
		draw_rect(Rect2(dark_x, 0.0, 3.0, height), GOLD_DARK)
		var lilac_x := trim_x + 5.0
		draw_rect(Rect2(lilac_x, 0.0, 4.0, height), LILAC_COLOR)
		draw_rect(Rect2(lilac_x, 0.0, 1.0, height), LILAC_LIGHT)
		draw_rect(Rect2(lilac_x + 3.0, 0.0, 1.0, height), LILAC_DARK)

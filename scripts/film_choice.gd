extends Control

const Loc = preload("res://scripts/localization.gd")

const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const LOBBY_SCENE := "res://scenes/lobby.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const VOTING_SCENE := "res://scenes/voting.tscn"
const ACTORS_PATH := "res://actors.json"
const FILMS_PATH := "res://films.json"
const DISLIKE_TEXTURE := preload("res://dislike.png")
const ACTOR_CARD_SCENE := preload("res://scenes/components/actor_card.tscn")

const POLL_INTERVAL := 0.12
const FINISHED_HOLD_MS := 1600
const TIMER_WARNING_SECONDS := 5.0
const TIMER_COLOR := Color(0.07, 0.2, 0.34, 1)
const TIMER_WARNING_COLOR := Color(0.72, 0.16, 0.14, 1)
const CARD_WIDTH := 140.0
const CARD_HEIGHT := 192.0
const CARD_RADIUS := 12
const CARD_BORDER := 3
const TITLE_PLATE_HEIGHT := 44.0
const MAX_CARDS_PER_ROW := 7
const ROW_SEPARATION := 12
const DISLIKE_BUTTON_SIZE := 42.0
const DISLIKE_BUTTON_MARGIN := 6.0
const DECK_SIZE := 7
const SUBTITLE_COLOR := Color(0.09, 0.23, 0.39, 1)
const SUBTITLE_MY_TURN_COLOR := Color(0.76, 0.32, 0.03, 1)
const SUBTITLE_BLINK_HALF_PERIOD := 0.45
const SUBTITLE_BLINK_MIN_ALPHA := 0.28
const CARD_BORDER_ACTIVE_COLOR := Color(0.72, 0.52, 0.08, 1)
const CARD_BORDER_IDLE_COLOR := Color(0.09, 0.23, 0.39, 1)
const CARD_SHADOW_ACTIVE_COLOR := Color(0.72, 0.52, 0.08, 0.36)
const CARD_SHADOW_IDLE_COLOR := Color(0, 0, 0, 0.16)
const FILM_EXIT_BORDER_COLOR := Color(0.72, 0.16, 0.14, 1)
const FILM_EXIT_SHADOW_COLOR := Color(0.72, 0.16, 0.14, 0.42)
const FILM_EXIT_POP_TIME := 0.09
const FILM_EXIT_SHAKE_STEPS := [
	[0.05, 3.2],
	[0.06, -3.2],
	[0.05, 1.8],
	[0.03, 0.0],
]
const FILM_EXIT_FLY_TIME := 0.36
const FILM_EXIT_DRIFT_X := 26.0
const FILM_EXIT_DRIFT_Y := 58.0
const FILM_EXIT_SCALE_END := 0.78
const FILM_SLIDE_TIME := 0.30
const FILM_SLIDE_DELAY := 0.26

var _films_by_id: Dictionary = {}
var _actors_by_id: Dictionary = {}
var _participants_by_id: Dictionary = {}
var _avatar_textures: Dictionary = {}

var _queue_signature := "__uninitialized__"
var _film_cards: Dictionary = {}
var _film_rows: Array[HBoxContainer] = []
var _film_remaining: Array[String] = []
var _film_slide_tweens: Dictionary = {}
var _films_initialized := false
var _films_enabled := false
var _film_layout_generation := 0
var _film_reflow_layer: Control
var _film_fx_layer: Control

var _poll_elapsed := 0.0
var _turn_deadline := 0.0
var _finished_started_ms := -1
var _click_lock := false
var _leaving := false
var _rules_active := false
var _subtitle_my_turn := false
var _subtitle_blink_tween: Tween

@onready var subtitle: Label = $SubtitleCenter/SubtitlePlate/Subtitle
@onready var timer_label: Label = $TimerLabel
@onready var queue_box: HBoxContainer = $QueueCenter/QueueBox
@onready var films_box: VBoxContainer = $FilmsArea/Scroll/FilmsCenter
@onready var deck_box: HBoxContainer = $DeckArea/DeckSlots


func _ready() -> void:
	if GameState.game_code.is_empty():
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	if GameState.role == GameState.ROLE_GUEST:
		_open_scene(WAITING_SCENE)
		return
	if GameState.get_current_round(GameState.game_code) != 2:
		_open_scene(WAITING_SCENE)
		return
	if VotingState.has_voting():
		_open_scene(VOTING_SCENE)
		return
	if not FilmSelectionState.has_selection():
		if (
			not GameState.is_remote()
			and GameState.is_host
			and GameState.are_all_players_drafted(GameState.game_code)
		):
			FilmSelectionState.create_selection()
		if not FilmSelectionState.has_selection():
			_open_scene(WAITING_SCENE)
			return
	if GameState.has_film_rounds(GameState.game_code):
		_open_scene(WAITING_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	_load_actors()
	_load_films()
	_load_participants()
	_build_deck()
	_build_film_fx_layer()
	_refresh()
	if (
		not _leaving
		and FilmSelectionState.get_phase() == FilmSelectionState.PHASE_CHOOSING
		and not GameState.has_rules_shown("film_choice")
	):
		await _show_rules()


func _show_rules() -> void:
	_rules_active = true
	timer_label.visible = false
	_set_subtitle_my_turn(false)
	await GameState.mark_rules_shown("film_choice")
	await FilmSelectionState.pause_turn_for_rules()
	if not is_inside_tree() or _leaving:
		return
	RulesOverlay.play("film_choice")
	await RulesOverlay.finished
	if not is_inside_tree() or _leaving:
		return
	_rules_active = false
	await FilmSelectionState.anchor_turn_after_rules()
	if not is_inside_tree() or _leaving:
		return
	_refresh()


func _process(delta: float) -> void:
	if _leaving or _rules_active:
		return
	_update_timer()
	_poll_elapsed += delta
	if _poll_elapsed < POLL_INTERVAL:
		return
	_poll_elapsed = 0.0
	_refresh()


func _refresh() -> void:
	if GameState.game_code.is_empty() or not GameState.game_exists(
		GameState.game_code
	):
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	if GameState.get_current_round(GameState.game_code) != 2:
		_open_scene(WAITING_SCENE)
		return
	if VotingState.has_voting():
		_open_scene(VOTING_SCENE)
		return

	var has_rounds := GameState.has_film_rounds(GameState.game_code)
	var choice := FilmSelectionState.get_selection()
	if choice.is_empty() and not has_rounds:
		if (
			not GameState.is_remote()
			and GameState.is_host
			and GameState.are_all_players_drafted(GameState.game_code)
		):
			FilmSelectionState.create_selection()
			choice = FilmSelectionState.get_selection()
		if choice.is_empty():
			_open_scene(WAITING_SCENE)
			return

	var phase := str(choice.get("phase", ""))
	if phase == FilmSelectionState.PHASE_FINISHED or has_rounds:
		_refresh_finished(choice, has_rounds)
		return
	if phase != FilmSelectionState.PHASE_CHOOSING:
		_open_scene(WAITING_SCENE)
		return
	_refresh_choosing(choice)


func _refresh_choosing(choice: Dictionary) -> void:
	_turn_deadline = float(choice.get("turn_deadline", 0.0))

	var remaining := _string_array(choice.get("remaining", []))
	var current_id := _current_player_id(choice)
	var now := GameState.now()
	var can_click := (
		current_id == GameState.participant_id
		and _turn_deadline > 0.0
		and now < _turn_deadline
	)
	_set_subtitle_my_turn(can_click)
	_refresh_films(remaining, can_click)
	_refresh_queue(choice)
	_update_timer()


func _refresh_finished(choice: Dictionary, has_rounds: bool) -> void:
	_turn_deadline = 0.0
	_set_subtitle_my_turn(false)
	if _finished_started_ms < 0:
		_finished_started_ms = Time.get_ticks_msec()

	var phase := str(choice.get("phase", ""))
	if (
		phase == FilmSelectionState.PHASE_FINISHED
		and not has_rounds
		and not GameState.is_remote()
		and GameState.is_host
	):
		GameState.create_film_rounds_from_choice()

	var remaining := _string_array(choice.get("remaining", []))
	_refresh_films(remaining, false)
	_refresh_queue(choice)
	_update_timer()

	if Time.get_ticks_msec() - _finished_started_ms >= FINISHED_HOLD_MS:
		_open_scene(WAITING_SCENE)


func _refresh_films(remaining: Array[String], can_click: bool) -> void:
	var remaining_changed := (
		not _films_initialized or remaining != _film_remaining
	)
	if not remaining_changed:
		if can_click != _films_enabled:
			_films_enabled = can_click
			_update_film_card_states(can_click)
		return
	_films_enabled = can_click
	_films_initialized = true
	_film_remaining = remaining.duplicate()
	_apply_film_remaining(remaining, can_click)


func _apply_film_remaining(
	remaining: Array[String], can_click: bool
) -> void:
	var old_positions: Dictionary = {}
	for film_id in _film_cards.keys():
		var existing: Dictionary = _film_cards[film_id]
		var existing_card := existing["card"] as Control
		if is_instance_valid(existing_card):
			old_positions[film_id] = existing_card.global_position

	_kill_film_slide_tweens()

	var survivor_ids: Array[String] = []
	for film_id in remaining:
		if _film_cards.has(film_id) and old_positions.has(film_id):
			survivor_ids.append(film_id)

	var remaining_lookup: Dictionary = {}
	for film_id in remaining:
		remaining_lookup[film_id] = true

	var removed_ids: Array[String] = []
	for film_id in _film_cards.keys():
		if not remaining_lookup.has(film_id):
			removed_ids.append(str(film_id))

	for film_id in removed_ids:
		var removed_meta: Dictionary = _film_cards[film_id]
		_film_cards.erase(film_id)
		var removed_card := removed_meta["card"] as Control
		var removed_slot := removed_meta["slot"] as Control
		if is_instance_valid(removed_slot):
			if (
				is_instance_valid(removed_card)
				and removed_card.get_parent() == removed_slot
			):
				removed_slot.remove_child(removed_card)
			if removed_slot.get_parent() != null:
				removed_slot.get_parent().remove_child(removed_slot)
			removed_slot.queue_free()
		if is_instance_valid(removed_card):
			var start_pos: Vector2 = old_positions.get(film_id, Vector2.ZERO)
			_start_film_exit_animation(removed_card, removed_meta, start_pos)

	var can_reflow := (
		not survivor_ids.is_empty()
		and _film_reflow_layer != null
		and is_instance_valid(_film_reflow_layer)
	)
	if can_reflow:
		for film_id in survivor_ids:
			var survivor_meta: Dictionary = _film_cards[film_id]
			var survivor_card := survivor_meta["card"] as Control
			if is_instance_valid(survivor_card):
				_hold_film_card_for_reflow(
					survivor_card, old_positions[film_id]
				)

	for film_id in remaining:
		if not _film_cards.has(film_id):
			_film_cards[film_id] = _create_film_card_entry(
				film_id, can_click
			)

	_rebuild_film_rows(remaining)
	_update_film_card_states(can_click)

	if not can_reflow:
		return
	_film_layout_generation += 1
	_animate_film_reflow(remaining, old_positions, _film_layout_generation)


func _rebuild_film_rows(remaining: Array[String]) -> void:
	for row in _film_rows:
		if not is_instance_valid(row):
			continue
		for child in row.get_children():
			row.remove_child(child)
		if row.get_parent() == films_box:
			films_box.remove_child(row)
		row.queue_free()
	_film_rows.clear()
	for row_ids in _split_film_rows(remaining):
		var row := HBoxContainer.new()
		row.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.alignment = BoxContainer.ALIGNMENT_CENTER
		row.add_theme_constant_override("separation", int(ROW_SEPARATION))
		for film_id in row_ids:
			var meta: Dictionary = _film_cards[film_id]
			row.add_child(meta["slot"])
		films_box.add_child(row)
		_film_rows.append(row)


func _update_film_card_states(enabled: bool) -> void:
	for film_id in _film_remaining:
		var meta_value = _film_cards.get(film_id)
		if typeof(meta_value) != TYPE_DICTIONARY:
			continue
		var meta: Dictionary = meta_value
		_apply_film_card_state(meta, enabled)


func _apply_film_card_state(meta: Dictionary, enabled: bool) -> void:
	var card_style := meta["card_style"] as StyleBoxFlat
	if card_style != null:
		card_style.shadow_color = (
			CARD_SHADOW_ACTIVE_COLOR if enabled else CARD_SHADOW_IDLE_COLOR
		)
		card_style.shadow_size = 5 if enabled else 4
	var border_style := meta["border_style"] as StyleBoxFlat
	if border_style != null:
		border_style.border_color = (
			CARD_BORDER_ACTIVE_COLOR if enabled else CARD_BORDER_IDLE_COLOR
		)
	var button := meta["button"] as Button
	if button == null:
		return
	button.disabled = not enabled
	button.mouse_default_cursor_shape = (
		Control.CURSOR_POINTING_HAND
		if enabled
		else Control.CURSOR_ARROW
	)
	button.tooltip_text = (
		Loc.t("fc_exclude_tooltip") if enabled else Loc.t("fc_wait_tooltip")
	)
	button.modulate = Color(1, 1, 1, 1.0 if enabled else 0.62)


func _kill_film_slide_tweens() -> void:
	for film_id in _film_slide_tweens.keys():
		var tween = _film_slide_tweens[film_id]
		if tween != null and tween.is_valid():
			tween.kill()
	_film_slide_tweens.clear()


func _kill_film_slide_tween(film_id: String) -> void:
	var tween = _film_slide_tweens.get(film_id)
	if tween != null and tween.is_valid():
		tween.kill()
	_film_slide_tweens.erase(film_id)


func _animate_film_reflow(
	remaining: Array[String], old_positions: Dictionary, generation: int
) -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	if (
		generation != _film_layout_generation
		or _leaving
		or not is_inside_tree()
	):
		return
	if _film_reflow_layer == null or not is_instance_valid(_film_reflow_layer):
		for film_id in remaining:
			_settle_film_card(film_id)
		return
	var layer_global := _film_reflow_layer.global_position
	for film_id in remaining:
		if not _film_cards.has(film_id) or not old_positions.has(film_id):
			continue
		var meta: Dictionary = _film_cards[film_id]
		var card := meta["card"] as Control
		if not is_instance_valid(card):
			continue
		var slot := meta["slot"] as Control
		if not is_instance_valid(slot) or not slot.is_inside_tree():
			continue
		if card.get_parent() != _film_reflow_layer:
			continue
		var target_position := slot.global_position - layer_global
		if card.position.distance_squared_to(target_position) < 0.01:
			_settle_film_card(film_id)
			continue
		_kill_film_slide_tween(film_id)
		var tween := create_tween()
		_film_slide_tweens[film_id] = tween
		tween.tween_property(
			card, "position", target_position, FILM_SLIDE_TIME
		).set_delay(FILM_SLIDE_DELAY).set_trans(Tween.TRANS_CUBIC).set_ease(
			Tween.EASE_OUT
		)
		tween.tween_callback(_on_film_slide_finished.bind(film_id, tween))


func _on_film_slide_finished(film_id: String, tween: Tween) -> void:
	if _film_slide_tweens.get(film_id) == tween:
		_film_slide_tweens.erase(film_id)
	_settle_film_card(film_id)


func _settle_film_card(film_id: String) -> void:
	var value = _film_cards.get(film_id)
	if typeof(value) != TYPE_DICTIONARY:
		return
	var meta: Dictionary = value
	var card := meta["card"] as Control
	var slot := meta["slot"] as Control
	if not is_instance_valid(card) or not is_instance_valid(slot):
		return
	var parent := card.get_parent()
	if parent != slot:
		if parent != null:
			parent.remove_child(card)
		slot.add_child(card)
	card.position = Vector2.ZERO
	card.size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	card.pivot_offset = card.size * 0.5
	card.scale = Vector2.ONE
	card.rotation = 0.0


func _hold_film_card_for_reflow(card: Control, global_pos: Vector2) -> void:
	var parent := card.get_parent()
	if parent != _film_reflow_layer:
		if parent != null:
			parent.remove_child(card)
		_film_reflow_layer.add_child(card)
	card.size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	card.position = global_pos - _film_reflow_layer.global_position
	card.pivot_offset = card.size * 0.5
	card.scale = Vector2.ONE
	card.rotation = 0.0


func _build_film_fx_layer() -> void:
	if _film_reflow_layer == null or not is_instance_valid(_film_reflow_layer):
		_film_reflow_layer = _create_film_overlay_layer("FilmReflowLayer", 10)
	if _film_fx_layer == null or not is_instance_valid(_film_fx_layer):
		_film_fx_layer = _create_film_overlay_layer("FilmFxLayer", 20)


func _create_film_overlay_layer(layer_name: String, layer_z: int) -> Control:
	var layer := Control.new()
	layer.name = layer_name
	layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.z_index = layer_z
	add_child(layer)
	layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	return layer


func _start_film_exit_animation(
	card: Control, meta: Dictionary, start_pos: Vector2
) -> void:
	if _film_fx_layer == null or not is_instance_valid(_film_fx_layer):
		card.queue_free()
		return
	var button := meta["button"] as Button
	if button != null:
		button.mouse_filter = Control.MOUSE_FILTER_IGNORE
	if card.get_parent() != null:
		card.get_parent().remove_child(card)
	_film_fx_layer.add_child(card)
	card.size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	card.position = start_pos - _film_fx_layer.global_position
	card.pivot_offset = card.size * 0.5
	card.scale = Vector2.ONE
	card.rotation = 0.0
	card.modulate = Color(1, 1, 1, 1)

	var center_x := start_pos.x + CARD_WIDTH * 0.5
	var viewport_width := get_viewport_rect().size.x
	var side := -1.0 if center_x < viewport_width * 0.5 else 1.0
	var card_style := meta["card_style"] as StyleBoxFlat
	var border_style := meta["border_style"] as StyleBoxFlat

	var tween := create_tween()
	if border_style != null:
		tween.tween_property(
			border_style, "border_color", FILM_EXIT_BORDER_COLOR, 0.08
		)
	else:
		tween.tween_interval(0.08)
	if card_style != null:
		tween.parallel().tween_property(
			card_style, "shadow_color", FILM_EXIT_SHADOW_COLOR, 0.08
		)
	tween.parallel().tween_property(
		card, "scale", Vector2(1.06, 1.06), FILM_EXIT_POP_TIME
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	for step in FILM_EXIT_SHAKE_STEPS:
		tween.tween_property(
			card, "rotation", deg_to_rad(float(step[1])) * side, float(step[0])
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	var fly_target := card.position + Vector2(
		FILM_EXIT_DRIFT_X * side, FILM_EXIT_DRIFT_Y
	)
	tween.tween_property(
		card, "position", fly_target, FILM_EXIT_FLY_TIME
	).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN)
	tween.parallel().tween_property(
		card,
		"scale",
		Vector2(FILM_EXIT_SCALE_END, FILM_EXIT_SCALE_END),
		FILM_EXIT_FLY_TIME,
	).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN)
	tween.parallel().tween_property(
		card, "rotation", deg_to_rad(8.0) * side, FILM_EXIT_FLY_TIME
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	tween.parallel().tween_property(
		card, "modulate:a", 0.0, FILM_EXIT_FLY_TIME
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	tween.tween_callback(card.queue_free)


func _split_film_rows(film_ids: Array[String]) -> Array:
	var rows: Array = []
	var total := film_ids.size()
	if total == 0:
		return rows
	var row_count := ceili(float(total) / float(MAX_CARDS_PER_ROW))
	var base := floori(float(total) / float(row_count))
	var extra := total - base * row_count
	var index := 0
	for row_index in range(row_count):
		var count := base + (1 if row_index < extra else 0)
		var row: Array = []
		for _i in range(count):
			row.append(film_ids[index])
			index += 1
		rows.append(row)
	return rows


func _create_film_card_entry(film_id: String, enabled: bool) -> Dictionary:
	var slot := Control.new()
	slot.custom_minimum_size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	slot.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var parts := _create_film_card(film_id, enabled)
	var card := parts["card"] as PanelContainer
	slot.add_child(card)
	card.position = Vector2.ZERO
	card.size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	parts["slot"] = slot
	return parts


func _create_film_card(film_id: String, enabled: bool) -> Dictionary:
	var border_color := (
		CARD_BORDER_ACTIVE_COLOR if enabled else CARD_BORDER_IDLE_COLOR
	)
	var card := PanelContainer.new()
	card.custom_minimum_size = Vector2(CARD_WIDTH, CARD_HEIGHT)
	card.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var card_style := StyleBoxFlat.new()
	card_style.bg_color = Color(1, 1, 1, 0.96)
	card_style.corner_radius_top_left = CARD_RADIUS
	card_style.corner_radius_top_right = CARD_RADIUS
	card_style.corner_radius_bottom_right = CARD_RADIUS
	card_style.corner_radius_bottom_left = CARD_RADIUS
	card_style.shadow_color = (
		CARD_SHADOW_ACTIVE_COLOR if enabled else CARD_SHADOW_IDLE_COLOR
	)
	card_style.shadow_size = 5 if enabled else 4
	card_style.shadow_offset = Vector2(0, 2)
	card.add_theme_stylebox_override("panel", card_style)

	var layout := Control.new()
	layout.mouse_filter = Control.MOUSE_FILTER_IGNORE
	card.add_child(layout)

	var poster_clip := PanelContainer.new()
	poster_clip.mouse_filter = Control.MOUSE_FILTER_IGNORE
	poster_clip.clip_children = CanvasItem.CLIP_CHILDREN_ONLY
	var poster_back_style := StyleBoxFlat.new()
	poster_back_style.bg_color = Color(1, 1, 1, 1)
	poster_back_style.corner_radius_top_left = CARD_RADIUS
	poster_back_style.corner_radius_top_right = CARD_RADIUS
	poster_back_style.corner_radius_bottom_right = CARD_RADIUS
	poster_back_style.corner_radius_bottom_left = CARD_RADIUS
	poster_clip.add_theme_stylebox_override("panel", poster_back_style)
	layout.add_child(poster_clip)
	poster_clip.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var poster := TextureRect.new()
	poster.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	poster.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	poster.mouse_filter = Control.MOUSE_FILTER_IGNORE
	poster.texture = _film_poster(film_id)
	poster_clip.add_child(poster)

	var plate := PanelContainer.new()
	plate.mouse_filter = Control.MOUSE_FILTER_IGNORE
	plate.anchor_left = 0.0
	plate.anchor_top = 1.0
	plate.anchor_right = 1.0
	plate.anchor_bottom = 1.0
	plate.offset_left = 0.0
	plate.offset_top = -TITLE_PLATE_HEIGHT
	plate.offset_right = 0.0
	plate.offset_bottom = 0.0
	plate.grow_horizontal = Control.GROW_DIRECTION_BOTH
	plate.grow_vertical = Control.GROW_DIRECTION_BEGIN
	var plate_style := StyleBoxFlat.new()
	plate_style.bg_color = Color(1, 1, 1, 0.94)
	plate_style.content_margin_left = 5.0
	plate_style.content_margin_top = 2.0
	plate_style.content_margin_right = 5.0
	plate_style.content_margin_bottom = 2.0
	plate_style.corner_radius_bottom_left = CARD_RADIUS - CARD_BORDER
	plate_style.corner_radius_bottom_right = CARD_RADIUS - CARD_BORDER
	plate.add_theme_stylebox_override("panel", plate_style)
	layout.add_child(plate)

	var title := Label.new()
	title.text = _film_display_title(film_id)
	title.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	title.max_lines_visible = 2
	title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 13)
	title.add_theme_color_override("font_color", Color(0.09, 0.23, 0.39, 1))
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	plate.add_child(title)

	var button := Button.new()
	button.custom_minimum_size = Vector2(DISLIKE_BUTTON_SIZE, DISLIKE_BUTTON_SIZE)
	button.anchor_left = 1.0
	button.anchor_top = 0.0
	button.anchor_right = 1.0
	button.anchor_bottom = 0.0
	button.offset_left = -(DISLIKE_BUTTON_SIZE + DISLIKE_BUTTON_MARGIN)
	button.offset_top = DISLIKE_BUTTON_MARGIN
	button.offset_right = -DISLIKE_BUTTON_MARGIN
	button.offset_bottom = DISLIKE_BUTTON_SIZE + DISLIKE_BUTTON_MARGIN
	button.icon = DISLIKE_TEXTURE
	button.expand_icon = true
	button.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
	button.focus_mode = Control.FOCUS_NONE
	button.disabled = not enabled
	button.mouse_default_cursor_shape = (
		Control.CURSOR_POINTING_HAND
		if enabled
		else Control.CURSOR_ARROW
	)
	button.tooltip_text = (
		Loc.t("fc_exclude_tooltip") if enabled else Loc.t("fc_wait_tooltip")
	)
	button.add_theme_stylebox_override(
		"normal",
		_make_dislike_style(
			Color(1.0, 0.93, 0.93, 1.0),
			Color(0.72, 0.16, 0.14, 0.45),
		),
	)
	button.add_theme_stylebox_override(
		"hover",
		_make_dislike_style(
			Color(1.0, 0.84, 0.84, 1.0),
			Color(0.72, 0.16, 0.14, 0.85),
		),
	)
	button.add_theme_stylebox_override(
		"pressed",
		_make_dislike_style(
			Color(0.96, 0.74, 0.74, 1.0),
			Color(0.62, 0.1, 0.1, 0.95),
		),
	)
	button.add_theme_stylebox_override(
		"disabled",
		_make_dislike_style(
			Color(0.9, 0.92, 0.95, 0.75),
			Color(0.09, 0.23, 0.39, 0.22),
		),
	)
	button.add_theme_color_override("icon_disabled_color", Color(1, 1, 1, 0.35))
	button.modulate = Color(1, 1, 1, 1.0 if enabled else 0.62)
	button.pressed.connect(_on_dislike_pressed.bind(film_id))
	layout.add_child(button)

	var border := PanelContainer.new()
	border.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var border_style := StyleBoxFlat.new()
	border_style.draw_center = false
	border_style.border_width_left = CARD_BORDER
	border_style.border_width_top = CARD_BORDER
	border_style.border_width_right = CARD_BORDER
	border_style.border_width_bottom = CARD_BORDER
	border_style.border_color = border_color
	border_style.corner_radius_top_left = CARD_RADIUS
	border_style.corner_radius_top_right = CARD_RADIUS
	border_style.corner_radius_bottom_right = CARD_RADIUS
	border_style.corner_radius_bottom_left = CARD_RADIUS
	border.add_theme_stylebox_override("panel", border_style)
	layout.add_child(border)
	border.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	return {
		"card": card,
		"card_style": card_style,
		"border_style": border_style,
		"button": button,
	}


func _make_dislike_style(bg: Color, border: Color) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = bg
	style.border_width_left = 2
	style.border_width_top = 2
	style.border_width_right = 2
	style.border_width_bottom = 2
	style.border_color = border
	style.corner_radius_top_left = 12
	style.corner_radius_top_right = 12
	style.corner_radius_bottom_right = 12
	style.corner_radius_bottom_left = 12
	style.content_margin_left = 6.0
	style.content_margin_top = 6.0
	style.content_margin_right = 6.0
	style.content_margin_bottom = 6.0
	return style


func _refresh_queue(choice: Dictionary) -> void:
	var order := _string_array(choice.get("order", []))
	var phase := str(choice.get("phase", ""))
	var turn_index := int(choice.get("turn_index", 0))
	var signature := "%s|%d|%s" % [phase, turn_index, ",".join(order)]
	if signature == _queue_signature:
		return
	_queue_signature = signature

	for child in queue_box.get_children():
		queue_box.remove_child(child)
		child.queue_free()

	var compact := order.size() > 8
	queue_box.add_theme_constant_override("separation", 6 if compact else 10)
	var chip_name_width := 48.0 if compact else 78.0
	var chip_avatar_size := 28.0 if compact else 34.0
	for index in range(order.size()):
		if index > 0:
			var arrow := Label.new()
			arrow.text = "›"
			arrow.add_theme_font_size_override("font_size", 20)
			arrow.add_theme_color_override(
				"font_color", Color(0.09, 0.23, 0.39, 0.55)
			)
			arrow.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			arrow.mouse_filter = Control.MOUSE_FILTER_IGNORE
			queue_box.add_child(arrow)

		var player_id := order[index]
		var is_current := (
			phase == FilmSelectionState.PHASE_CHOOSING
			and index == turn_index
		)
		var is_done := (
			phase == FilmSelectionState.PHASE_FINISHED
			or index < turn_index
		)
		queue_box.add_child(
			_create_queue_chip(
				player_id,
				is_current,
				is_done,
				chip_name_width,
				chip_avatar_size,
			)
		)


func _create_queue_chip(
	player_id: String,
	is_current: bool,
	is_done: bool,
	name_width: float,
	avatar_size: float,
) -> PanelContainer:
	var participant: Dictionary = _participants_by_id.get(player_id, {})
	var chip := PanelContainer.new()
	chip.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var chip_style := StyleBoxFlat.new()
	chip_style.content_margin_left = 8.0
	chip_style.content_margin_top = 4.0
	chip_style.content_margin_right = 8.0
	chip_style.content_margin_bottom = 4.0
	chip_style.corner_radius_top_left = 12
	chip_style.corner_radius_top_right = 12
	chip_style.corner_radius_bottom_right = 12
	chip_style.corner_radius_bottom_left = 12
	chip_style.border_width_left = 2
	chip_style.border_width_top = 2
	chip_style.border_width_right = 2
	chip_style.border_width_bottom = 2
	if is_current:
		chip_style.bg_color = Color(1.0, 0.95, 0.8, 1.0)
		chip_style.border_width_left = 3
		chip_style.border_width_top = 3
		chip_style.border_width_right = 3
		chip_style.border_width_bottom = 3
		chip_style.border_color = Color(0.72, 0.52, 0.08, 1.0)
		chip_style.shadow_color = Color(0.72, 0.52, 0.08, 0.32)
		chip_style.shadow_size = 4
	elif is_done:
		chip_style.bg_color = Color(1, 1, 1, 0.62)
		chip_style.border_color = Color(0.09, 0.23, 0.39, 0.28)
		chip.modulate = Color(1, 1, 1, 0.68)
	else:
		chip_style.bg_color = Color(1, 1, 1, 0.92)
		chip_style.border_color = Color(0.09, 0.23, 0.39, 0.75)
	chip.add_theme_stylebox_override("panel", chip_style)

	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 1)
	box.alignment = BoxContainer.ALIGNMENT_CENTER
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	chip.add_child(box)

	var avatar := TextureRect.new()
	avatar.custom_minimum_size = Vector2(avatar_size, avatar_size)
	avatar.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	avatar.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	avatar.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	avatar.texture = _avatar_texture(str(participant.get("avatar", "")))
	avatar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(avatar)

	var name_label := Label.new()
	name_label.text = str(participant.get("name", ""))
	name_label.custom_minimum_size = Vector2(name_width, 15)
	name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	name_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	name_label.clip_text = true
	name_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	name_label.add_theme_font_size_override("font_size", 12)
	name_label.add_theme_color_override(
		"font_color", Color(0.09, 0.23, 0.39, 1)
	)
	name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(name_label)

	var suffix := ""
	if is_current:
		suffix = Loc.t("fc_chip_current")
	elif is_done:
		suffix = Loc.t("fc_chip_done")
	var player_name := str(participant.get("name", "")).strip_edges()
	if player_name.is_empty():
		player_name = Loc.t("player_fallback")
	chip.tooltip_text = "%s%s" % [player_name, suffix]
	return chip


func _set_subtitle_my_turn(active: bool) -> void:
	if active == _subtitle_my_turn:
		if not active:
			subtitle.text = Loc.t("fc_subtitle")
		return
	_subtitle_my_turn = active
	_stop_subtitle_blink()
	if active:
		subtitle.text = Loc.t("fc_my_turn")
		_start_subtitle_blink()
	else:
		subtitle.text = Loc.t("fc_subtitle")


func _start_subtitle_blink() -> void:
	subtitle.modulate = Color(1, 1, 1, 1)
	_set_subtitle_color(SUBTITLE_MY_TURN_COLOR)
	_subtitle_blink_tween = create_tween().set_loops()
	_subtitle_blink_tween.tween_property(
		subtitle,
		"modulate:a",
		SUBTITLE_BLINK_MIN_ALPHA,
		SUBTITLE_BLINK_HALF_PERIOD,
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	_subtitle_blink_tween.parallel().tween_method(
		_set_subtitle_color,
		SUBTITLE_MY_TURN_COLOR,
		SUBTITLE_COLOR,
		SUBTITLE_BLINK_HALF_PERIOD,
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	_subtitle_blink_tween.tween_property(
		subtitle,
		"modulate:a",
		1.0,
		SUBTITLE_BLINK_HALF_PERIOD,
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	_subtitle_blink_tween.parallel().tween_method(
		_set_subtitle_color,
		SUBTITLE_COLOR,
		SUBTITLE_MY_TURN_COLOR,
		SUBTITLE_BLINK_HALF_PERIOD,
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _stop_subtitle_blink() -> void:
	if (
		_subtitle_blink_tween != null
		and _subtitle_blink_tween.is_valid()
	):
		_subtitle_blink_tween.kill()
	_subtitle_blink_tween = null
	if is_instance_valid(subtitle):
		subtitle.modulate = Color(1, 1, 1, 1)
		_set_subtitle_color(SUBTITLE_COLOR)


func _set_subtitle_color(color: Color) -> void:
	if is_instance_valid(subtitle):
		subtitle.add_theme_color_override("font_color", color)


func _update_timer() -> void:
	if _turn_deadline <= 0.0:
		timer_label.visible = false
		return
	var time_left := maxf(
		_turn_deadline - GameState.now(), 0.0
	)
	var seconds := ceili(time_left)
	timer_label.visible = true
	timer_label.text = "%02d" % seconds
	var color := (
		TIMER_WARNING_COLOR
		if seconds <= TIMER_WARNING_SECONDS
		else TIMER_COLOR
	)
	timer_label.add_theme_color_override("font_color", color)


func _on_dislike_pressed(film_id: String) -> void:
	if _leaving or _click_lock or _rules_active:
		return
	if FilmSelectionState.get_phase() != FilmSelectionState.PHASE_CHOOSING:
		return
	if FilmSelectionState.get_current_player_id() != GameState.participant_id:
		return
	if FilmSelectionState.is_turn_time_up():
		_refresh()
		return
	_click_lock = true
	var excluded: bool = await FilmSelectionState.exclude_film(film_id)
	_click_lock = false
	if not is_inside_tree() or _leaving:
		return
	if excluded:
		_refresh()


func _current_player_id(choice: Dictionary) -> String:
	if str(choice.get("phase", "")) != FilmSelectionState.PHASE_CHOOSING:
		return ""
	var order := _string_array(choice.get("order", []))
	var turn_index := int(choice.get("turn_index", 0))
	if turn_index < 0 or turn_index >= order.size():
		return ""
	return order[turn_index]


func _load_actors() -> void:
	var status := GameState.ensure_actors_catalog()
	if status == GameState.CATALOG_OPEN_FAILED:
		push_error("Не удалось открыть actors.json")
		return
	if status == GameState.CATALOG_CORRUPTED:
		push_error("actors.json повреждён")
		return
	if status == GameState.CATALOG_NO_LIST:
		return
	_actors_by_id = GameState.get_actors_by_id()


func _load_films() -> void:
	var status := GameState.ensure_films_catalog()
	if status == GameState.CATALOG_OPEN_FAILED:
		push_error("Не удалось открыть films.json")
		return
	if status == GameState.CATALOG_CORRUPTED:
		push_error("films.json повреждён")
		return
	if status == GameState.CATALOG_NO_LIST:
		return
	_films_by_id = GameState.get_films_by_id()


func _load_participants() -> void:
	_participants_by_id.clear()
	for participant in GameState.get_participants(GameState.game_code):
		var participant_key := str(participant.get("id", ""))
		if not participant_key.is_empty():
			_participants_by_id[participant_key] = participant


func _build_deck() -> void:
	var deck_ids := MatchClock.get_my_deck_ids()
	for index in range(DECK_SIZE):
		var card := ACTOR_CARD_SCENE.instantiate() as ActorCard
		deck_box.add_child(card)
		card.set_interactive(false)
		var actor_value = null
		if index < deck_ids.size():
			actor_value = _actors_by_id.get(deck_ids[index])
		if typeof(actor_value) == TYPE_DICTIONARY:
			var actor: Dictionary = actor_value
			card.setup(actor, true)
		else:
			card.setup({}, true)


func _avatar_texture(avatar: String) -> Texture2D:
	if avatar.is_empty():
		return null
	if _avatar_textures.has(avatar):
		return _avatar_textures[avatar] as Texture2D
	var texture := load("res://" + avatar) as Texture2D
	_avatar_textures[avatar] = texture
	return texture


func _film_film(film_id: String) -> Dictionary:
	var value = _films_by_id.get(film_id)
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var film: Dictionary = value
	return film


func _film_poster(film_id: String) -> Texture2D:
	var film := _film_film(film_id)
	if film.is_empty():
		return null
	var poster_path := str(film.get("poster", ""))
	if poster_path.is_empty():
		return null
	if not ResourceLoader.exists("res://" + poster_path):
		return null
	return load("res://" + poster_path) as Texture2D


func _film_display_title(film_id: String) -> String:
	var film := _film_film(film_id)
	if film.is_empty():
		return film_id
	var title := Loc.film_title(film)
	if title.is_empty():
		return film_id
	return title


func _string_array(value) -> Array[String]:
	var result: Array[String] = []
	if typeof(value) != TYPE_ARRAY:
		return result
	var items: Array = value
	for item in items:
		if item == null:
			continue
		var text := str(item)
		if not text.is_empty():
			result.append(text)
	return result


func _open_scene(scene_path: String) -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(scene_path)

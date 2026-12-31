extends Control

const Loc = preload("res://scripts/localization.gd")

const CARD_SCENE = preload("res://scenes/components/actor_card.tscn")
const ACTORS_PATH = "res://actors.json"
const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const LOBBY_SCENE := "res://scenes/lobby.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const DECK_SIZE = 7
const FEMALE_ONLY_STEP = 6
const PINK_BACKGROUND_TIME := 0.35
const FINISH_HOLD_TIME := 0.9
const RANDOM_FINISH_HOLD_TIME := 1.3
const RANDOM_REVEAL_DELAY := 0.22
const TIMER_WARNING_SECONDS := 5.0
const TIMER_COLOR := Color(0.07, 0.2, 0.34, 1)
const TIMER_WARNING_COLOR := Color(0.72, 0.16, 0.14, 1)
const POLL_INTERVAL := 0.15

const CHOICE_FOCUS_TIME := 0.12
const CHOICE_FLIGHT_TIME := 0.34
const CHOICE_FLIGHT_ARC := 110.0
const CHOICE_FRAME_SIZE := Vector2(150.0, 166.0)
const CHOICE_TRAIL_COUNT := 3
const CHOICE_TRAIL_STEP := 0.065
const NEW_CARD_TIME := 0.20
const NEW_CARD_STAGGER := 0.045
const DECK_FILL_TIME := 0.18
const DECK_FILL_STAGGER := 0.07

var _deck_size := DECK_SIZE
var _manual_picks := DECK_SIZE
var _random_picks := 0
var _pool: Array[Dictionary] = []
var _actors_by_id: Dictionary = {}
var _deck: Array[Dictionary] = []
var _deck_ids: Dictionary = {}
var _deck_slots: Array[ActorCard] = []
var _choices: Array[Dictionary] = []
var _selection_locked := false
var _transition_started := false
var _rules_active := false
var _poll_elapsed := 0.0
var _time_left := 0.0
var _last_signature := "__uninitialized__"
var _choice_animation_active := false
var _slot_pulse_tween: Tween
var _subtitle_pulse_tween: Tween
var _pink_material: ShaderMaterial
var _pink_mix := 0.0
var _pink_active := false
var _pink_initialized := false
var _pink_tween: Tween

@onready var background: TextureRect = $BackgroundLayer/Background
@onready var choices_box: HBoxContainer = $ChoicesCenter/Choices
@onready var choices_center: Control = $ChoicesCenter
@onready var deck_box: HBoxContainer = $DeckArea/DeckSlots
@onready var deck_area: Control = $DeckArea
@onready var subtitle: Label = $SubtitleCenter/SubtitlePlate/Subtitle
@onready var subtitle_center: Control = $SubtitleCenter
@onready var timer_label: Label = $TimerLabel
@onready var fx_layer: Control = $FXLayer


func _ready() -> void:
	timer_label.visible = false
	_pink_material = background.material as ShaderMaterial
	if GameState.game_code.is_empty():
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	if GameState.role == GameState.ROLE_GUEST:
		_open_scene(WAITING_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	var match_round := GameState.get_current_round(GameState.game_code)
	_deck_size = GameState.get_round_deck_size(match_round)
	_manual_picks = GameState.get_round_manual_picks(match_round)
	_random_picks = GameState.get_round_random_picks(match_round)
	if not _load_actors():
		return

	_create_deck_slots()
	var has_state := not MatchClock.get_draft_state().is_empty()
	var rules_stage := "draft"
	if match_round == 2:
		rules_stage = "draft_r2"
	elif match_round >= 3:
		rules_stage = "draft_r3"
	if not has_state and not GameState.has_rules_shown(rules_stage):
		await _show_rules(rules_stage)
		return
	await _begin_draft(not has_state)


func _process(delta: float) -> void:
	if _transition_started or _rules_active:
		return

	_time_left = maxf(_time_left - delta, 0.0)
	_update_timer_label()
	if _choice_animation_active:
		return
	_poll_elapsed += delta
	if _poll_elapsed < POLL_INTERVAL:
		return
	_poll_elapsed = 0.0
	_sync_state(false)


func _show_rules(stage: String) -> void:
	_rules_active = true
	_set_stage_visible(false)
	await GameState.mark_rules_shown(stage)
	if not is_inside_tree() or _transition_started:
		return
	RulesOverlay.play(stage)
	await RulesOverlay.finished
	if not is_inside_tree() or _transition_started:
		return
	_rules_active = false
	_set_stage_visible(true)
	await _begin_draft(true)


func _begin_draft(animate_choices: bool) -> void:
	var started: bool = await MatchClock.begin_draft()
	if not is_inside_tree() or _transition_started:
		return
	if not started:
		_show_error(Loc.t("draft_start_failed"))
		return
	_sync_state(true, animate_choices)


func _set_stage_visible(value: bool) -> void:
	subtitle_center.visible = value
	choices_center.visible = value
	deck_area.visible = value


func _load_actors() -> bool:
	var status := GameState.ensure_actors_catalog()
	if status == GameState.CATALOG_OPEN_FAILED:
		_show_error(Loc.t("draft_actors_open_failed"))
		return false
	if status == GameState.CATALOG_CORRUPTED:
		_show_error(Loc.t("draft_actors_corrupted"))
		return false
	if status == GameState.CATALOG_NO_LIST:
		_show_error(Loc.t("draft_actors_no_list"))
		return false

	_pool = GameState.get_actor_pool()
	_actors_by_id = GameState.get_actors_by_id()

	if _pool.size() < _deck_size:
		_show_error(Loc.t("draft_actors_min", [_deck_size]))
		return false

	print("Draft: доступно актёров — %d" % _pool.size())
	return true


func _create_deck_slots() -> void:
	for i in range(_deck_size):
		var slot := CARD_SCENE.instantiate() as ActorCard
		deck_box.add_child(slot)
		slot.set_interactive(false)
		slot.setup({}, true)
		_deck_slots.append(slot)


func _sync_state(force: bool, animate_choices: bool = false) -> void:
	var state := MatchClock.get_draft_state()
	if state.is_empty():
		return

	_time_left = maxf(
		float(state.get("deadline", 0.0))
		- GameState.now(),
		0.0,
	)
	var deck_ids := _state_ids(state.get("deck", []))
	var choice_ids := _state_ids(state.get("choices", []))
	var done: bool = state.get("done") == true
	var signature := "%s|%s|%s" % [
		_ids_signature(deck_ids),
		_ids_signature(choice_ids),
		str(done),
	]
	if not force and signature == _last_signature:
		return
	_last_signature = signature

	_set_pink_background(
		_manual_picks >= FEMALE_ONLY_STEP
		and not done
		and deck_ids.size() == FEMALE_ONLY_STEP - 1,
		_pink_initialized,
	)
	_pink_initialized = true

	var previous_deck_count := _deck.size()
	_rebuild_deck(deck_ids)
	var animate_growth := (
		not force
		and _deck.size() > previous_deck_count
		and not _choice_animation_active
	)
	if animate_growth:
		_animate_deck_growth(previous_deck_count)
		_pulse_subtitle()
	if done:
		if animate_choices and previous_deck_count < _deck.size() - 1:
			# The picked card lands first; the random actors follow.
			_start_random_reveal(previous_deck_count + 1)
		_show_done()
		_finish()
		return

	_render_choices(choice_ids, animate_choices or animate_growth)
	_update_subtitle_prompt()
	timer_label.visible = true


func _rebuild_deck(deck_ids: Array[String]) -> void:
	_deck.clear()
	_deck_ids.clear()
	for actor_id in deck_ids:
		var actor := _find_actor(actor_id)
		if actor.is_empty():
			continue
		_deck.append(actor)
		_deck_ids[actor_id] = true
	_refresh_deck()


func _refresh_deck() -> void:
	for i in range(_deck_slots.size()):
		var slot := _deck_slots[i]
		if i < _deck.size():
			slot.setup(_deck[i], true)
		else:
			slot.setup({}, true)


func _update_subtitle_prompt() -> void:
	subtitle.text = Loc.t(
		"draft_prompt",
		[mini(_deck.size(), _manual_picks), _manual_picks],
	)


func _set_pink_background(active: bool, animate: bool = true) -> void:
	if _pink_material == null or active == _pink_active:
		return
	_pink_active = active
	var target := 1.0 if active else 0.0
	if _pink_tween != null and _pink_tween.is_valid():
		_pink_tween.kill()
	_pink_tween = null
	if not animate:
		_apply_pink_mix(target)
		return
	_pink_tween = create_tween()
	_pink_tween.tween_method(
		_apply_pink_mix, _pink_mix, target, PINK_BACKGROUND_TIME
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _apply_pink_mix(value: float) -> void:
	_pink_mix = value
	if _pink_material != null:
		_pink_material.set_shader_parameter("pink_mix", value)


func _render_choices(choice_ids: Array[String], animate: bool = false) -> void:
	_clear_choices()
	_choices.clear()
	var cards: Array[ActorCard] = []
	for actor_id in choice_ids:
		var actor := _find_actor(actor_id)
		if actor.is_empty():
			continue
		_choices.append(actor)
		var card := CARD_SCENE.instantiate() as ActorCard
		choices_box.add_child(card)
		card.set_interactive(true)
		card.setup(actor, false, true)
		if animate:
			card.modulate = Color(1, 1, 1, 0)
		card.card_pressed.connect(_on_actor_chosen.bind(card))
		cards.append(card)
	if animate and not cards.is_empty():
		_animate_choice_cards_in(cards)


func _on_actor_chosen(actor: Dictionary, card: ActorCard) -> void:
	if _selection_locked or _transition_started or _choice_animation_active:
		return

	var actor_id := str(actor.get("id", ""))
	if actor_id.is_empty():
		return
	if _time_left <= 0.0:
		return

	_selection_locked = true
	var picked: bool = await MatchClock.pick_draft_actor(actor_id)
	if not is_inside_tree() or _transition_started:
		return
	if not picked:
		_selection_locked = false
		_sync_state(true)
		return

	var target_index := _deck.size()
	if (
		not is_instance_valid(card)
		or target_index < 0
		or target_index >= _deck_size
	):
		_selection_locked = false
		_sync_state(true, true)
		return

	_choice_animation_active = true
	_disable_choice_cards()
	subtitle.text = Loc.t("draft_selected", [_display_name(actor)])

	var landed: bool = await _animate_choice_pick(actor, card, target_index)
	_choice_animation_active = false
	if _transition_started:
		return
	if not landed:
		_selection_locked = false
		_sync_state(true, true)
		return

	await get_tree().create_timer(
		NEW_CARD_TIME + NEW_CARD_STAGGER * 2.0 + 0.03
	).timeout
	if not _transition_started:
		_selection_locked = false


func _animate_choice_pick(
	actor: Dictionary, card: ActorCard, target_index: int
) -> bool:
	var focus := _play_choice_focus(card)
	await focus.finished
	if _transition_started or not is_instance_valid(card):
		return false
	await _animate_choice_flight(actor, card, target_index)
	return true


func _play_choice_focus(card: ActorCard) -> Tween:
	var tween := create_tween()
	tween.set_parallel(true)
	card.pivot_offset = card.size * 0.5
	tween.tween_property(
		card, "scale", Vector2(1.03, 1.03), CHOICE_FOCUS_TIME
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)

	for child in choices_box.get_children():
		if child == card or not (child is ActorCard):
			continue
		var other := child as ActorCard
		other.pivot_offset = other.size * 0.5
		tween.tween_property(
			other, "modulate:a", 0.45, CHOICE_FOCUS_TIME
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		tween.tween_property(
			other, "scale", Vector2(0.96, 0.96), CHOICE_FOCUS_TIME
		).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)

	_flash_choice_border(card)
	return tween


func _flash_choice_border(card: ActorCard) -> void:
	var style := card.get_theme_stylebox("panel")
	if not (style is StyleBoxFlat):
		return
	var flash_style := (style as StyleBoxFlat).duplicate() as StyleBoxFlat
	var base_color := flash_style.border_color
	card.add_theme_stylebox_override("panel", flash_style)
	var flash := create_tween()
	flash.tween_property(flash_style, "border_color", Color(1, 1, 1, 1), 0.06)
	flash.tween_property(flash_style, "border_color", base_color, 0.12)


func _disable_choice_cards() -> void:
	for child in choices_box.get_children():
		if child is ActorCard:
			(child as ActorCard).set_interactive(false)


func _animate_choice_flight(
	actor: Dictionary, card: ActorCard, target_index: int
) -> void:
	if target_index < 0 or target_index >= _deck_slots.size():
		return

	var slot := _deck_slots[target_index]
	var highlight := _create_slot_highlight(slot)
	_start_slot_pulse(highlight)

	var start_center := _fx_local(card.photo.get_global_rect().get_center())
	var end_center := _fx_local(slot.get_global_rect().get_center())
	var control := (
		(start_center + end_center) * 0.5 + Vector2(0.0, -CHOICE_FLIGHT_ARC)
	)

	var trails: Array[ActorCard] = []
	for _index in range(CHOICE_TRAIL_COUNT):
		var trail := _create_flight_frame(actor, true)
		trail.z_index = 1
		trails.append(trail)

	var frame := _create_flight_frame(actor, false)
	frame.z_index = 3
	frame.position = start_center - CHOICE_FRAME_SIZE * 0.5
	frame.pivot_offset = CHOICE_FRAME_SIZE * 0.5
	frame.scale = Vector2(1.18, 1.18)
	frame.rotation = deg_to_rad(-5.0)

	var fade := create_tween()
	fade.tween_property(card, "modulate:a", 0.35, 0.20)

	var flight := create_tween()
	flight.tween_method(
		_update_flight.bind(frame, trails, start_center, control, end_center),
		0.0,
		1.0,
		CHOICE_FLIGHT_TIME,
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	await flight.finished

	if _transition_started:
		_cleanup_flight(frame, trails, highlight)
		return

	_sync_state(true, true)
	_animate_landing_frame(frame, trails, highlight)


func _update_flight(
	t: float,
	frame: ActorCard,
	trails: Array[ActorCard],
	start: Vector2,
	control: Vector2,
	end: Vector2,
) -> void:
	if not is_instance_valid(frame):
		return

	var position := _quadratic_point(start, control, end, t)
	frame.position = position - CHOICE_FRAME_SIZE * 0.5
	var align := clampf(t / 0.8, 0.0, 1.0)
	frame.rotation = deg_to_rad(lerpf(-5.0, 0.0, align))
	var frame_scale := lerpf(1.18, 1.0, _smooth(t))
	frame.scale = Vector2(frame_scale, frame_scale)

	for index in range(trails.size()):
		var trail := trails[index]
		if not is_instance_valid(trail):
			continue
		var lag := CHOICE_TRAIL_STEP * float(index + 1)
		var trail_t := clampf(t - lag, 0.0, 1.0)
		var trail_position := _quadratic_point(start, control, end, trail_t)
		trail.position = trail_position - CHOICE_FRAME_SIZE * 0.5
		var trail_align := clampf(trail_t / 0.8, 0.0, 1.0)
		trail.rotation = deg_to_rad(lerpf(-5.0, 0.0, trail_align))
		trail.scale = Vector2(frame_scale, frame_scale)
		var alpha := (0.30 - 0.06 * float(index)) * (1.0 - t * 0.55)
		trail.modulate = Color(1, 1, 1, alpha)
		trail.visible = t > lag


func _create_flight_frame(actor: Dictionary, ghost: bool) -> ActorCard:
	var frame := CARD_SCENE.instantiate() as ActorCard
	fx_layer.add_child(frame)
	frame.set_interactive(false)
	frame.setup(actor, true)
	frame.custom_minimum_size = CHOICE_FRAME_SIZE
	frame.size = CHOICE_FRAME_SIZE
	frame.pivot_offset = CHOICE_FRAME_SIZE * 0.5
	frame.mouse_filter = Control.MOUSE_FILTER_IGNORE

	var style := StyleBoxFlat.new()
	style.content_margin_left = 8.0
	style.content_margin_top = 8.0
	style.content_margin_right = 8.0
	style.content_margin_bottom = 8.0
	style.bg_color = Color(0.07, 0.2, 0.34, 0.98)
	style.border_width_left = 4
	style.border_width_top = 4
	style.border_width_right = 4
	style.border_width_bottom = 4
	style.border_color = Color(1, 1, 1, 1)
	style.corner_radius_top_left = 12
	style.corner_radius_top_right = 12
	style.corner_radius_bottom_right = 12
	style.corner_radius_bottom_left = 12
	style.shadow_color = Color(0.02, 0.06, 0.12, 0.35)
	style.shadow_size = 8
	style.shadow_offset = Vector2(0, 4)
	frame.add_theme_stylebox_override("panel", style)
	frame.name_label.add_theme_color_override("font_color", Color(1, 1, 1, 1))
	if ghost:
		frame.modulate = Color(1, 1, 1, 0)
	return frame


func _create_slot_highlight(slot: ActorCard) -> Panel:
	var highlight := Panel.new()
	highlight.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var style := StyleBoxFlat.new()
	style.bg_color = Color(1, 1, 1, 0)
	style.border_width_left = 3
	style.border_width_top = 3
	style.border_width_right = 3
	style.border_width_bottom = 3
	style.border_color = Color(1, 1, 1, 1)
	style.corner_radius_top_left = 14
	style.corner_radius_top_right = 14
	style.corner_radius_bottom_right = 14
	style.corner_radius_bottom_left = 14
	style.shadow_color = Color(1, 1, 1, 0.5)
	style.shadow_size = 6
	highlight.add_theme_stylebox_override("panel", style)
	fx_layer.add_child(highlight)

	# Compute from the slot's center and unscaled size so a temporary pop
	# transform on the slot does not shrink the highlight frame.
	var center := slot.get_global_rect().get_center()
	var top_left := _fx_local(center - slot.size * 0.5)
	highlight.position = top_left - Vector2(2, 2)
	highlight.size = slot.size + Vector2(4, 4)
	highlight.pivot_offset = highlight.size * 0.5
	highlight.modulate = Color(1, 1, 1, 0)
	return highlight


func _start_slot_pulse(highlight: Panel) -> void:
	if _slot_pulse_tween != null and _slot_pulse_tween.is_valid():
		_slot_pulse_tween.kill()
	highlight.modulate = Color(1, 1, 1, 0)
	_slot_pulse_tween = create_tween().set_loops()
	_slot_pulse_tween.tween_property(
		highlight, "modulate:a", 0.9, 0.22
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	_slot_pulse_tween.tween_property(
		highlight, "modulate:a", 0.3, 0.22
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _animate_landing_frame(
	frame: ActorCard, trails: Array[ActorCard], highlight: Panel
) -> void:
	for trail in trails:
		if not is_instance_valid(trail):
			continue
		var trail_tween := create_tween()
		trail_tween.tween_property(trail, "modulate:a", 0.0, 0.10)
		trail_tween.tween_callback(trail.queue_free)

	if is_instance_valid(frame):
		# Pivot near the name label so the pop keeps the flying frame's text
		# aligned with the slot's label while the frame fades over it.
		frame.pivot_offset = Vector2(
			CHOICE_FRAME_SIZE.x * 0.5, CHOICE_FRAME_SIZE.y * 0.8
		)
		var pop := create_tween()
		pop.tween_property(
			frame, "scale", Vector2(1.15, 1.15), 0.07
		).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
		pop.tween_property(
			frame, "scale", Vector2.ONE, 0.14
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

		var fade := create_tween()
		fade.tween_interval(0.08)
		fade.tween_property(frame, "modulate:a", 0.0, 0.15)
		fade.tween_callback(frame.queue_free)

	_pulse_subtitle()

	if _slot_pulse_tween != null and _slot_pulse_tween.is_valid():
		_slot_pulse_tween.kill()
	_slot_pulse_tween = null

	if is_instance_valid(highlight):
		highlight.modulate = Color(1, 1, 1, 1)
		var flash := create_tween()
		flash.tween_property(highlight, "modulate:a", 0.0, 0.22)
		flash.parallel().tween_property(
			highlight, "scale", Vector2(1.04, 1.04), 0.22
		)
		flash.tween_callback(highlight.queue_free)


func _cleanup_flight(
	frame: ActorCard, trails: Array[ActorCard], highlight: Panel
) -> void:
	if _slot_pulse_tween != null and _slot_pulse_tween.is_valid():
		_slot_pulse_tween.kill()
	_slot_pulse_tween = null
	for trail in trails:
		if is_instance_valid(trail):
			trail.queue_free()
	if is_instance_valid(frame):
		frame.queue_free()
	if is_instance_valid(highlight):
		highlight.queue_free()


func _animate_choice_cards_in(cards: Array[ActorCard]) -> void:
	await get_tree().process_frame
	for index in range(cards.size()):
		var card := cards[index]
		if not is_instance_valid(card) or card.get_parent() != choices_box:
			continue
		card.pivot_offset = card.size * 0.5
		card.scale = Vector2(0.94, 0.94)
		var home_y := card.position.y
		card.position.y = home_y + 10.0
		var delay := NEW_CARD_STAGGER * float(index)
		var tween := create_tween()
		tween.set_parallel(true)
		tween.tween_property(
			card, "modulate:a", 1.0, NEW_CARD_TIME
		).set_delay(delay).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		tween.tween_property(
			card, "scale", Vector2.ONE, NEW_CARD_TIME
		).set_delay(delay).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
		tween.tween_property(
			card, "position:y", home_y, NEW_CARD_TIME
		).set_delay(delay).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)


func _animate_deck_growth(start_index: int) -> void:
	var slots: Array[ActorCard] = []
	for index in range(maxi(start_index, 0), _deck.size()):
		if index < _deck_slots.size():
			slots.append(_deck_slots[index])
	if slots.is_empty():
		return
	for slot in slots:
		slot.modulate = Color(1, 1, 1, 0)
	_animate_deck_growth_async(slots)


func _start_random_reveal(start_index: int) -> void:
	var slots: Array[ActorCard] = []
	for index in range(maxi(start_index, 0), _deck.size()):
		if index < _deck_slots.size():
			slots.append(_deck_slots[index])
	if slots.is_empty():
		return
	for slot in slots:
		slot.modulate = Color(1, 1, 1, 0)
	_animate_deck_growth_async(slots, RANDOM_REVEAL_DELAY)


func _animate_deck_growth_async(
	slots: Array[ActorCard], initial_delay: float = 0.0
) -> void:
	await get_tree().process_frame
	if initial_delay > 0.0:
		await get_tree().create_timer(initial_delay).timeout
	if not is_inside_tree():
		return
	for index in range(slots.size()):
		var slot := slots[index]
		if not is_instance_valid(slot):
			continue
		var highlight := _create_slot_highlight(slot)
		slot.pivot_offset = slot.size * 0.5
		slot.scale = Vector2(0.88, 0.88)
		var delay := DECK_FILL_STAGGER * float(index)
		var tween := create_tween()
		tween.set_parallel(true)
		tween.tween_property(
			slot, "modulate:a", 1.0, DECK_FILL_TIME
		).set_delay(delay).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		tween.tween_property(
			slot, "scale", Vector2.ONE, DECK_FILL_TIME
		).set_delay(delay).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)

		highlight.modulate = Color(1, 1, 1, 0.9)
		var flash := create_tween()
		flash.tween_interval(delay)
		flash.tween_property(highlight, "modulate:a", 0.0, DECK_FILL_TIME + 0.1)
		flash.tween_callback(highlight.queue_free)


func _pulse_subtitle() -> void:
	await get_tree().process_frame
	if not is_instance_valid(subtitle):
		return
	if (
		_subtitle_pulse_tween != null
		and _subtitle_pulse_tween.is_valid()
	):
		_subtitle_pulse_tween.kill()
	subtitle.scale = Vector2.ONE
	subtitle.pivot_offset = subtitle.size * 0.5
	subtitle.scale = Vector2(1.12, 1.12)
	_subtitle_pulse_tween = create_tween()
	_subtitle_pulse_tween.tween_property(
		subtitle, "scale", Vector2.ONE, 0.20
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)


func _quadratic_point(
	start: Vector2, control: Vector2, end: Vector2, t: float
) -> Vector2:
	var inverse := 1.0 - t
	return (
		start * inverse * inverse
		+ control * 2.0 * inverse * t
		+ end * t * t
	)


func _smooth(t: float) -> float:
	return t * t * (3.0 - 2.0 * t)


func _fx_local(global_point: Vector2) -> Vector2:
	return fx_layer.get_global_transform().affine_inverse() * global_point


func _show_done() -> void:
	_clear_choices()
	_choices.clear()
	_stop_timer()
	subtitle.text = Loc.t(
		"draft_team_complete", [_deck_size, _deck_size]
	)


func _finish() -> void:
	if _transition_started:
		return
	_transition_started = true
	_stop_timer()
	_clear_choices()

	GameState.deck = _deck.duplicate()
	if not GameState.mark_drafted():
		push_error("Не удалось отметить готовность игрока")

	var hold := FINISH_HOLD_TIME
	if _random_picks > 0:
		hold = RANDOM_FINISH_HOLD_TIME
	await get_tree().create_timer(hold).timeout
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	_open_scene(WAITING_SCENE)


func _stop_timer() -> void:
	timer_label.visible = false


func _update_timer_label() -> void:
	var seconds := ceili(_time_left)
	timer_label.visible = true
	timer_label.text = "%02d" % seconds
	var color := (
		TIMER_WARNING_COLOR if seconds <= TIMER_WARNING_SECONDS else TIMER_COLOR
	)
	timer_label.add_theme_color_override("font_color", color)


func _clear_choices() -> void:
	for child in choices_box.get_children():
		choices_box.remove_child(child)
		child.queue_free()


func _find_actor(actor_id: String) -> Dictionary:
	var value = _actors_by_id.get(actor_id)
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var actor: Dictionary = value
	return actor


func _state_ids(value) -> Array[String]:
	var result: Array[String] = []
	if typeof(value) != TYPE_ARRAY:
		return result
	var items: Array = value
	for item in items:
		if item == null:
			continue
		var actor_id := str(item)
		if not actor_id.is_empty():
			result.append(actor_id)
	return result


func _ids_signature(ids: Array[String]) -> String:
	var signature := ""
	for actor_id in ids:
		signature += actor_id + ","
	return signature


func _display_name(actor: Dictionary) -> String:
	return Loc.actor_name(actor)


func _show_error(message: String) -> void:
	push_error(message)
	subtitle.text = message
	subtitle.add_theme_color_override("font_color", Color(0.65, 0.1, 0.1))


func _open_scene(scene_path: String) -> void:
	_transition_started = true
	set_process(false)
	SceneTransition.change_scene(scene_path)

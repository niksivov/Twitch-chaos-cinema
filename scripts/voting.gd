extends Control

const Loc = preload("res://scripts/localization.gd")

const ACTORS_PATH = "res://actors.json"
const FILMS_PATH = "res://films.json"
const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const LOBBY_SCENE := "res://scenes/lobby.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const RESULTS_SCENE := "res://scenes/results.tscn"
const CAST_COUNT = 3
const REFRESH_INTERVAL := 0.5
const TIMER_WARNING_SECONDS := 5.0
const TIMER_COLOR := Color(0.07, 0.2, 0.34, 1)
const TIMER_WARNING_COLOR := Color(0.72, 0.16, 0.14, 1)
const RESULTS_STAGGER := 0.05
const RESULTS_TRANSFORM_DELAY := 0.85
const RESULTS_EXIT_TIME := 0.30
const RESULTS_END_POLL := 0.05
const RESULT_COUNT_COLOR := Color(0.09, 0.23, 0.39, 1.0)
const RESULT_POINTS_COLOR := Color(0.61, 0.41, 0.04, 1.0)

var _actors_by_id: Dictionary = {}
var _actors_by_name: Dictionary = {}
var _films_by_id: Dictionary = {}
var _participant_names: Dictionary = {}
var _participant_avatars: Dictionary = {}
var _current_index := -1
var _current_phase := ""
var _vote_deadline := 0.0
var _refresh_elapsed := REFRESH_INTERVAL
var _leaving := false
var _rules_active := false
var _result_tweens: Array[Tween] = []
var _result_vote_targets: Array[int] = [0, 0]
var _result_points_targets: Array[int] = [0, 0]
var _result_name_home: Array[Vector2] = [Vector2.ZERO, Vector2.ZERO]
var _result_like_home: Array[Vector2] = [Vector2.ZERO, Vector2.ZERO]
var _result_home_ready: Array[bool] = [false, false]
var _results_generation := 0
var _results_deadline := 0.0
var _results_exit_started := false
var _vote_button_tweens: Array[Tween] = []
var _vote_commit_locked := false

@onready var poster: TextureRect = $Board/PosterHolder/PosterFrame/Poster
@onready var film_title: Label = $Board/PosterHolder/FilmTitle
@onready var film_cards: Array[ActorSlot] = [
	$Board/FilmColumn/Film1 as ActorSlot,
	$Board/FilmColumn/Film2 as ActorSlot,
	$Board/FilmColumn/Film3 as ActorSlot,
]
@onready var player_one_cards: Array[ActorSlot] = [
	$Board/PlayerOne/Pick1 as ActorSlot,
	$Board/PlayerOne/Pick2 as ActorSlot,
	$Board/PlayerOne/Pick3 as ActorSlot,
]
@onready var player_two_cards: Array[ActorSlot] = [
	$Board/PlayerTwo/Pick1 as ActorSlot,
	$Board/PlayerTwo/Pick2 as ActorSlot,
	$Board/PlayerTwo/Pick3 as ActorSlot,
]
@onready var vote_button_one: Button = $Board/PlayerOne/VoteButton
@onready var vote_button_two: Button = $Board/PlayerTwo/VoteButton
@onready var status_label: Label = $StatusCenter/StatusPlate/StatusLabel
@onready var timer_label: Label = $TimerLabel
@onready var result_popups: Array[PanelContainer] = [
	$Board/PlayerOne/ResultPopup as PanelContainer,
	$Board/PlayerTwo/ResultPopup as PanelContainer,
]
@onready var result_names: Array[Label] = [
	$Board/PlayerOne/ResultPopup/Content/PlayerName as Label,
	$Board/PlayerTwo/ResultPopup/Content/PlayerName as Label,
]
@onready var result_avatars: Array[TextureRect] = [
	$Board/PlayerOne/ResultPopup/Content/Avatar as TextureRect,
	$Board/PlayerTwo/ResultPopup/Content/Avatar as TextureRect,
]
@onready var result_counts: Array[Label] = [
	$Board/PlayerOne/ResultPopup/Content/VoteCount as Label,
	$Board/PlayerTwo/ResultPopup/Content/VoteCount as Label,
]
@onready var result_likes: Array[TextureRect] = [
	$Board/PlayerOne/ResultPopup/Content/IconSlot/LikeIcon as TextureRect,
	$Board/PlayerTwo/ResultPopup/Content/IconSlot/LikeIcon as TextureRect,
]
@onready var result_tokens: Array[Control] = [
	$Board/PlayerOne/ResultPopup/Content/IconSlot/PointsToken as Control,
	$Board/PlayerTwo/ResultPopup/Content/IconSlot/PointsToken as Control,
]


func _ready() -> void:
	if GameState.game_code.is_empty():
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.game_exists(GameState.game_code):
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	if not VotingState.has_voting():
		_open_scene(WAITING_SCENE)
		return
	if VotingState.get_voting_phase() == VotingState.VOTING_PHASE_FINISHED:
		_open_scene(RESULTS_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	_load_actors()
	_load_films()
	_load_participants()
	vote_button_one.pressed.connect(_on_vote_pressed.bind(0))
	vote_button_two.pressed.connect(_on_vote_pressed.bind(1))
	vote_button_one.button_down.connect(_on_vote_button_down.bind(0))
	vote_button_two.button_down.connect(_on_vote_button_down.bind(1))
	vote_button_one.button_up.connect(_on_vote_button_up.bind(0))
	vote_button_two.button_up.connect(_on_vote_button_up.bind(1))
	_refresh(true)
	await _maybe_show_rules()


func _maybe_show_rules() -> void:
	if _leaving or _rules_active:
		return
	if VotingState.get_voting_phase() != VotingState.VOTING_PHASE_VOTING:
		return
	var is_guest := GameState.role == GameState.ROLE_GUEST
	var match_round := GameState.get_current_round(GameState.game_code)
	var rules_key := "voting_guest" if is_guest else "voting"
	if match_round == 2:
		rules_key = "voting_guest_r2" if is_guest else "voting_r2"
	elif match_round >= 3:
		rules_key = "voting_guest_r3" if is_guest else "voting_r3"
	if GameState.has_rules_shown(rules_key):
		return
	await _show_rules(rules_key, rules_key)


func _show_rules(stage: String, rules_key: String) -> void:
	_rules_active = true
	timer_label.visible = false
	await GameState.mark_rules_shown(rules_key)
	await VotingState.pause_vote_for_rules()
	if not is_inside_tree() or _leaving:
		return
	RulesOverlay.play(stage)
	await RulesOverlay.finished
	if not is_inside_tree() or _leaving:
		return
	_rules_active = false
	await VotingState.anchor_vote_after_rules()
	if not is_inside_tree() or _leaving:
		return
	_refresh(true)
	if (
		not _leaving
		and _current_phase == VotingState.VOTING_PHASE_VOTING
	):
		_update_vote_timer()


func _process(delta: float) -> void:
	if _leaving or _rules_active:
		return

	_update_vote_timer()
	_update_results_exit()

	_refresh_elapsed += delta
	if _refresh_elapsed >= _refresh_interval():
		_refresh_elapsed = 0.0
		_refresh(false)


func _refresh_interval() -> float:
	if (
		_current_phase == VotingState.VOTING_PHASE_RESULTS
		and _results_exit_started
		and _results_deadline > 0.0
		and GameState.now() >= _results_deadline
	):
		return RESULTS_END_POLL
	return REFRESH_INTERVAL


func _update_vote_timer() -> void:
	if _current_phase != VotingState.VOTING_PHASE_VOTING or _vote_deadline <= 0.0:
		timer_label.visible = false
		return

	timer_label.visible = true
	var time_left := maxf(
		_vote_deadline - GameState.now(),
		0.0,
	)
	var seconds := ceili(time_left)
	timer_label.text = "%02d" % seconds
	var color := (
		TIMER_WARNING_COLOR if seconds <= TIMER_WARNING_SECONDS else TIMER_COLOR
	)
	timer_label.add_theme_color_override("font_color", color)


func _refresh(force: bool) -> void:
	if not GameState.game_exists(GameState.game_code):
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	if not VotingState.has_voting():
		_open_scene(WAITING_SCENE)
		return

	var phase := VotingState.get_voting_phase()
	var index := VotingState.get_voting_index()

	var index_changed := index != _current_index
	var phase_changed := phase != _current_phase
	if not force and not index_changed and not phase_changed:
		return

	_current_index = index
	_current_phase = phase
	_vote_deadline = 0.0
	if phase == VotingState.VOTING_PHASE_VOTING:
		_vote_deadline = VotingState.get_vote_deadline()

	if phase == VotingState.VOTING_PHASE_FINISHED:
		_open_scene(RESULTS_SCENE)
		return

	var item := VotingState.get_voting_item(index)
	if item.is_empty():
		_open_scene(RESULTS_SCENE)
		return

	if force or index_changed:
		_show_item(item, index)

	if phase == VotingState.VOTING_PHASE_RESULTS:
		_show_results(index)
	else:
		_hide_results()
		_show_voting_state(index)


func _show_item(item: Dictionary, index: int) -> void:
	_hide_results()
	_vote_commit_locked = false
	_reset_vote_button_visuals()

	var entry_one := _entry_data(item, 0)
	var entry_two := _entry_data(item, 1)
	var film_id := str(item.get("film", ""))

	_show_film(film_id)
	var characters := _film_characters(film_id)
	_fill_lineup(player_one_cards, _entry_actors(entry_one), characters)
	_fill_lineup(player_two_cards, _entry_actors(entry_two), characters)


func _show_voting_state(index: int) -> void:
	status_label.visible = true
	if VotingState.get_voting_phase() != VotingState.VOTING_PHASE_VOTING:
		status_label.text = Loc.t("status_waiting")
		_hide_vote_buttons()
		return

	var voter_ids := VotingState.get_voting_voter_ids(index)
	if not voter_ids.has(GameState.participant_id):
		status_label.text = Loc.t("status_waiting")
		_hide_vote_buttons()
		return

	if VotingState.has_voted(index):
		status_label.text = Loc.t("status_waiting")
		_hide_vote_buttons()
		return

	if VotingState.is_vote_time_up():
		status_label.text = Loc.t("status_waiting")
		_hide_vote_buttons()
		return

	vote_button_one.visible = true
	vote_button_two.visible = true
	status_label.text = Loc.t("voting_can_vote")


func _show_results(index: int) -> void:
	_hide_vote_buttons()
	timer_label.visible = false
	status_label.visible = true
	status_label.text = Loc.t("status_waiting")
	_hide_lineups()
	_stop_results_animation()

	var item := VotingState.get_voting_item(index)
	var entry_one := _entry_data(item, 0)
	var entry_two := _entry_data(item, 1)
	var player_one := str(entry_one.get("player", ""))
	var player_two := str(entry_two.get("player", ""))

	var result := VotingState.get_voting_result(index)
	var counts := _result_counts(result)
	_result_vote_targets[0] = counts[0]
	_result_vote_targets[1] = counts[1]
	var item_points := VotingState.get_voting_item_points(index)
	_result_points_targets[0] = item_points[0]
	_result_points_targets[1] = item_points[1]

	_fill_result_popup(0, player_one, counts[0])
	_fill_result_popup(1, player_two, counts[1])
	for column in range(result_popups.size()):
		_prepare_result_popup(column)
		result_popups[column].visible = true

	var voting := VotingState.get_voting()
	var results_at := float(voting.get("results_at", 0.0))
	if results_at <= 0.0:
		results_at = GameState.now()
	_results_deadline = results_at + VotingState.RESULTS_SECONDS
	_results_exit_started = false
	_start_results_entrance()


func _hide_results() -> void:
	_stop_results_animation()
	_results_deadline = 0.0
	_results_exit_started = false
	for column in range(result_popups.size()):
		result_popups[column].visible = false
		_reset_result_visuals(column)
	_show_lineups()


func _fill_result_popup(column: int, player_id: String, count: int) -> void:
	result_names[column].text = _player_name(player_id)
	var avatar_path := _player_avatar(player_id)
	if avatar_path.is_empty():
		result_avatars[column].texture = null
	else:
		result_avatars[column].texture = (
			load("res://" + avatar_path) as Texture2D
		)
	result_counts[column].text = str(count)


func _prepare_result_popup(column: int) -> void:
	var popup := result_popups[column]
	popup.modulate = Color(1, 1, 1, 0)
	popup.scale = Vector2.ONE
	popup.rotation = 0.0

	var name_label := result_names[column]
	name_label.modulate = Color(1, 1, 1, 0)
	name_label.scale = Vector2.ONE
	name_label.rotation = 0.0

	var avatar := result_avatars[column]
	avatar.modulate = Color(1, 1, 1, 0)
	avatar.scale = Vector2.ONE
	avatar.rotation = 0.0

	var like_icon := result_likes[column]
	like_icon.visible = true
	like_icon.modulate = Color(1, 1, 1, 0)
	like_icon.scale = Vector2.ONE
	like_icon.rotation = 0.0

	var points_token := result_tokens[column]
	points_token.visible = false
	points_token.modulate = Color.WHITE
	points_token.scale = Vector2.ONE
	points_token.rotation = 0.0

	var count_label := result_counts[column]
	count_label.text = "0"
	count_label.add_theme_color_override("font_color", RESULT_COUNT_COLOR)
	count_label.modulate = Color(1, 1, 1, 0)
	count_label.scale = Vector2.ONE
	count_label.rotation = 0.0


func _reset_result_visuals(column: int) -> void:
	var popup := result_popups[column]
	popup.modulate = Color.WHITE
	popup.scale = Vector2.ONE
	popup.rotation = 0.0
	for control in [
		result_names[column],
		result_avatars[column],
		result_likes[column],
		result_tokens[column],
		result_counts[column],
	]:
		control.modulate = Color.WHITE
		control.scale = Vector2.ONE
		control.rotation = 0.0
	result_likes[column].visible = true
	result_tokens[column].visible = false
	result_counts[column].add_theme_color_override(
		"font_color", RESULT_COUNT_COLOR
	)
	if _result_home_ready[column]:
		result_names[column].position = _result_name_home[column]
		result_likes[column].position = _result_like_home[column]
		_result_home_ready[column] = false


func _stop_results_animation() -> void:
	_results_generation += 1
	for tween in _result_tweens:
		if tween != null and tween.is_valid():
			tween.kill()
	_result_tweens.clear()


func _track_result_tween(tween: Tween) -> Tween:
	_result_tweens.append(tween)
	return tween


func _start_results_entrance() -> void:
	var token := _results_generation
	await get_tree().process_frame
	if (
		token != _results_generation
		or _current_phase != VotingState.VOTING_PHASE_RESULTS
	):
		return
	for column in range(result_popups.size()):
		if not result_popups[column].visible:
			continue
		_prepare_result_layout(column)
		_play_result_entrance(column, token)


func _prepare_result_layout(column: int) -> void:
	var popup := result_popups[column]
	var name_label := result_names[column]
	var avatar := result_avatars[column]
	var like_icon := result_likes[column]
	var points_token := result_tokens[column]
	var count_label := result_counts[column]

	_center_pivot(popup)
	_center_pivot(avatar)
	_center_pivot(like_icon)
	_center_pivot(points_token)
	_center_pivot(count_label)

	_result_name_home[column] = name_label.position
	_result_like_home[column] = like_icon.position
	_result_home_ready[column] = true

	# Containers reset child scale/rotation on sort, so the starting
	# transforms are applied only after the layout frame has been sorted.
	popup.modulate.a = 0.0
	popup.scale = Vector2(0.75, 0.75)
	popup.rotation = 0.0
	name_label.modulate.a = 0.0
	name_label.position.y = _result_name_home[column].y - 10.0
	avatar.modulate.a = 0.0
	avatar.scale = Vector2(0.6, 0.6)
	avatar.rotation = deg_to_rad(-8.0)
	like_icon.visible = true
	like_icon.modulate.a = 0.0
	like_icon.scale = Vector2(0.3, 0.3)
	like_icon.rotation = deg_to_rad(-20.0)
	like_icon.position.y = _result_like_home[column].y + 18.0
	points_token.visible = false
	points_token.modulate = Color.WHITE
	points_token.scale = Vector2.ONE
	points_token.rotation = 0.0
	count_label.text = "0"
	count_label.add_theme_color_override("font_color", RESULT_COUNT_COLOR)
	count_label.modulate.a = 0.0
	count_label.scale = Vector2.ONE
	count_label.rotation = 0.0


func _center_pivot(control: Control) -> void:
	control.pivot_offset = control.size * 0.5


func _play_result_entrance(column: int, token: int) -> void:
	if token != _results_generation:
		return
	var delay := RESULTS_STAGGER * float(column)
	var popup := result_popups[column]
	var name_label := result_names[column]
	var avatar := result_avatars[column]
	var like_icon := result_likes[column]
	var count_label := result_counts[column]
	var target_count := _result_vote_targets[column]

	var popup_tween := _track_result_tween(create_tween())
	popup_tween.tween_interval(delay)
	popup_tween.tween_property(popup, "modulate:a", 1.0, 0.14)
	popup_tween.parallel().tween_property(
		popup, "scale", Vector2(1.05, 1.05), 0.22
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	popup_tween.tween_property(
		popup, "scale", Vector2.ONE, 0.08
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	var name_tween := _track_result_tween(create_tween())
	name_tween.tween_interval(delay + 0.03)
	name_tween.tween_property(name_label, "modulate:a", 1.0, 0.16)
	name_tween.parallel().tween_property(
		name_label,
		"position:y",
		_result_name_home[column].y,
		0.22,
	).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)

	var avatar_tween := _track_result_tween(create_tween())
	avatar_tween.tween_interval(delay + 0.04)
	avatar_tween.tween_property(avatar, "modulate:a", 1.0, 0.12)
	avatar_tween.parallel().tween_property(
		avatar, "scale", Vector2(1.08, 1.08), 0.24
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	avatar_tween.parallel().tween_property(
		avatar, "rotation", 0.0, 0.24
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	avatar_tween.tween_property(
		avatar, "scale", Vector2.ONE, 0.10
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	var like_tween := _track_result_tween(create_tween())
	like_tween.tween_interval(delay + 0.16)
	like_tween.tween_property(like_icon, "modulate:a", 1.0, 0.10)
	like_tween.parallel().tween_property(
		like_icon, "scale", Vector2(1.15, 1.15), 0.22
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	like_tween.parallel().tween_property(
		like_icon, "rotation", 0.0, 0.26
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	like_tween.parallel().tween_property(
		like_icon,
		"position:y",
		_result_like_home[column].y,
		0.22,
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	like_tween.tween_property(
		like_icon, "scale", Vector2.ONE, 0.10
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	var count_tween := _track_result_tween(create_tween())
	count_tween.tween_interval(delay + 0.20)
	count_tween.tween_property(count_label, "modulate:a", 1.0, 0.10)
	count_tween.parallel().tween_method(
		_set_result_count.bind(column),
		0.0,
		float(target_count),
		0.24,
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	count_tween.tween_property(
		count_label, "scale", Vector2(1.15, 1.15), 0.08
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	count_tween.tween_property(
		count_label, "scale", Vector2.ONE, 0.10
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	_schedule_result_transform(column, token)


func _schedule_result_transform(column: int, token: int) -> void:
	var delay := RESULTS_STAGGER * float(column) + RESULTS_TRANSFORM_DELAY
	var trigger := _track_result_tween(create_tween())
	trigger.tween_interval(delay)
	trigger.tween_callback(_start_result_transform.bind(column, token))


func _start_result_transform(column: int, token: int) -> void:
	if token != _results_generation:
		return
	if _current_phase != VotingState.VOTING_PHASE_RESULTS:
		return
	if not result_popups[column].visible:
		return
	var like_icon := result_likes[column]
	var count_label := result_counts[column]
	_center_pivot(like_icon)
	_center_pivot(count_label)

	var like_tween := _track_result_tween(create_tween())
	like_tween.tween_property(
		like_icon, "scale", Vector2(0.06, 0.86), 0.12
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	like_tween.parallel().tween_property(
		like_icon, "rotation", deg_to_rad(-10.0), 0.12
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	like_tween.tween_callback(_reveal_result_token.bind(column, token))

	var count_out := _track_result_tween(create_tween())
	count_out.tween_property(
		count_label, "scale", Vector2(0.96, 0.02), 0.12
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	count_out.tween_callback(_reveal_result_points.bind(column, token))


func _reveal_result_token(column: int, token: int) -> void:
	if token != _results_generation:
		return
	if _current_phase != VotingState.VOTING_PHASE_RESULTS:
		return
	var like_icon := result_likes[column]
	var points_token := result_tokens[column]
	like_icon.visible = false
	like_icon.scale = Vector2.ONE
	like_icon.rotation = 0.0
	like_icon.modulate = Color.WHITE

	_center_pivot(points_token)
	points_token.visible = true
	points_token.scale = Vector2(0.06, 0.86)
	points_token.rotation = deg_to_rad(10.0)
	points_token.modulate = Color(1.25, 1.18, 1.02, 1.0)

	var tween := _track_result_tween(create_tween())
	tween.tween_property(
		points_token, "scale", Vector2(1.08, 1.04), 0.24
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.parallel().tween_property(
		points_token, "rotation", 0.0, 0.24
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.parallel().tween_property(
		points_token, "modulate", Color.WHITE, 0.18
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	tween.tween_property(
		points_token, "scale", Vector2.ONE, 0.10
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _reveal_result_points(column: int, token: int) -> void:
	if token != _results_generation:
		return
	if _current_phase != VotingState.VOTING_PHASE_RESULTS:
		return
	var count_label := result_counts[column]
	var target_points := _result_points_targets[column]
	_center_pivot(count_label)
	count_label.add_theme_color_override("font_color", RESULT_POINTS_COLOR)
	count_label.scale = Vector2(0.96, 0.02)
	_set_result_points(0.0, column)

	var tween := _track_result_tween(create_tween())
	tween.tween_property(
		count_label, "scale", Vector2(1.0, 1.12), 0.20
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.tween_property(
		count_label, "scale", Vector2.ONE, 0.10
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	var count_up := _track_result_tween(create_tween())
	count_up.tween_method(
		_set_result_points.bind(column),
		0.0,
		float(target_points),
		0.42,
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)


func _set_result_count(value: float, column: int) -> void:
	result_counts[column].text = str(int(round(value)))


func _set_result_points(value: float, column: int) -> void:
	result_counts[column].text = _format_points(int(round(value)))


func _update_results_exit() -> void:
	if _results_deadline <= 0.0 or _results_exit_started:
		return
	if _current_phase != VotingState.VOTING_PHASE_RESULTS:
		return
	if GameState.now() >= _results_deadline - RESULTS_EXIT_TIME:
		_results_exit_started = true
		_play_results_exit()


func _play_results_exit() -> void:
	_results_generation += 1
	for tween in _result_tweens:
		if tween != null and tween.is_valid():
			tween.kill()
	_result_tweens.clear()

	for column in range(result_popups.size()):
		var popup := result_popups[column]
		if not popup.visible:
			continue
		var name_label := result_names[column]
		var avatar := result_avatars[column]
		var like_icon := result_likes[column]
		var points_token := result_tokens[column]
		var count_label := result_counts[column]
		var bounce_icon: Control = (
			points_token if points_token.visible else like_icon
		)

		var tap_tween := _track_result_tween(create_tween())
		tap_tween.tween_property(
			bounce_icon, "scale", Vector2(1.12, 1.12), 0.06
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		tap_tween.tween_property(
			bounce_icon, "scale", Vector2.ONE, 0.08
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

		var points_tap := _track_result_tween(create_tween())
		points_tap.tween_property(
			count_label, "scale", Vector2(1.08, 1.08), 0.06
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		points_tap.tween_property(
			count_label, "scale", Vector2.ONE, 0.08
		).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

		var exit_tween := _track_result_tween(create_tween())
		exit_tween.set_parallel(true)
		exit_tween.tween_property(
			name_label, "modulate:a", 0.0, 0.18
		).set_delay(0.04)
		exit_tween.tween_property(
			count_label, "modulate:a", 0.0, 0.18
		).set_delay(0.04)
		exit_tween.tween_property(
			avatar, "scale", Vector2(0.85, 0.85), 0.22
		).set_delay(0.04).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN)
		exit_tween.tween_property(
			popup, "scale", Vector2(0.88, 0.88), 0.24
		).set_delay(0.06).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN)
		exit_tween.tween_property(
			popup, "modulate:a", 0.0, 0.24
		).set_delay(0.06).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN)


func _hide_lineups() -> void:
	for card in player_one_cards:
		card.visible = false
	for card in player_two_cards:
		card.visible = false


func _show_lineups() -> void:
	for card in player_one_cards:
		card.visible = true
	for card in player_two_cards:
		card.visible = true


func _hide_vote_buttons() -> void:
	_vote_commit_locked = false
	_reset_vote_button_visuals()
	vote_button_one.visible = false
	vote_button_two.visible = false


func _vote_button_for(choice: int) -> Button:
	return vote_button_one if choice == 0 else vote_button_two


func _kill_vote_button_tweens() -> void:
	for tween in _vote_button_tweens:
		if tween != null and tween.is_valid():
			tween.kill()
	_vote_button_tweens.clear()


func _reset_vote_button_visuals() -> void:
	_kill_vote_button_tweens()
	for button in [vote_button_one, vote_button_two]:
		if button == null:
			continue
		button.scale = Vector2.ONE
		button.modulate = Color.WHITE


func _on_vote_button_down(choice: int) -> void:
	if _rules_active or _vote_commit_locked:
		return
	if VotingState.get_voting_phase() != VotingState.VOTING_PHASE_VOTING:
		return
	var button := _vote_button_for(choice)
	if button == null or not button.visible or button.disabled:
		return
	if VotingState.has_voted(_current_index):
		return
	_kill_vote_button_tweens()
	button.pivot_offset = button.size * 0.5
	button.modulate = Color.WHITE
	var tween := create_tween()
	_vote_button_tweens.append(tween)
	tween.tween_property(
		button, "scale", Vector2(0.94, 0.94), 0.07
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)


func _on_vote_button_up(choice: int) -> void:
	if _vote_commit_locked:
		return
	var button := _vote_button_for(choice)
	if button == null or not button.visible:
		return
	_kill_vote_button_tweens()
	button.pivot_offset = button.size * 0.5
	var tween := create_tween()
	_vote_button_tweens.append(tween)
	tween.tween_property(
		button, "scale", Vector2.ONE, 0.1
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)


func _play_vote_button_pop(button: Button) -> void:
	_kill_vote_button_tweens()
	button.pivot_offset = button.size * 0.5
	button.scale = Vector2(0.94, 0.94)
	button.modulate = Color.WHITE
	var tween := create_tween()
	_vote_button_tweens.append(tween)
	tween.tween_property(
		button, "scale", Vector2(1.06, 1.06), 0.08
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.tween_property(
		button, "scale", Vector2.ONE, 0.08
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	var flash := create_tween()
	_vote_button_tweens.append(flash)
	flash.tween_property(
		button, "modulate", Color(1.16, 1.16, 1.16, 1.0), 0.06
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	flash.tween_property(
		button, "modulate", Color.WHITE, 0.09
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _spawn_flying_like(button: Button) -> void:
	var icon: Texture2D = button.icon
	if icon == null:
		return
	var ghost := TextureRect.new()
	ghost.texture = icon
	ghost.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ghost.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	ghost.custom_minimum_size = Vector2(84, 84)
	ghost.size = Vector2(84, 84)
	ghost.pivot_offset = ghost.size * 0.5
	ghost.mouse_filter = Control.MOUSE_FILTER_IGNORE
	ghost.z_index = 50
	ghost.modulate = Color(1, 1, 1, 0.92)
	ghost.scale = Vector2(0.8, 0.8)
	ghost.rotation = deg_to_rad(-12.0)
	add_child(ghost)
	ghost.global_position = (
		button.get_global_rect().get_center() - ghost.size * 0.5
	)

	var rise := create_tween()
	rise.set_parallel(true)
	rise.tween_property(
		ghost, "position:y", ghost.position.y - 80.0, 0.52
	).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	rise.tween_property(
		ghost, "position:x", ghost.position.x + 8.0, 0.52
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	rise.tween_property(
		ghost, "modulate:a", 0.0, 0.36
	).set_delay(0.06).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	rise.finished.connect(ghost.queue_free)

	var pop := create_tween()
	pop.tween_property(
		ghost, "scale", Vector2(1.1, 1.1), 0.13
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	pop.tween_property(
		ghost, "scale", Vector2.ONE, 0.22
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)

	var wobble := create_tween()
	wobble.tween_property(
		ghost, "rotation", deg_to_rad(9.0), 0.15
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	wobble.tween_property(
		ghost, "rotation", deg_to_rad(-6.0), 0.15
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	wobble.tween_property(
		ghost, "rotation", 0.0, 0.14
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)


func _on_vote_pressed(choice: int) -> void:
	if _rules_active or _vote_commit_locked:
		return
	var index := _current_index
	if index < 0:
		return
	if VotingState.is_vote_time_up():
		status_label.text = Loc.t("status_waiting")
		_hide_vote_buttons()
		return
	var saved: bool = await VotingState.save_vote(index, choice)
	if not is_inside_tree() or _leaving:
		return
	if not saved:
		status_label.text = Loc.t("voting_save_failed")
		return
	_vote_commit_locked = true
	var button := _vote_button_for(choice)
	if button != null:
		_play_vote_button_pop(button)
		_spawn_flying_like(button)
	await get_tree().create_timer(0.16).timeout
	if not is_inside_tree() or _leaving:
		return
	if (
		_current_phase != VotingState.VOTING_PHASE_VOTING
		or _current_index != index
	):
		return
	_refresh(true)


func _load_actors() -> void:
	var status := GameState.ensure_actors_catalog()
	if status == GameState.CATALOG_OPEN_FAILED:
		push_error("Не удалось открыть actors.json")
		return
	if status == GameState.CATALOG_CORRUPTED:
		push_error("actors.json повреждён")
		return
	if status == GameState.CATALOG_NO_LIST:
		push_error("В actors.json нет списка актёров")
		return
	_actors_by_id = GameState.get_actors_by_id()
	_actors_by_name = GameState.get_actors_by_name()


func _load_films() -> void:
	var status := GameState.ensure_films_catalog()
	if status == GameState.CATALOG_OPEN_FAILED:
		push_error("Не удалось открыть films.json")
		return
	if status == GameState.CATALOG_CORRUPTED:
		push_error("films.json повреждён")
		return
	if status == GameState.CATALOG_NO_LIST:
		push_error("В films.json нет списка фильмов")
		return
	_films_by_id = GameState.get_films_by_id()


func _load_participants() -> void:
	for participant in GameState.get_participants(GameState.game_code):
		var participant_key := str(participant.get("id", ""))
		if participant_key.is_empty():
			continue
		_participant_names[participant_key] = str(
			participant.get("name", "")
		)
		_participant_avatars[participant_key] = str(
			participant.get("avatar", "")
		)


func _show_film(film_id: String) -> void:
	var film_value = _films_by_id.get(film_id)
	if typeof(film_value) != TYPE_DICTIONARY:
		poster.texture = null
		film_title.text = ""
		return

	var film: Dictionary = film_value
	film_title.text = _film_title(film)
	var poster_path := str(film.get("poster", ""))
	if poster_path.is_empty():
		poster.texture = null
	else:
		poster.texture = load("res://" + poster_path) as Texture2D

	var roles := _in_game_roles(film)
	for i in range(film_cards.size()):
		var card := film_cards[i]
		card.set_interactive(false)
		if i >= roles.size():
			card.setup({}, Loc.t("slot_no_data"))
			continue
		var role: Dictionary = roles[i]
		card.setup(_make_cast_actor(role))


func _film_characters(film_id: String) -> Array[String]:
	var characters: Array[String] = []
	var film_value = _films_by_id.get(film_id)
	if typeof(film_value) != TYPE_DICTIONARY:
		return characters
	var film: Dictionary = film_value
	for role in _in_game_roles(film):
		characters.append(_role_character(role))
	return characters


func _in_game_roles(film: Dictionary) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var roles_value = film.get("roles", [])
	if typeof(roles_value) != TYPE_ARRAY:
		return result

	var roles: Array = roles_value
	for role_value in roles:
		if typeof(role_value) != TYPE_DICTIONARY:
			continue
		var role: Dictionary = role_value
		if role.get("in_game") != true:
			continue
		result.append(role)
	return result


func _make_cast_actor(role: Dictionary) -> Dictionary:
	var actor_name := str(role.get("actor", "")).strip_edges()
	var actor: Dictionary = _actors_by_name.get(actor_name, {})
	var name_ru := str(role.get("actor_ru", "")).strip_edges()
	if name_ru.is_empty():
		name_ru = str(actor.get("name_ru", "")).strip_edges()
	if name_ru.is_empty():
		name_ru = str(actor.get("name", "")).strip_edges()
	var name_en := actor_name
	if name_en.is_empty():
		name_en = str(actor.get("name", "")).strip_edges()
	if name_en.is_empty():
		name_en = str(actor.get("name_ru", "")).strip_edges()

	return {
		"name": name_en,
		"name_ru": name_ru,
		"photo": _photo_path(actor),
		"character": _role_character(role),
	}


func _role_character(role: Dictionary) -> String:
	return Loc.character_name(role)


func _fill_lineup(
	cards: Array[ActorSlot],
	actor_ids: Array[String],
	characters: Array[String] = [],
) -> void:
	for i in range(cards.size()):
		var card := cards[i]
		card.set_interactive(false)
		if i >= actor_ids.size():
			card.setup({}, Loc.t("slot_no_data"))
			continue
		var actor_value = _actors_by_id.get(actor_ids[i])
		if typeof(actor_value) != TYPE_DICTIONARY:
			card.setup({}, Loc.t("slot_no_data"))
			continue
		var character := ""
		if i < characters.size():
			character = characters[i]
		card.setup(actor_value, Loc.t("slot_free"), character)


func _entry_data(item: Dictionary, entry_index: int) -> Dictionary:
	var entries_value = item.get("entries", [])
	if typeof(entries_value) != TYPE_ARRAY:
		return {}
	var entries: Array = entries_value
	if entry_index < 0 or entry_index >= entries.size():
		return {}
	var entry_value = entries[entry_index]
	if typeof(entry_value) != TYPE_DICTIONARY:
		return {}
	var entry: Dictionary = entry_value
	return entry


func _entry_actors(entry: Dictionary) -> Array[String]:
	var result: Array[String] = []
	var actors_value = entry.get("actors", [])
	if typeof(actors_value) != TYPE_ARRAY:
		return result
	var actors: Array = actors_value
	for actor_value in actors:
		var actor_id := str(actor_value)
		if not actor_id.is_empty():
			result.append(actor_id)
	return result


func _result_counts(result: Dictionary) -> Array[int]:
	var counts: Array[int] = [0, 0]
	var votes_value = result.get("votes", [])
	if typeof(votes_value) != TYPE_ARRAY:
		return counts
	var votes: Array = votes_value
	for i in range(mini(votes.size(), counts.size())):
		counts[i] = int(votes[i])
	return counts


func _voting_items(voting: Dictionary) -> Array:
	var items_value = voting.get("items", [])
	if typeof(items_value) != TYPE_ARRAY:
		return []
	return items_value


func _items_count() -> int:
	return _voting_items(VotingState.get_voting()).size()


func _player_name(player_id: String) -> String:
	var fallback := Loc.t("player_fallback")
	if player_id.is_empty():
		return fallback
	return str(_participant_names.get(player_id, fallback))


func _player_avatar(player_id: String) -> String:
	if player_id.is_empty():
		return ""
	return str(_participant_avatars.get(player_id, ""))


func _format_points(points: int) -> String:
	return Loc.format_points(points)


func _open_scene(scene_path: String) -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(scene_path)


func _actor_id(actor: Dictionary) -> String:
	var value = actor.get("id")
	return str(value) if value != null else ""


func _photo_path(actor: Dictionary) -> String:
	if actor.is_empty():
		return ""
	var value = actor.get("photo")
	return str(value) if value != null else ""


func _film_title(film: Dictionary) -> String:
	return Loc.film_title(film)


func _display_name(actor: Dictionary) -> String:
	return Loc.actor_name(actor)

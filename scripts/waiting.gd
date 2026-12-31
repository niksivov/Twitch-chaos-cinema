extends Control

const Loc = preload("res://scripts/localization.gd")

const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const LOBBY_SCENE := "res://scenes/lobby.tscn"
const DRAFT_SCENE := "res://scenes/draft.tscn"
const FILM_CHOICE_SCENE := "res://scenes/film_choice.tscn"
const GAME_SCENE := "res://scenes/game.tscn"
const VOTING_SCENE := "res://scenes/voting.tscn"
const RESULTS_SCENE := "res://scenes/results.tscn"
const REFRESH_INTERVAL := 0.5
const ACTORS_PATH := "res://actors.json"
const FILMS_PATH := "res://films.json"
const TICKER_INTERVAL := 8.0
const TICKER_VISIBLE := 8.0
const TICKER_NONE := ""
const TICKER_DRAFT := "draft"
const TICKER_FILMS := "films"
const TICKER_CHOICE := "film_choice"

var _refresh_elapsed := REFRESH_INTERVAL
var _status_text := ""
var _hint_text := ""
var _message_shown := ""
var _base_hint := ""
var _ticker_mode := TICKER_NONE
var _ticker_elapsed := 0.0
var _message_left := 0.0
var _message_text := ""
var _announced_actor_ids: Dictionary = {}
var _announced_film_ids: Dictionary = {}
var _announced_exclusion_keys: Dictionary = {}
var _actor_names: Dictionary = {}
var _film_titles: Dictionary = {}
var _leaving := false

@onready var status_label: Label = $Center/Card/Margin/Content/StatusLabel
@onready var hint_label: Label = $Center/Card/Margin/Content/HintLabel
@onready var message_label: Label = $Center/Card/Margin/Content/MessageLabel


func _ready() -> void:
	if GameState.game_code.is_empty():
		SceneTransition.change_scene(REGISTRATION_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	_refresh()
	_check_ready()


func _process(delta: float) -> void:
	if _leaving:
		return
	if not _ticker_mode.is_empty():
		_process_ticker(delta)
	_refresh_elapsed += delta
	if _refresh_elapsed < REFRESH_INTERVAL:
		return
	_refresh_elapsed = 0.0
	_refresh()
	_check_ready()


func _refresh() -> void:
	var players_count := 0
	var drafted_count := 0
	var films_done := 0
	for participant in GameState.get_participants(GameState.game_code):
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue
		players_count += 1
		if participant.get("drafted") == true:
			drafted_count += 1
		films_done += int(participant.get("films_done", 0))

	var current_round := GameState.get_current_round(GameState.game_code)
	var round_films := GameState.get_round_film_count(current_round)
	var has_rounds := GameState.has_film_rounds(GameState.game_code)
	var voting_started := VotingState.has_voting()
	var choice := FilmSelectionState.get_selection()
	var choice_active := (
		current_round == 2
		and not has_rounds
		and not voting_started
		and not choice.is_empty()
	)
	var draft_active := false
	var film_active := false
	var choice_ticker_active := false
	var status := Loc.t("waiting_players")
	var hint := ""

	if players_count > 0 and not has_rounds and not voting_started and not choice_active:
		status = Loc.t(
			"waiting_teams", [drafted_count, players_count]
		)
		if drafted_count >= players_count:
			status = Loc.t("waiting_all_ready")
			if current_round == 2:
				hint = Loc.t("waiting_starting_choice")
			else:
				hint = Loc.t("waiting_assigning_films")
		else:
			draft_active = true
			if current_round >= 2:
				hint = Loc.t("waiting_round_new_teams", [current_round])
	elif choice_active:
		status = Loc.t("waiting_film_choice")
		if str(choice.get("phase", "")) == FilmSelectionState.PHASE_FINISHED:
			hint = Loc.t("waiting_films_chosen_starting")
		else:
			hint = Loc.t("waiting_players_excluding")
			choice_ticker_active = true
	elif has_rounds and voting_started:
		status = Loc.t("waiting_voting")
		hint = Loc.t("waiting_finding_best")
	elif has_rounds and players_count > 0:
		var total_films := players_count * round_films
		status = Loc.t("waiting_films_done", [films_done, total_films])
		if films_done >= total_films:
			hint = Loc.t("waiting_voting_starting")
		else:
			film_active = true
			if GameState.role == GameState.ROLE_GUEST:
				hint = Loc.t("waiting_players_filling")
			else:
				hint = Loc.t("waiting_wait_fill")

	var ticker_mode := TICKER_NONE
	if draft_active:
		ticker_mode = TICKER_DRAFT
	elif film_active:
		ticker_mode = TICKER_FILMS
	elif choice_ticker_active:
		ticker_mode = TICKER_CHOICE

	if ticker_mode != _ticker_mode:
		_ticker_mode = ticker_mode
		_ticker_elapsed = 0.0
		_message_left = 0.0
		_message_text = ""
		_announced_exclusion_keys.clear()
	_base_hint = hint

	if status != _status_text:
		_status_text = status
		status_label.text = status
	_update_hint_label()
	_update_message_label()


func _update_hint_label() -> void:
	if _base_hint == _hint_text:
		return
	_hint_text = _base_hint
	hint_label.text = _base_hint


func _update_message_label() -> void:
	var message := ""
	if not _ticker_mode.is_empty() and _message_left > 0.0:
		message = _message_text
	if message == _message_shown:
		return
	_message_shown = message
	message_label.text = message


func _process_ticker(delta: float) -> void:
	if _message_left > 0.0:
		_message_left = maxf(_message_left - delta, 0.0)
		if _message_left <= 0.0:
			_message_text = ""

	_ticker_elapsed += delta
	if _ticker_elapsed >= TICKER_INTERVAL:
		_ticker_elapsed -= TICKER_INTERVAL
		_announce_next()
	_update_message_label()


func _announce_next() -> void:
	if _ticker_mode == TICKER_DRAFT:
		_announce_picked_actor()
	elif _ticker_mode == TICKER_FILMS:
		_announce_assigned_film()
	elif _ticker_mode == TICKER_CHOICE:
		_announce_excluded_film()


func _announce_excluded_film() -> void:
	var events := FilmSelectionState.get_excluded_events()
	for index in range(events.size()):
		var key := str(index)
		if _announced_exclusion_keys.has(key):
			continue
		var event_value = events[index]
		if typeof(event_value) != TYPE_DICTIONARY:
			continue
		var event: Dictionary = event_value
		var film_id := str(event.get("film", ""))
		if film_id.is_empty() or _film_display_title(film_id).is_empty():
			continue
		_announced_exclusion_keys[key] = true
		var message_key := (
			"ticker_excluded_auto"
			if event.get("auto") == true
			else "ticker_excluded"
		)
		_message_text = Loc.t(
			message_key, [_film_display_title(film_id)]
		)
		_message_left = TICKER_VISIBLE
		return


func _announce_picked_actor() -> void:
	var candidates: Array[String] = []
	for actor_id in _collect_picked_actor_ids():
		if _announced_actor_ids.has(actor_id):
			continue
		if _actor_display_name(actor_id).is_empty():
			continue
		candidates.append(actor_id)
	if candidates.is_empty():
		return

	var actor_id: String = candidates[randi() % candidates.size()]
	_announced_actor_ids[actor_id] = true
	_message_text = Loc.t(
		"ticker_actor_picked", [_actor_display_name(actor_id)]
	)
	_message_left = TICKER_VISIBLE


func _announce_assigned_film() -> void:
	var candidates: Array[String] = []
	for film_id in _collect_assigned_film_ids():
		if _announced_film_ids.has(film_id):
			continue
		if _film_display_title(film_id).is_empty():
			continue
		candidates.append(film_id)
	if candidates.is_empty():
		return

	var film_id: String = candidates[randi() % candidates.size()]
	_announced_film_ids[film_id] = true
	_message_text = Loc.t(
		"ticker_film_assigned", [_film_display_title(film_id)]
	)
	_message_left = TICKER_VISIBLE


func _collect_picked_actor_ids() -> Array[String]:
	var result: Array[String] = []
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return result

	var states_value = data.get("draft_state", {})
	if typeof(states_value) == TYPE_DICTIONARY:
		var states: Dictionary = states_value
		for key in states.keys():
			var stored = states[key]
			if typeof(stored) != TYPE_DICTIONARY:
				continue
			var state: Dictionary = stored
			_append_actor_ids(result, state.get("deck", []))

	var participants_value = data.get("participants", [])
	if typeof(participants_value) == TYPE_ARRAY:
		var participants: Array = participants_value
		for item in participants:
			if typeof(item) != TYPE_DICTIONARY:
				continue
			var participant: Dictionary = item
			_append_actor_ids(result, participant.get("deck", []))
	return result


func _append_actor_ids(result: Array[String], value) -> void:
	if typeof(value) != TYPE_ARRAY:
		return
	var items: Array = value
	for item in items:
		if item == null:
			continue
		var actor_id := str(item)
		if actor_id.is_empty() or result.has(actor_id):
			continue
		result.append(actor_id)


func _actor_display_name(actor_id: String) -> String:
	if _actor_names.is_empty():
		_load_actor_names()
	var value = _actor_names.get(actor_id)
	if typeof(value) != TYPE_DICTIONARY:
		return ""
	var actor: Dictionary = value
	return Loc.actor_name(actor)


func _load_actor_names() -> void:
	if not _actor_names.is_empty():
		return
	if GameState.ensure_actors_catalog() != GameState.CATALOG_OK:
		return
	_actor_names = GameState.get_actors_by_id()


func _collect_assigned_film_ids() -> Array[String]:
	var result: Array[String] = []
	var rounds := GameState.get_film_rounds(GameState.game_code)
	for round_value in rounds:
		if typeof(round_value) != TYPE_DICTIONARY:
			continue
		var round_data: Dictionary = round_value
		var pairs_value = round_data.get("pairs", [])
		if typeof(pairs_value) != TYPE_ARRAY:
			continue
		var pairs: Array = pairs_value
		for pair_value in pairs:
			if typeof(pair_value) != TYPE_DICTIONARY:
				continue
			var pair: Dictionary = pair_value
			var film_id := str(pair.get("film", ""))
			if film_id.is_empty() or result.has(film_id):
				continue
			result.append(film_id)
	return result


func _film_display_title(film_id: String) -> String:
	if _film_titles.is_empty():
		_load_film_titles()
	var value = _film_titles.get(film_id)
	if typeof(value) != TYPE_DICTIONARY:
		return ""
	var film: Dictionary = value
	return Loc.film_title(film)


func _load_film_titles() -> void:
	if not _film_titles.is_empty():
		return
	if GameState.ensure_films_catalog() != GameState.CATALOG_OK:
		return
	_film_titles = GameState.get_films_by_id()


func _check_ready() -> void:
	if _leaving:
		return

	if not GameState.game_exists(GameState.game_code):
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return

	if VotingState.has_voting():
		if (
			VotingState.get_voting_phase()
			== VotingState.VOTING_PHASE_FINISHED
		):
			_open_scene(RESULTS_SCENE)
		else:
			_open_scene(VOTING_SCENE)
		return

	if GameState.role == GameState.ROLE_GUEST:
		return
	if not GameState.is_player_drafted(GameState.game_code, GameState.participant_id):
		_open_scene(DRAFT_SCENE)
		return

	var current_round := GameState.get_current_round(GameState.game_code)
	if current_round == 2 and not GameState.has_film_rounds(GameState.game_code):
		if FilmSelectionState.has_selection():
			if FilmSelectionState.is_finished():
				if not GameState.is_remote() and GameState.is_host:
					GameState.create_film_rounds_from_choice()
				return
			_open_scene(FILM_CHOICE_SCENE)
			return
		if not GameState.are_all_players_drafted(GameState.game_code):
			return
		if not GameState.is_remote() and GameState.is_host:
			FilmSelectionState.create_selection()
			if (
				FilmSelectionState.has_selection()
				and not FilmSelectionState.is_finished()
			):
				_open_scene(FILM_CHOICE_SCENE)
		return

	if not GameState.are_all_players_drafted(GameState.game_code):
		return

	if GameState.has_film_rounds(GameState.game_code):
		_check_film_progress()
	else:
		_create_film_rounds()


func _create_film_rounds() -> void:
	if GameState.is_remote() or not GameState.is_host:
		return
	GameState.create_film_rounds()


func _check_film_progress() -> void:
	var current_round := GameState.get_current_round(GameState.game_code)
	var required := GameState.get_round_film_count(current_round)
	var films_done := GameState.get_my_films_done()
	if films_done < required:
		_open_current_film(films_done)
		return

	if (
		not GameState.is_remote()
		and GameState.is_host
		and GameState.all_players_finished_films(GameState.game_code)
	):
		VotingState.create_voting()


func _open_current_film(films_done: int) -> void:
	var current_round := GameState.get_current_round(GameState.game_code)
	var required := GameState.get_round_film_count(current_round)
	var film_ids := GameState.get_my_film_ids()
	if (
		film_ids.size() < required
		or films_done < 0
		or films_done >= film_ids.size()
		or film_ids[films_done].is_empty()
	):
		return
	_open_scene(GAME_SCENE)


func _open_scene(scene_path: String) -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(scene_path)

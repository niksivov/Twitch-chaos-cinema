extends Node

const FILMS_PATH := "res://films.json"
const TURN_SECONDS := 15.0
const RULES_PAUSE := 5.0
const TICK_INTERVAL := 0.2
const CHOICE_MARGIN := 2
const PHASE_CHOOSING := "choosing"
const PHASE_FINISHED := "finished"

var _clock_elapsed := 0.0


func _process(delta: float) -> void:
	if GameState.is_remote() or GameState.game_code.is_empty():
		return
	_clock_elapsed += delta
	if _clock_elapsed < TICK_INTERVAL:
		return
	_clock_elapsed = 0.0
	_tick()


func _tick() -> void:
	if not GameState.is_game_started(GameState.game_code):
		return
	if GameState.get_current_round(GameState.game_code) != 2:
		return
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return
	if GameState.has_film_rounds(GameState.game_code):
		return
	var voting_value = data.get("voting", {})
	if typeof(voting_value) == TYPE_DICTIONARY:
		var voting: Dictionary = voting_value
		if not voting.is_empty():
			return

	var choice_value = data.get("film_choice", {})
	var has_choice := false
	if typeof(choice_value) == TYPE_DICTIONARY:
		var existing_choice: Dictionary = choice_value
		has_choice = not existing_choice.is_empty()
	if not has_choice:
		if (
			GameState.is_host
			and GameState.are_all_players_drafted(GameState.game_code)
		):
			create_selection()
		return

	var choice: Dictionary = choice_value
	var phase := str(choice.get("phase", ""))
	if phase == PHASE_CHOOSING:
		if GameState.is_host and is_turn_time_up():
			_exclude_random_host()
		return
	if phase == PHASE_FINISHED and GameState.is_host:
		GameState.create_film_rounds_from_choice()


func create_selection() -> bool:
	if GameState.is_remote():
		return false
	if not GameState.is_host or GameState.game_code.is_empty():
		return false
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty() or data.get("started") != true:
		return false
	if GameState.get_current_round(GameState.game_code) != 2:
		return false
	var existing = data.get("film_choice", {})
	if typeof(existing) == TYPE_DICTIONARY:
		var existing_choice: Dictionary = existing
		if not existing_choice.is_empty():
			return true
	if not GameState.are_all_players_drafted(GameState.game_code):
		return false

	var players: Array = []
	for participant in GameState.get_participants(GameState.game_code):
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue
		var player_id := str(participant.get("id", ""))
		if not player_id.is_empty():
			players.append(player_id)
	if players.size() < 2:
		return false

	var required := players.size() + CHOICE_MARGIN
	var film_ids := _load_active_film_ids()
	if film_ids.size() < required:
		push_error("В films.json недостаточно активных фильмов для выбора")
		return false

	var used_round1 := _round1_used_films(data)
	var fresh: Array[String] = []
	var used: Array[String] = []
	for film_id in film_ids:
		if used_round1.has(film_id):
			used.append(film_id)
		else:
			fresh.append(film_id)
	fresh.shuffle()
	used.shuffle()

	var films: Array[String] = []
	for film_id in fresh:
		if films.size() >= required:
			break
		films.append(film_id)
	for film_id in used:
		if films.size() >= required:
			break
		films.append(film_id)
	if films.size() < required:
		return false
	# Keep the displayed order fully random even when round-1 films top up.
	films.shuffle()

	var round1_points := VotingState.get_player_points_for_round(1)
	var order := _build_turn_order(players, round1_points)
	var now := GameState.now()
	data["film_choice"] = {
		"round": 2,
		"phase": PHASE_CHOOSING,
		"films": films,
		"remaining": films.duplicate(),
		"order": order,
		"turn_index": 0,
		"turn_deadline": now + TURN_SECONDS,
		"excluded": [],
		"created_at": now,
		"finished_at": 0.0,
	}
	return GameState.save_session(data)


func exclude_film(film_id: String) -> bool:
	if GameState.role == GameState.ROLE_GUEST:
		return false
	if GameState.game_code.is_empty() or film_id.is_empty():
		return false
	if GameState.participant_id.is_empty():
		return false
	if GameState.is_remote():
		if GameState.get_current_round(GameState.game_code) != 2:
			return false
		if get_current_player_id() != GameState.participant_id:
			return false
		if is_turn_time_up():
			return false
		if not get_remaining_film_ids().has(film_id):
			return false
		return await GameState.send_remote_command(
			"exclude_film", {"film_id": film_id}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	if GameState.get_current_round(GameState.game_code) != 2:
		return false
	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return false
	var choice: Dictionary = choice_value
	if str(choice.get("phase", "")) != PHASE_CHOOSING:
		return false
	if get_current_player_id() != GameState.participant_id:
		return false
	if is_turn_time_up():
		return false
	if not get_remaining_film_ids().has(film_id):
		return false

	var finished := _apply_exclusion(data, choice, film_id, false)
	if finished and GameState.is_host:
		GameState.create_film_rounds_from_choice()
	return finished or _selection_saved(data, film_id)


func _selection_saved(data: Dictionary, film_id: String) -> bool:
	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return false
	var choice: Dictionary = choice_value
	var excluded_value = choice.get("excluded", [])
	if typeof(excluded_value) != TYPE_ARRAY:
		return false
	var events: Array = excluded_value
	if events.is_empty():
		return false
	var last_value = events[events.size() - 1]
	if typeof(last_value) != TYPE_DICTIONARY:
		return false
	var event: Dictionary = last_value
	return str(event.get("film", "")) == film_id


func _exclude_random_host() -> void:
	if not GameState.is_host or not is_turn_time_up():
		return
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return
	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return
	var choice: Dictionary = choice_value
	if str(choice.get("phase", "")) != PHASE_CHOOSING:
		return
	var remaining := _string_array(choice.get("remaining", []))
	if remaining.is_empty():
		return
	var film_id := remaining[randi() % remaining.size()]
	var finished := _apply_exclusion(data, choice, film_id, true)
	if finished:
		GameState.create_film_rounds_from_choice()


func _apply_exclusion(
	data: Dictionary, choice: Dictionary, film_id: String, auto: bool
) -> bool:
	var now := GameState.now()
	var remaining := _string_array(choice.get("remaining", []))
	var removed := ""
	var new_remaining: Array[String] = []
	for current_id in remaining:
		if current_id == film_id and removed.is_empty():
			removed = current_id
			continue
		new_remaining.append(current_id)
	if removed.is_empty():
		return false

	var order := _string_array(choice.get("order", []))
	var turn_index := int(choice.get("turn_index", 0))
	var player_id := ""
	if turn_index >= 0 and turn_index < order.size():
		player_id = order[turn_index]

	var excluded_value = choice.get("excluded", [])
	var excluded: Array = []
	if typeof(excluded_value) == TYPE_ARRAY:
		excluded = excluded_value
	excluded.append(
		{
			"player": player_id,
			"film": removed,
			"auto": auto,
			"at": now,
		}
	)

	var next_turn := turn_index + 1
	choice["remaining"] = new_remaining
	choice["excluded"] = excluded
	choice["turn_index"] = next_turn
	var finished := (
		new_remaining.size() <= CHOICE_MARGIN or next_turn >= order.size()
	)
	if finished:
		choice["phase"] = PHASE_FINISHED
		choice["finished_at"] = now
		choice["turn_deadline"] = 0.0
	else:
		choice["turn_deadline"] = now + TURN_SECONDS
	data["film_choice"] = choice
	if not GameState.save_session(data):
		return false
	return finished


func _selection_view() -> Dictionary:
	if GameState.game_code.is_empty():
		return {}
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return {}
	var value = data.get("film_choice", {})
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var choice: Dictionary = value
	return choice


func get_selection() -> Dictionary:
	var choice := _selection_view()
	if choice.is_empty():
		return {}
	return choice.duplicate(true)


func has_selection() -> bool:
	return not _selection_view().is_empty()


func get_phase() -> String:
	return str(_selection_view().get("phase", ""))


func is_finished() -> bool:
	return get_phase() == PHASE_FINISHED


func get_order() -> Array[String]:
	return _string_array(_selection_view().get("order", []))


func get_films_ids() -> Array[String]:
	return _string_array(_selection_view().get("films", []))


func get_remaining_film_ids() -> Array[String]:
	return _string_array(_selection_view().get("remaining", []))


func get_turn_index() -> int:
	return int(_selection_view().get("turn_index", 0))


func get_current_player_id() -> String:
	var choice := _selection_view()
	if choice.is_empty() or str(choice.get("phase", "")) != PHASE_CHOOSING:
		return ""
	var order := _string_array(choice.get("order", []))
	var turn_index := int(choice.get("turn_index", 0))
	if turn_index < 0 or turn_index >= order.size():
		return ""
	return order[turn_index]


func get_turn_deadline() -> float:
	var choice := _selection_view()
	if choice.is_empty() or str(choice.get("phase", "")) != PHASE_CHOOSING:
		return 0.0
	return float(choice.get("turn_deadline", 0.0))


func get_turn_time_left() -> float:
	var deadline := get_turn_deadline()
	if deadline <= 0.0:
		return 0.0
	return maxf(deadline - GameState.now(), 0.0)


func is_turn_time_up() -> bool:
	if get_phase() != PHASE_CHOOSING:
		return false
	var deadline := get_turn_deadline()
	if deadline <= 0.0:
		return false
	return GameState.now() >= deadline


func pause_turn_for_rules() -> bool:
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"pause_turn_for_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return false
	var choice: Dictionary = choice_value
	if str(choice.get("phase", "")) != PHASE_CHOOSING:
		return false
	var deadline := float(choice.get("turn_deadline", 0.0))
	if deadline <= 0.0:
		deadline = float(choice.get("created_at", 0.0)) + TURN_SECONDS
	var target := GameState.now() + RULES_PAUSE + TURN_SECONDS
	if target <= deadline:
		return true
	choice["turn_deadline"] = target
	data["film_choice"] = choice
	return GameState.save_session(data)


func anchor_turn_after_rules() -> bool:
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"anchor_turn_after_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return false
	var choice: Dictionary = choice_value
	if str(choice.get("phase", "")) != PHASE_CHOOSING:
		return false
	choice["turn_deadline"] = GameState.now() + TURN_SECONDS
	data["film_choice"] = choice
	return GameState.save_session(data)


func get_excluded_events() -> Array:
	var value = _selection_view().get("excluded", [])
	if typeof(value) != TYPE_ARRAY:
		return []
	var events: Array = value
	return events.duplicate(true)


func get_finished_at() -> float:
	return float(_selection_view().get("finished_at", 0.0))


func _load_active_film_ids() -> Array[String]:
	return GameState.get_active_film_ids()


func _round1_used_films(data: Dictionary) -> Dictionary:
	var used: Dictionary = {}
	var history_value = data.get("round_history", {})
	if typeof(history_value) != TYPE_DICTIONARY:
		return used
	var history: Dictionary = history_value
	var entry_value = history.get("1", {})
	if typeof(entry_value) != TYPE_DICTIONARY:
		return used
	var entry: Dictionary = entry_value
	var rounds_value = entry.get("film_rounds", [])
	if typeof(rounds_value) != TYPE_ARRAY:
		return used
	var rounds: Array = rounds_value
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
			if not film_id.is_empty():
				used[film_id] = true
	return used


func _build_turn_order(
	players: Array, points: Dictionary
) -> Array[String]:
	var groups: Dictionary = {}
	for player_value in players:
		var player_id := str(player_value)
		var player_points := int(points.get(player_id, 0))
		if not groups.has(player_points):
			groups[player_points] = []
		var group_value = groups[player_points]
		var group: Array = group_value
		group.append(player_id)

	var point_values: Array = groups.keys()
	point_values.sort()
	var order: Array[String] = []
	for points_value in point_values:
		var group: Array = groups[points_value]
		group.shuffle()
		for player_value in group:
			order.append(str(player_value))
	return order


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

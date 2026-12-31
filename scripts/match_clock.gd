extends Node

const ACTORS_PATH := "res://actors.json"
const SESSIONS_DIR := "user://sessions"

const TICK_INTERVAL := 0.2
const DRAFT_SECONDS := 15.0
const GAME_SECONDS := 60.0
const RULES_PAUSE := 5.0
const FEMALE_ONLY_STEP := 6
const CHOICE_COUNT := 3
const SLOT_COUNT := 3

var _clock_elapsed := 0.0
var _actor_pool: Array[Dictionary] = []


func _ready() -> void:
	randomize()


func _process(delta: float) -> void:
	if GameState.is_remote() or GameState.game_code.is_empty():
		return
	_clock_elapsed += delta
	if _clock_elapsed < TICK_INTERVAL:
		return
	_clock_elapsed = 0.0
	_tick()


func begin_draft() -> bool:
	if GameState.is_remote():
		if not _can_draft():
			return false
		return await GameState.send_remote_command("begin_draft", {})
	if not _can_draft():
		return false
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty() or data.get("started") != true:
		return false

	var states := _draft_states(data)
	var stored = states.get(GameState.participant_id, {})
	if typeof(stored) == TYPE_DICTIONARY:
		var state: Dictionary = stored
		if not state.is_empty():
			return true

	if _load_actor_pool().size() < GameState.get_round_deck_size():
		return false

	states[GameState.participant_id] = {
		"deck": [],
		"choices": _make_choices([], GameState.participant_id),
		"deadline": GameState.now() + DRAFT_SECONDS,
		"done": false,
	}
	data["draft_state"] = states
	return GameState.save_session(data)


func pick_draft_actor(actor_id: String) -> bool:
	if GameState.is_remote():
		if not _can_draft() or actor_id.is_empty():
			return false
		return await GameState.send_remote_command(
			"pick_draft_actor", {"actor_id": actor_id}
		)
	if not _can_draft() or actor_id.is_empty():
		return false
	var data := GameState.get_session(GameState.game_code)
	var states := _draft_states(data)
	var stored = states.get(GameState.participant_id, {})
	if data.is_empty() or typeof(stored) != TYPE_DICTIONARY:
		return false
	var state: Dictionary = stored
	if state.is_empty() or state.get("done") == true:
		return false

	var deadline := float(state.get("deadline", 0.0))
	if deadline > 0.0 and GameState.now() > deadline:
		return false

	var choices := _string_array(state.get("choices", []))
	if not choices.has(actor_id):
		return false

	_pick_into_state(data, GameState.participant_id, state, actor_id)
	states[GameState.participant_id] = state
	data["draft_state"] = states
	return GameState.save_session(data)


func _draft_state_view() -> Dictionary:
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return {}
	var states := _draft_states(data)
	var stored = states.get(GameState.participant_id, {})
	if typeof(stored) != TYPE_DICTIONARY:
		return {}
	var state: Dictionary = stored
	return state


func get_draft_state() -> Dictionary:
	var state := _draft_state_view()
	if state.is_empty():
		return {}
	return state.duplicate(true)


func get_draft_time_left() -> float:
	var state := _draft_state_view()
	if state.is_empty() or state.get("done") == true:
		return 0.0
	var deadline := float(state.get("deadline", 0.0))
	if deadline <= 0.0:
		return 0.0
	return maxf(deadline - GameState.now(), 0.0)


func get_my_deck_ids() -> Array[String]:
	var result: Array[String] = []
	var data := GameState.get_session_view(GameState.game_code)
	if not data.is_empty():
		var participant := _find_participant(data, GameState.participant_id)
		if not participant.is_empty():
			result = _string_array(participant.get("deck", []))
		if result.is_empty():
			var states := _draft_states(data)
			var stored = states.get(GameState.participant_id, {})
			if typeof(stored) == TYPE_DICTIONARY:
				var state: Dictionary = stored
				result = _string_array(state.get("deck", []))
	if not result.is_empty():
		return result

	for actor in GameState.deck:
		var actor_id := str(actor.get("id", ""))
		if not actor_id.is_empty():
			result.append(actor_id)
	return result


func save_film_progress(
	round_number: int, slot_ids: Array[String]
) -> bool:
	if round_number < 1 or round_number > GameState.get_round_film_count():
		return false
	if slot_ids.size() != SLOT_COUNT:
		return false
	if GameState.participant_id.is_empty():
		return false
	if is_film_time_up():
		return false
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"save_film_progress",
			{"round": round_number, "slot_ids": slot_ids},
		)

	var clean: Array[String] = []
	for slot_id in slot_ids:
		clean.append(slot_id)

	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false

	var progress := _film_progress(data)
	var player_key := GameState.participant_id
	var player_progress: Dictionary = {}
	var stored_player = progress.get(player_key, {})
	if typeof(stored_player) == TYPE_DICTIONARY:
		player_progress = stored_player
	player_progress[str(round_number)] = clean
	progress[player_key] = player_progress
	data["film_progress"] = progress
	return GameState.save_session(data)


func get_film_progress(round_number: int) -> Array[String]:
	var result: Array[String] = []
	for _index in range(SLOT_COUNT):
		result.append("")
	if round_number < 1 or round_number > GameState.get_round_film_count():
		return result
	if GameState.participant_id.is_empty():
		return result

	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return result

	var progress := _film_progress(data)
	var stored_player = progress.get(GameState.participant_id, {})
	if typeof(stored_player) != TYPE_DICTIONARY:
		return result
	var player_progress: Dictionary = stored_player
	var slots := _string_array(player_progress.get(str(round_number), []))
	for i in range(mini(slots.size(), SLOT_COUNT)):
		result[i] = slots[i]
	return result


func get_film_time_left() -> float:
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty() or not _has_film_rounds(data):
		return 0.0
	var deadline := _film_deadline(data)
	if deadline <= 0.0:
		return 0.0
	return maxf(deadline - GameState.now(), 0.0)


func is_film_time_up() -> bool:
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty() or not _has_film_rounds(data):
		return false
	var deadline := _film_deadline(data)
	if deadline <= 0.0:
		return false
	return GameState.now() >= deadline


func pause_film_clock_for_rules() -> bool:
	if GameState.game_code.is_empty():
		return false
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"pause_film_clock_for_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty() or not _has_film_rounds(data):
		return false
	var current := _film_deadline(data)
	if current <= 0.0:
		return false
	var target := GameState.now() + RULES_PAUSE + GAME_SECONDS
	if target <= current:
		return true
	data["film_rules_pause"] = (
		float(data.get("film_rules_pause", 0.0)) + (target - current)
	)
	return GameState.save_session(data)


func anchor_film_clock_after_rules() -> bool:
	if GameState.game_code.is_empty():
		return false
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"anchor_film_clock_after_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty() or not _has_film_rounds(data):
		return false
	var assigned_at := float(data.get("films_assigned_at", 0.0))
	if assigned_at <= 0.0:
		return false
	var target := GameState.now() + GAME_SECONDS
	data["film_rules_pause"] = maxf(
		target - assigned_at - GAME_SECONDS, 0.0
	)
	return GameState.save_session(data)


func _film_deadline(data: Dictionary) -> float:
	var assigned_at := float(data.get("films_assigned_at", 0.0))
	if assigned_at <= 0.0:
		return 0.0
	return (
		assigned_at + GAME_SECONDS + float(data.get("film_rules_pause", 0.0))
	)


func restart_match() -> bool:
	if GameState.game_code.is_empty():
		return false
	if GameState.participant_id.is_empty():
		return false
	if GameState.is_remote():
		return await GameState.send_remote_command("restart_match", {})

	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	if _find_participant(data, GameState.participant_id).is_empty():
		return false

	data["started"] = false
	for key in [
		"started_at",
		"film_rounds",
		"films_assigned_at",
		"voting",
		"draft_state",
		"film_progress",
		"rules_shown",
		"film_rules_pause",
		"current_round",
		"round_history",
		"film_choice",
	]:
		data.erase(key)

	var participants_value = data.get("participants", [])
	if typeof(participants_value) == TYPE_ARRAY:
		var participants: Array = participants_value
		for item in participants:
			if typeof(item) != TYPE_DICTIONARY:
				continue
			var participant: Dictionary = item
			participant["drafted"] = false
			participant["films_done"] = 0
			participant.erase("deck")
		data["participants"] = participants

	if not GameState.save_session(data):
		return false

	_clear_sidecars(GameState.game_code)
	GameState.deck.clear()
	GameState.film = {}
	return true


func _tick() -> void:
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty() or data.get("started") != true:
		return

	var changed := _tick_drafts(data)
	if changed:
		GameState.save_session(data)

	if not _has_film_rounds(data):
		_ensure_film_rounds()

	data = GameState.get_session(GameState.game_code)
	if data.is_empty():
		return
	_tick_films(data)


func _tick_drafts(data: Dictionary) -> bool:
	if _has_film_rounds(data):
		return false

	var round_number := _data_round(data)
	var deck_size := GameState.get_round_deck_size(round_number)
	var manual_picks := GameState.get_round_manual_picks(round_number)
	var states := _draft_states(data)
	var now := GameState.now()
	var changed := false

	for key in states.keys():
		var stored = states[key]
		if typeof(stored) != TYPE_DICTIONARY:
			continue
		var state: Dictionary = stored
		if state.get("done") == true:
			continue

		var deadline := float(state.get("deadline", 0.0))
		if deadline > 0.0 and now < deadline:
			continue

		var deck := _string_array(state.get("deck", []))
		var choices := _string_array(state.get("choices", []))
		if choices.is_empty():
			if deck.size() >= deck_size:
				state["done"] = true
				state["choices"] = []
				state["deadline"] = 0.0
				state["deck"] = deck
				_mark_drafted(data, str(key), deck)
			elif deck.size() >= manual_picks:
				# Manual picks are done; finish with the random actors.
				_pick_into_state(data, str(key), state, "")
			else:
				state["choices"] = _make_choices(deck, str(key))
				state["deadline"] = now + DRAFT_SECONDS
			states[key] = state
			changed = true
			continue

		var picked: String = choices[randi() % choices.size()]
		_pick_into_state(data, str(key), state, picked)
		states[key] = state
		changed = true

	if changed:
		data["draft_state"] = states
	return changed


func _tick_films(data: Dictionary) -> void:
	if not is_film_time_up():
		return

	var rounds := _film_rounds(data)
	var film_count := GameState.get_round_film_count(_data_round(data))
	if rounds.size() < film_count:
		return
	var participants_value = data.get("participants", [])
	if typeof(participants_value) != TYPE_ARRAY:
		return

	var participants: Array = participants_value
	var states := _draft_states(data)
	var progress := _film_progress(data)
	var pool_ids := _pool_ids()
	var changed := false

	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue

		var player_id := str(participant.get("id", ""))
		if player_id.is_empty():
			continue
		var films_done := int(participant.get("films_done", 0))
		if films_done >= film_count:
			continue

		var deck := _deck_for_player(participant, states, player_id)
		if deck.is_empty():
			deck = pool_ids
		if deck.is_empty():
			continue

		for round_number in range(maxi(films_done + 1, 1), film_count + 1):
			var film_id := _film_for_player(rounds, round_number, player_id)
			if film_id.is_empty():
				continue
			var slots := _progress_slots(progress, player_id, round_number)
			slots = _fill_slots(slots, deck, pool_ids)
			if not _write_lineup(
				GameState.game_code, round_number, player_id, film_id, slots
			):
				continue
			participant["films_done"] = round_number
			changed = true

	if changed:
		data["participants"] = participants
		GameState.save_session(data)


func _ensure_film_rounds() -> void:
	if GameState.get_current_round(GameState.game_code) == 2:
		return
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty() or data.get("started") != true:
		return
	if _has_film_rounds(data):
		return

	var players_count := 0
	var participants_value = data.get("participants", [])
	if typeof(participants_value) != TYPE_ARRAY:
		return
	var participants: Array = participants_value
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue
		if participant.get("drafted") != true:
			return
		players_count += 1

	if players_count < 2 or players_count % 2 != 0:
		return
	GameState.create_film_rounds()


func _pick_into_state(
	data: Dictionary, player_id: String, state: Dictionary, actor_id: String
) -> void:
	var round_number := _data_round(data)
	var deck_size := GameState.get_round_deck_size(round_number)
	var manual_picks := GameState.get_round_manual_picks(round_number)
	var random_picks := GameState.get_round_random_picks(round_number)
	var deck := _string_array(state.get("deck", []))
	if deck.size() >= deck_size:
		state["done"] = true
		state["choices"] = []
		state["deadline"] = 0.0
		state["deck"] = deck
		_mark_drafted(data, player_id, deck)
		return

	if (
		not actor_id.is_empty()
		and deck.size() < manual_picks
		and not deck.has(actor_id)
	):
		deck.append(actor_id)

	if deck.size() >= manual_picks and random_picks > 0:
		var missing := mini(random_picks, deck_size - deck.size())
		if missing > 0:
			for random_actor_id in _pick_random_actors(
				deck, player_id, missing, round_number
			):
				deck.append(random_actor_id)
	state["deck"] = deck

	if deck.size() >= deck_size:
		state["done"] = true
		state["choices"] = []
		state["deadline"] = 0.0
		_mark_drafted(data, player_id, deck)
		return

	state["done"] = false
	state["choices"] = _make_choices(deck, player_id)
	state["deadline"] = GameState.now() + DRAFT_SECONDS


func _mark_drafted(
	data: Dictionary, player_id: String, deck: Array[String]
) -> void:
	var participants_value = data.get("participants", [])
	if typeof(participants_value) != TYPE_ARRAY:
		return
	var participants: Array = participants_value
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("id", "")) != player_id:
			continue
		participant["drafted"] = true
		participant["deck"] = deck.duplicate()
		data["participants"] = participants
		return


func _make_choices(deck: Array, player_id: String = "") -> Array[String]:
	var result: Array[String] = []
	var round_number := GameState.get_current_round(GameState.game_code)
	var manual_picks := GameState.get_round_manual_picks(round_number)
	var excluded: Dictionary = {}
	for actor_id in deck:
		excluded[str(actor_id)] = true

	if not player_id.is_empty():
		var history_excluded := _excluded_for_player(player_id, round_number)
		for actor_id in history_excluded.keys():
			excluded[actor_id] = true

	var available: Array[Dictionary] = []
	for actor in _load_actor_pool():
		var actor_id := str(actor.get("id", ""))
		if actor_id.is_empty() or excluded.has(actor_id):
			continue
		available.append(actor)

	# On the 6th draft step (5 actors already in the deck) only actresses
	# are offered; fall back to the full pool if none are left.
	if (
		manual_picks >= FEMALE_ONLY_STEP
		and deck.size() == FEMALE_ONLY_STEP - 1
	):
		var female_available: Array[Dictionary] = []
		for actor in available:
			if str(actor.get("gender", "")) == "female":
				female_available.append(actor)
		if not female_available.is_empty():
			available = female_available

	if available.is_empty():
		return result
	available.shuffle()
	for i in range(mini(CHOICE_COUNT, available.size())):
		result.append(str(available[i].get("id", "")))
	return result


func _excluded_for_player(player_id: String, round_number: int) -> Dictionary:
	var excluded: Dictionary = {}
	if player_id.is_empty():
		return excluded
	for previous_round in range(1, round_number):
		for actor_id in GameState.get_round_player_deck(
			previous_round, player_id
		):
			excluded[actor_id] = true
	return excluded


func _pick_random_actors(
	deck: Array[String],
	player_id: String,
	count: int,
	round_number: int,
) -> Array[String]:
	var result: Array[String] = []
	if count <= 0:
		return result
	var excluded := _excluded_for_player(player_id, round_number)
	for actor_id in deck:
		excluded[str(actor_id)] = true

	var pool := _load_actor_pool()
	var candidates: Array[String] = []
	var fallback: Array[String] = []
	for actor in pool:
		var actor_id := str(actor.get("id", ""))
		if actor_id.is_empty() or excluded.has(actor_id):
			continue
		candidates.append(actor_id)
	# If the eligible pool ever runs dry, allow actors from past rounds
	# (but never someone already in the current deck).
	for actor in pool:
		var actor_id := str(actor.get("id", ""))
		if actor_id.is_empty() or deck.has(actor_id):
			continue
		if candidates.has(actor_id):
			continue
		fallback.append(actor_id)
	candidates.shuffle()
	fallback.shuffle()
	for actor_id in candidates:
		if result.size() >= count:
			break
		result.append(actor_id)
	for actor_id in fallback:
		if result.size() >= count:
			break
		if not result.has(actor_id):
			result.append(actor_id)
	return result


func _fill_slots(
	existing: Array[String], deck: Array[String], fallback: Array[String]
) -> Array[String]:
	var result: Array[String] = []
	for _index in range(SLOT_COUNT):
		result.append("")

	var used: Dictionary = {}
	for i in range(mini(existing.size(), SLOT_COUNT)):
		var actor_id := existing[i]
		if actor_id.is_empty() or used.has(actor_id):
			continue
		if not deck.has(actor_id):
			continue
		result[i] = actor_id
		used[actor_id] = true

	var candidates: Array[String] = []
	for actor_id in deck:
		if not used.has(actor_id) and not candidates.has(actor_id):
			candidates.append(actor_id)
	candidates.shuffle()
	var fallback_candidates: Array[String] = []
	for actor_id in fallback:
		if (
			not used.has(actor_id)
			and not candidates.has(actor_id)
			and not fallback_candidates.has(actor_id)
		):
			fallback_candidates.append(actor_id)
	fallback_candidates.shuffle()
	candidates.append_array(fallback_candidates)

	var candidate_index := 0
	for i in range(SLOT_COUNT):
		if not result[i].is_empty():
			continue
		while candidate_index < candidates.size():
			var candidate := candidates[candidate_index]
			candidate_index += 1
			if used.has(candidate):
				continue
			result[i] = candidate
			used[candidate] = true
			break
	return result


func _write_lineup(
	code: String,
	round_number: int,
	player_id: String,
	film_id: String,
	actor_ids: Array[String],
) -> bool:
	if actor_ids.size() != SLOT_COUNT:
		return false
	var prefix := GameState.get_sidecar_prefix(
		code, GameState.get_current_round(code)
	)
	var path := "%s/%s.lineup.%d.%s.json" % [
		SESSIONS_DIR,
		prefix,
		round_number,
		player_id,
	]
	return _write_json(
		path,
		{
			"round": round_number,
			"film": film_id,
			"player": player_id,
			"actors": actor_ids,
		},
	)


func _film_for_player(
	rounds: Array, round_number: int, player_id: String
) -> String:
	var index := round_number - 1
	if index < 0 or index >= rounds.size():
		return ""
	var round_value = rounds[index]
	if typeof(round_value) != TYPE_DICTIONARY:
		return ""
	var round_data: Dictionary = round_value
	var pairs_value = round_data.get("pairs", [])
	if typeof(pairs_value) != TYPE_ARRAY:
		return ""

	var pairs: Array = pairs_value
	for pair_value in pairs:
		if typeof(pair_value) != TYPE_DICTIONARY:
			continue
		var pair: Dictionary = pair_value
		var players_value = pair.get("players", [])
		if typeof(players_value) != TYPE_ARRAY:
			continue
		var players: Array = players_value
		if players.has(player_id):
			return str(pair.get("film", ""))
	return ""


func _deck_for_player(
	participant: Dictionary, states: Dictionary, player_id: String
) -> Array[String]:
	var result := _string_array(participant.get("deck", []))
	if not result.is_empty():
		return result
	var stored = states.get(player_id, {})
	if typeof(stored) != TYPE_DICTIONARY:
		return result
	var state: Dictionary = stored
	return _string_array(state.get("deck", []))


func _progress_slots(
	progress: Dictionary, player_id: String, round_number: int
) -> Array[String]:
	var result: Array[String] = []
	for _index in range(SLOT_COUNT):
		result.append("")

	var stored_player = progress.get(player_id, {})
	if typeof(stored_player) != TYPE_DICTIONARY:
		return result
	var player_progress: Dictionary = stored_player
	var slots := _string_array(player_progress.get(str(round_number), []))
	for i in range(mini(slots.size(), SLOT_COUNT)):
		result[i] = slots[i]
	return result


func _find_participant(data: Dictionary, player_id: String) -> Dictionary:
	if player_id.is_empty():
		return {}
	var value = data.get("participants", [])
	if typeof(value) != TYPE_ARRAY:
		return {}
	var participants: Array = value
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("id", "")) == player_id:
			return participant
	return {}


func _can_draft() -> bool:
	if GameState.game_code.is_empty():
		return false
	if GameState.participant_id.is_empty():
		return false
	return GameState.role != GameState.ROLE_GUEST


func _draft_states(data: Dictionary) -> Dictionary:
	var value = data.get("draft_state", {})
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var states: Dictionary = value
	return states


func _film_progress(data: Dictionary) -> Dictionary:
	var value = data.get("film_progress", {})
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var progress: Dictionary = value
	return progress


func _film_rounds(data: Dictionary) -> Array:
	var value = data.get("film_rounds", [])
	if typeof(value) != TYPE_ARRAY:
		return []
	return value


func _has_film_rounds(data: Dictionary) -> bool:
	return (
		_film_rounds(data).size()
		>= GameState.get_round_film_count(_data_round(data))
	)


func _data_round(data: Dictionary) -> int:
	return clampi(int(data.get("current_round", 1)), 1, GameState.MATCH_ROUNDS)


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


func _load_actor_pool() -> Array[Dictionary]:
	if not _actor_pool.is_empty():
		return _actor_pool
	_actor_pool = GameState.get_actor_pool()
	return _actor_pool


func _pool_ids() -> Array[String]:
	var result: Array[String] = []
	for actor in _load_actor_pool():
		var actor_id := str(actor.get("id", ""))
		if not actor_id.is_empty():
			result.append(actor_id)
	return result


func _read_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	var data: Dictionary = parsed
	return data


func _write_json(path: String, data: Dictionary) -> bool:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(data))
	file.close()
	return true


func _clear_sidecars(code: String) -> void:
	var dir_path := ProjectSettings.globalize_path(SESSIONS_DIR)
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	var prefixes: Array[String] = []
	for round_number in range(1, GameState.MATCH_ROUNDS + 1):
		var prefix := GameState.get_sidecar_prefix(code, round_number)
		prefixes.append(prefix + ".lineup.")
		prefixes.append(prefix + ".vote.")
	for file_name in dir.get_files():
		for prefix in prefixes:
			if file_name.begins_with(prefix):
				DirAccess.remove_absolute(dir_path + "/" + file_name)
				break

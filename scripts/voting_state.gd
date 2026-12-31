extends Node

const SESSIONS_DIR := "user://sessions"

const VOTING_PHASE_VOTING := "voting"
const VOTING_PHASE_RESULTS := "results"
const VOTING_PHASE_FINISHED := "finished"

const VOTE_SECONDS := 15.0
const RESULTS_SECONDS := 4.0
const RULES_PAUSE := 5.0
const TICK_INTERVAL := 0.2
const FILM_POINTS_ROUND_1 := 1000
const FILM_POINTS_ROUND_2 := 2000
const FILM_POINTS_ROUND_3 := 3000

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

	var voting := _voting_view()
	if voting.is_empty():
		if (
			GameState.has_film_rounds(GameState.game_code)
			and GameState.all_players_finished_films(
				GameState.game_code
			)
		):
			create_voting()
		return

	var phase := str(voting.get("phase", ""))
	if phase == VOTING_PHASE_VOTING:
		var index := int(voting.get("index", 0))
		if all_votes_cast(index) or is_vote_time_up():
			publish_voting_results()
		return

	if phase == VOTING_PHASE_FINISHED:
		_tick_round_transition()
		return

	if phase != VOTING_PHASE_RESULTS:
		return
	var results_at := float(voting.get("results_at", 0.0))
	if results_at <= 0.0:
		results_at = GameState.now()
	if GameState.now() >= results_at + RESULTS_SECONDS:
		advance_voting()


func _tick_round_transition() -> void:
	if not GameState.is_host:
		return
	if GameState.get_current_round(GameState.game_code) >= GameState.MATCH_ROUNDS:
		return
	var deadline := get_round_transition_deadline()
	if deadline <= 0.0:
		return
	if GameState.now() < deadline:
		return
	GameState.start_next_round()


func get_round_transition_deadline() -> float:
	if GameState.get_current_round(GameState.game_code) >= GameState.MATCH_ROUNDS:
		return 0.0
	var voting := _voting_view()
	if str(voting.get("phase", "")) != VOTING_PHASE_FINISHED:
		return 0.0
	var finished_at := float(voting.get("finished_at", 0.0))
	if finished_at <= 0.0:
		return 0.0
	return finished_at + GameState.ROUND_TRANSITION_DELAY


func create_voting() -> bool:
	if GameState.is_remote():
		return false
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false

	var existing = data.get("voting", {})
	if (
		typeof(existing) == TYPE_DICTIONARY
		and not (existing as Dictionary).is_empty()
	):
		return true

	if not GameState.all_players_finished_films(GameState.game_code):
		return false

	var items := _build_voting_items()
	var phase := VOTING_PHASE_VOTING
	if items.is_empty():
		phase = VOTING_PHASE_FINISHED

	var now := GameState.now()
	var deadline := 0.0
	if phase == VOTING_PHASE_VOTING:
		deadline = now + VOTE_SECONDS

	var match_round := GameState.get_current_round(GameState.game_code)
	data["voting"] = {
		"index": 0,
		"phase": phase,
		"match_round": match_round,
		"items": items,
		"results": {},
		"created_at": now,
		"vote_deadline": deadline,
	}
	return GameState.save_session(data)


func _voting_view() -> Dictionary:
	var data := GameState.get_session_view(GameState.game_code)
	if data.is_empty():
		return {}
	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return {}
	var voting: Dictionary = voting_value
	return voting


func get_voting() -> Dictionary:
	var voting := _voting_view()
	if voting.is_empty():
		return {}
	return voting.duplicate(true)


func has_voting() -> bool:
	return not _voting_view().is_empty()


func get_voting_index() -> int:
	return int(_voting_view().get("index", 0))


func get_voting_phase() -> String:
	return str(_voting_view().get("phase", ""))


func get_vote_deadline() -> float:
	var voting := _voting_view()
	if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
		return 0.0
	var deadline := float(voting.get("vote_deadline", 0.0))
	if deadline <= 0.0:
		var created_at := float(voting.get("created_at", 0.0))
		deadline = created_at + VOTE_SECONDS
	return deadline


func pause_vote_for_rules() -> bool:
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"pause_vote_for_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return false
	var voting: Dictionary = voting_value
	if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
		return false

	var deadline := float(voting.get("vote_deadline", 0.0))
	if deadline <= 0.0:
		var created_at := float(voting.get("created_at", 0.0))
		deadline = created_at + VOTE_SECONDS
	var target := GameState.now() + RULES_PAUSE + VOTE_SECONDS
	if target <= deadline:
		return true

	voting["vote_deadline"] = target
	data["voting"] = voting
	return GameState.save_session(data)


func anchor_vote_after_rules() -> bool:
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"anchor_vote_after_rules", {}
		)
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false
	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return false
	var voting: Dictionary = voting_value
	if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
		return false
	voting["vote_deadline"] = GameState.now() + VOTE_SECONDS
	data["voting"] = voting
	return GameState.save_session(data)


func get_vote_time_left() -> float:
	var deadline := get_vote_deadline()
	if deadline <= 0.0:
		return 0.0
	return maxf(deadline - GameState.now(), 0.0)


func is_vote_time_up() -> bool:
	if get_voting_phase() != VOTING_PHASE_VOTING:
		return false
	return get_vote_time_left() <= 0.0


func _voting_item_view(index: int) -> Dictionary:
	var voting := _voting_view()
	var items_value = voting.get("items", [])
	if typeof(items_value) != TYPE_ARRAY:
		return {}
	var items: Array = items_value
	if index < 0 or index >= items.size():
		return {}

	var item_value = items[index]
	if typeof(item_value) != TYPE_DICTIONARY:
		return {}
	var item: Dictionary = item_value
	return item


func get_voting_item(index: int) -> Dictionary:
	var item := _voting_item_view(index)
	if item.is_empty():
		return {}
	return item.duplicate(true)


func get_voting_voter_ids(index: int) -> Array[String]:
	var result: Array[String] = []
	var item := _voting_item_view(index)
	if item.is_empty():
		return result

	var authors := _voting_authors(item)
	for participant in GameState.get_participants(GameState.game_code):
		var participant_key := str(participant.get("id", ""))
		if participant_key.is_empty() or authors.has(participant_key):
			continue
		result.append(participant_key)
	return result


func has_voted(index: int) -> bool:
	if GameState.participant_id.is_empty():
		return false
	if GameState.is_remote():
		return GameState.get_my_vote(index) >= 0
	return FileAccess.file_exists(
		_vote_path(GameState.game_code, index, GameState.participant_id)
	)


func get_vote(index: int, voter_id: String) -> int:
	if voter_id.is_empty():
		return -1
	if GameState.is_remote():
		if voter_id != GameState.participant_id:
			return -1
		return GameState.get_my_vote(index)
	var data := _read_json(_vote_path(GameState.game_code, index, voter_id))
	if data.is_empty():
		return -1
	return int(data.get("choice", -1))


func save_vote(index: int, choice: int) -> bool:
	if not _can_vote(index, choice):
		return false
	if GameState.is_remote():
		return await GameState.send_remote_command(
			"save_vote", {"index": index, "choice": choice}
		)
	if has_voted(index):
		return true
	return _write_json(
		_vote_path(GameState.game_code, index, GameState.participant_id),
		{
			"index": index,
			"choice": choice,
			"voter": GameState.participant_id,
		},
	)


func all_votes_cast(index: int) -> bool:
	for voter_id in get_voting_voter_ids(index):
		if get_vote(index, voter_id) < 0:
			return false
	return true


func publish_voting_results() -> bool:
	if GameState.is_remote():
		return false
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false

	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return false
	var voting: Dictionary = voting_value
	if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
		return false

	var index := int(voting.get("index", 0))
	if not all_votes_cast(index) and not is_vote_time_up():
		return false

	var results_value = voting.get("results", {})
	var results: Dictionary = {}
	if typeof(results_value) == TYPE_DICTIONARY:
		results = results_value
	results[str(index)] = _count_votes(index)
	voting["results"] = results
	voting["phase"] = VOTING_PHASE_RESULTS
	voting["results_at"] = GameState.now()
	data["voting"] = voting
	return GameState.save_session(data)


func advance_voting() -> bool:
	if GameState.is_remote():
		return false
	var data := GameState.get_session(GameState.game_code)
	if data.is_empty():
		return false

	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return false
	var voting: Dictionary = voting_value
	if str(voting.get("phase", "")) != VOTING_PHASE_RESULTS:
		return false

	var items_value = voting.get("items", [])
	if typeof(items_value) != TYPE_ARRAY:
		return false
	var items: Array = items_value
	var index := int(voting.get("index", 0))

	if index + 1 >= items.size():
		voting["phase"] = VOTING_PHASE_FINISHED
		voting["finished_at"] = GameState.now()
	else:
		voting["index"] = index + 1
		voting["phase"] = VOTING_PHASE_VOTING
		voting["vote_deadline"] = GameState.now() + VOTE_SECONDS

	data["voting"] = voting
	return GameState.save_session(data)


func get_voting_result(index: int) -> Dictionary:
	var voting := _voting_view()
	var results_value = voting.get("results", {})
	if typeof(results_value) != TYPE_DICTIONARY:
		return {}
	var results: Dictionary = results_value
	var result_value = results.get(str(index), {})
	if typeof(result_value) != TYPE_DICTIONARY:
		return {}
	var result: Dictionary = result_value
	return result.duplicate(true)


func get_voting_item_points(index: int) -> Array[int]:
	var points: Array[int] = [0, 0]
	var voting := _voting_view()
	var items := _voting_items(voting)
	if index < 0 or index >= items.size():
		return points
	var item_value = items[index]
	if typeof(item_value) != TYPE_DICTIONARY:
		return points
	var results_value = voting.get("results", {})
	var results: Dictionary = {}
	if typeof(results_value) == TYPE_DICTIONARY:
		results = results_value
	var result_value = results.get(str(index), {})
	if typeof(result_value) != TYPE_DICTIONARY:
		return points
	var item: Dictionary = item_value
	var result: Dictionary = result_value
	var fallback_round := int(
		voting.get("match_round", GameState.get_current_round(GameState.game_code))
	)
	return _points_for_item(item, result, fallback_round)


func get_film_points_pool(match_round: int) -> int:
	var pool := GameState.get_round_points(match_round)
	if pool > 0:
		return pool
	if match_round >= 3:
		return FILM_POINTS_ROUND_3
	if match_round == 2:
		return FILM_POINTS_ROUND_2
	return FILM_POINTS_ROUND_1


func _points_for_item(
	item: Dictionary, result: Dictionary, fallback_match_round: int = 1
) -> Array[int]:
	var points: Array[int] = [0, 0]
	var counts := _result_counts(result)
	var total := counts[0] + counts[1]
	var entries := _voting_entries(item)
	var match_round := int(item.get("match_round", fallback_match_round))
	var pool := get_film_points_pool(match_round)

	for entry_index in range(mini(entries.size(), points.size())):
		var entry_value = entries[entry_index]
		if typeof(entry_value) != TYPE_DICTIONARY:
			continue
		var film_points := int(float(pool) / 2.0)
		if total > 0:
			film_points = ceili(
				float(counts[entry_index]) * float(pool) / float(total)
			)
		points[entry_index] = film_points
	return points


func get_player_points() -> Dictionary:
	return _points_from_voting(
		_voting_view(), GameState.get_current_round(GameState.game_code)
	)


func get_player_points_for_round(round_number: int) -> Dictionary:
	if round_number < 1 or round_number > GameState.MATCH_ROUNDS:
		return _zero_points()
	var current_round := GameState.get_current_round(GameState.game_code)
	if round_number == current_round:
		return _points_from_voting(_voting_view(), round_number)
	if round_number > current_round:
		return _zero_points()
	var archive := GameState.get_round_history(
		GameState.game_code, round_number
	)
	if archive.is_empty():
		return _zero_points()
	var voting_value = archive.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return _zero_points()
	var voting: Dictionary = voting_value
	return _points_from_voting(voting, round_number)


func get_player_points_total() -> Dictionary:
	var total := _zero_points()
	var current_round := GameState.get_current_round(GameState.game_code)
	for round_number in range(1, current_round + 1):
		var round_points := get_player_points_for_round(round_number)
		for player_id in total.keys():
			total[player_id] = (
				int(total[player_id]) + int(round_points.get(player_id, 0))
			)
	return total


func _zero_points() -> Dictionary:
	var points: Dictionary = {}
	for participant in GameState.get_participants(GameState.game_code):
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue
		var participant_key := str(participant.get("id", ""))
		if not participant_key.is_empty():
			points[participant_key] = 0
	return points


func _points_from_voting(
	voting: Dictionary, fallback_match_round: int = 1
) -> Dictionary:
	var points := _zero_points()
	if voting.is_empty():
		return points

	var voting_round := int(voting.get("match_round", fallback_match_round))
	var items := _voting_items(voting)
	var results_value = voting.get("results", {})
	var results: Dictionary = {}
	if typeof(results_value) == TYPE_DICTIONARY:
		results = results_value

	for index in range(items.size()):
		var item_value = items[index]
		if typeof(item_value) != TYPE_DICTIONARY:
			continue
		var item: Dictionary = item_value
		var result_value = results.get(str(index), {})
		if typeof(result_value) != TYPE_DICTIONARY:
			continue
		var result: Dictionary = result_value
		var item_points := _points_for_item(item, result, voting_round)
		var entries := _voting_entries(item)

		for entry_index in range(mini(entries.size(), 2)):
			var entry_value = entries[entry_index]
			if typeof(entry_value) != TYPE_DICTIONARY:
				continue
			var entry: Dictionary = entry_value
			var player_id := str(entry.get("player", ""))
			if not points.has(player_id):
				continue
			points[player_id] = (
				int(points[player_id]) + item_points[entry_index]
			)
	return points


func _build_voting_items() -> Array:
	var items: Array = []
	var rounds := GameState.get_film_rounds(GameState.game_code)
	var match_round := GameState.get_current_round(GameState.game_code)

	for round_index in range(rounds.size()):
		var round_value = rounds[round_index]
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
			var players_value = pair.get("players", [])
			if film_id.is_empty() or typeof(players_value) != TYPE_ARRAY:
				continue
			var players: Array = players_value

			var pair_players: Array[String] = []
			for player_value in players:
				pair_players.append(str(player_value))

			var entries: Array = []
			for player_id in pair_players:
				var actors := GameState.get_film_lineup(
					GameState.game_code, round_index + 1, player_id
				)
				if actors.size() != 3:
					continue
				entries.append({"player": player_id, "actors": actors})

			if entries.size() != 2:
				continue

			items.append(
				{
					"film": film_id,
					"round": round_index + 1,
					"match_round": match_round,
					"players": pair_players,
					"entries": entries,
				}
			)
	return items


func _voting_items(voting: Dictionary) -> Array:
	var items_value = voting.get("items", [])
	if typeof(items_value) != TYPE_ARRAY:
		return []
	return items_value


func _voting_entries(item: Dictionary) -> Array:
	var entries_value = item.get("entries", [])
	if typeof(entries_value) != TYPE_ARRAY:
		return []
	return entries_value


func _result_counts(result: Dictionary) -> Array[int]:
	var counts: Array[int] = [0, 0]
	var votes_value = result.get("votes", [])
	if typeof(votes_value) != TYPE_ARRAY:
		return counts
	var votes: Array = votes_value
	for i in range(mini(votes.size(), counts.size())):
		counts[i] = int(votes[i])
	return counts


func _voting_authors(item: Dictionary) -> Dictionary:
	var authors: Dictionary = {}
	var players_value = item.get("players", [])
	if typeof(players_value) != TYPE_ARRAY:
		return authors
	var players: Array = players_value
	for player_value in players:
		authors[str(player_value)] = true
	return authors


func _can_vote(index: int, choice: int) -> bool:
	var voting := _voting_view()
	if (
		GameState.participant_id.is_empty()
		or choice < 0
		or choice > 1
		or voting.is_empty()
		or str(voting.get("phase", "")) != VOTING_PHASE_VOTING
		or int(voting.get("index", 0)) != index
		or is_vote_time_up()
	):
		return false

	var item := _voting_item_view(index)
	if item.is_empty():
		return false
	return not _voting_authors(item).has(GameState.participant_id)


func _count_votes(index: int) -> Dictionary:
	var counts: Array[int] = [0, 0]
	for voter_id in get_voting_voter_ids(index):
		var choice := get_vote(index, voter_id)
		if choice == 0 or choice == 1:
			counts[choice] += 1

	var winner := -1
	if counts[0] > counts[1]:
		winner = 0
	elif counts[1] > counts[0]:
		winner = 1

	return {
		"votes": counts,
		"winner": winner,
		"voters": counts[0] + counts[1],
	}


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


func _vote_path(code: String, index: int, voter_id: String) -> String:
	var prefix := GameState.get_sidecar_prefix(
		code, GameState.get_current_round(code)
	)
	return "%s/%s.vote.%d.%s.json" % [SESSIONS_DIR, prefix, index, voter_id]

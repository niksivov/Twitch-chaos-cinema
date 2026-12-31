extends Node

const Loc = preload("res://scripts/localization.gd")
const RemoteBackendScript = preload("res://scripts/remote_backend.gd")

const SESSIONS_DIR := "user://sessions"
const ACTORS_PATH := "res://actors.json"
const FILMS_PATH := "res://films.json"
const CATALOG_OK := 0
const CATALOG_OPEN_FAILED := 1
const CATALOG_CORRUPTED := 2
const CATALOG_NO_LIST := 3
const CODE_LENGTH := 4
const CODE_CHARS := "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
const PARTICIPANT_ID_LENGTH := 12
const MAX_PLAYERS := 16
const MAX_GUESTS := 16
const MATCH_ROUNDS := 3
const ROUND_CONFIGS := {
	1: {
		"deck_size": 7,
		"manual_picks": 7,
		"random_picks": 0,
		"films": 2,
		"points": 1000,
	},
	2: {
		"deck_size": 7,
		"manual_picks": 7,
		"random_picks": 0,
		"films": 2,
		"points": 2000,
	},
	3: {
		"deck_size": 4,
		"manual_picks": 2,
		"random_picks": 2,
		"films": 1,
		"points": 3000,
	},
}
const ROUND_TRANSITION_DELAY := 5.0
const ROUND_RUNTIME_KEYS := [
	"film_rounds",
	"films_assigned_at",
	"film_rules_pause",
	"draft_state",
	"film_progress",
	"voting",
	"film_choice",
]
const AVATARS := [
	"avatar1.png",
	"avatar2.png",
	"avatar3.png",
	"avatar4.png",
	"avatar5.png",
	"avatar6.png",
	"avatar7.png",
	"avatar8.png",
	"avatar9.png",
	"avatar10.png",
	"avatar11.png",
	"avatar12.png",
	"avatar13.png",
	"avatar14.png",
	"avatar15.png",
	"avatar16.png",
	"avatar17.png",
	"avatar18.png",
	"avatar19.png",
	"avatar20.png",
	"avatar21.png",
	"avatar22.png",
	"avatar23.png",
	"avatar24.png",
	"avatar25.png",
	"avatar26.png",
	"avatar27.png",
	"avatar28.png",
	"avatar29.png",
	"avatar30.png",
	"avatar31.png",
]

const ROLE_HOST := "host"
const ROLE_PLAYER := "player"
const ROLE_GUEST := "guest"

const LANGUAGE_RU := "ru"
const LANGUAGE_EN := "en"

var deck: Array[Dictionary] = []
var film: Dictionary = {}

var game_code: String = ""
var is_host: bool = false
var player_name: String = ""
var participant_id: String = ""
var role: String = ""
var language: String = LANGUAGE_RU

var _hosted_code: String = ""

# In-process session cache. Entries are validated against a per-session
# revision marker (bumped on every write) plus file mtime and size, so writes
# from other processes (or legacy sessions without a marker) are picked up.
var _session_cache: Dictionary = {}
var _session_cache_sig: Dictionary = {}
var _sessions_abs_dir: String = ""
# Persistent write handles for the session JSON and its revision marker.
# Re-opening a file for writing on every state change is far more expensive
# than rewriting through an already-open handle, and the revision token must
# be flushed on every save so other instances can detect the change.
var _session_handles: Dictionary = {}
var _rev_handles: Dictionary = {}
var _rev_seq: int = 0

# Shared catalog cache (actors.json / films.json), parsed at most once per
# process and reused by every scene and autoload. Treat as read-only.
var _actors_status := -1
var _actors_list: Array[Dictionary] = []
var _actors_by_id: Dictionary = {}
var _actors_by_name: Dictionary = {}
var _actors_pool: Array[Dictionary] = []
var _actors_pool_built := false
var _films_status := -1
var _films_by_id: Dictionary = {}
var _active_film_ids: Array[String] = []

# Remote (web) backend. Null in desktop builds, so every desktop code path
# below behaves exactly as before.
var _remote = null
var _remote_snapshot: Dictionary = {}
var _remote_my_votes: Dictionary = {}
var _remote_rev: int = -1
var _last_error: Dictionary = {}


func _ready() -> void:
	if not OS.has_feature("web"):
		return
	_remote = RemoteBackendScript.new()
	_remote.name = "RemoteBackend"
	add_child(_remote)
	_remote.setup()
	_remote.state_updated.connect(_on_remote_state_updated)
	_remote.session_expired.connect(_on_remote_session_expired)


func is_remote() -> bool:
	return _remote != null


func now() -> float:
	if _remote != null:
		return _remote.server_now()
	return Time.get_unix_time_from_system()


func get_my_vote(index: int) -> int:
	if _remote == null:
		return -1
	return _remote.get_my_vote(index)


func take_last_error() -> Dictionary:
	var err := _last_error
	_last_error = {}
	return err


func has_saved_remote_session() -> bool:
	if _remote == null:
		return false
	return _remote.has_saved_session()


func resume_saved_session() -> bool:
	if _remote == null:
		return false
	var ok: bool = await _remote.resume_saved()
	if not ok:
		var err: Dictionary = _remote.take_last_error()
		if (
			not err.is_empty()
			and str(err.get("key", "")) != "session_expired"
		):
			_last_error = err
		return false
	return true


func send_remote_command(cmd: String, args: Dictionary = {}) -> bool:
	if _remote == null:
		return false
	return await _remote.send_command(cmd, args)


func _on_remote_state_updated() -> void:
	if _remote == null:
		return
	game_code = _remote.get_code()
	participant_id = _remote.get_participant_id()
	role = _remote.get_role()
	is_host = role == ROLE_HOST
	player_name = _remote.get_player_name()
	var remote_language := Loc.normalize_language(_remote.get_language())
	if remote_language != language:
		set_language(remote_language)
	_remote_snapshot = _remote.get_state_view()
	_remote_my_votes = _remote.get_my_votes_view()
	_remote_rev = _remote.get_rev()


func _on_remote_session_expired(key: String) -> void:
	_remote_snapshot = {}
	_remote_my_votes = {}
	_remote_rev = -1
	game_code = ""
	role = ""
	is_host = false
	player_name = ""
	participant_id = ""
	_hosted_code = ""
	deck.clear()
	film = {}
	if not key.is_empty():
		_last_error = {"key": key, "args": []}
	if key == "session_expired" and is_inside_tree():
		var current := get_tree().current_scene
		var current_path := "" if current == null else current.scene_file_path
		if current_path != "res://scenes/registration.tscn":
			SceneTransition.change_scene("res://scenes/registration.tscn")


func create_game(owner_name: String, game_language: String = LANGUAGE_RU) -> String:
	var normalized_name := owner_name.strip_edges()
	if normalized_name.is_empty():
		return ""
	var normalized_language := Loc.normalize_language(game_language)

	if _remote != null:
		var created: bool = await _remote.create_game(
			normalized_name, normalized_language
		)
		if not created:
			_last_error = _remote.take_last_error()
			return ""
		return game_code

	if not _hosted_code.is_empty():
		end_game(_hosted_code)
		_hosted_code = ""

	_ensure_sessions_dir()

	var code := ""
	while code.is_empty() or game_exists(code):
		code = _generate_code()
	_clear_sidecar_files(code)

	var owner_id := _generate_participant_id()
	var session_data := {
		"code": code,
		"owner_name": normalized_name,
		"language": normalized_language,
		"created_at": Time.get_unix_time_from_system(),
		"started": false,
		"participants": [
			{
				"id": owner_id,
				"name": normalized_name,
				"role": ROLE_HOST,
				"avatar": _random_avatar(),
				"drafted": false,
				"films_done": 0,
			},
		],
	}
	if not _write_session(code, session_data):
		push_error("Не удалось сохранить игру %s" % code)
		return ""

	_start_session(code, ROLE_HOST, normalized_name, owner_id)
	_hosted_code = code
	return code


func join_game(
	code: String, participant_name: String, participant_role: String
) -> bool:
	var normalized := _normalize_code(code)
	var normalized_name := participant_name.strip_edges()
	if normalized_name.is_empty():
		return false
	if participant_role != ROLE_PLAYER and participant_role != ROLE_GUEST:
		return false
	if _remote != null:
		var joined: bool = await _remote.join_game(
			normalized, normalized_name, participant_role
		)
		if not joined:
			_last_error = _remote.take_last_error()
			return false
		return true
	if not game_exists(normalized):
		return false
	if participant_role == ROLE_PLAYER:
		if is_game_started(normalized):
			return false
		if is_players_full(normalized):
			return false
	elif is_guests_full(normalized):
		return false
	var new_participant_id := _generate_participant_id()
	if not _append_participant(
		normalized, normalized_name, participant_role, new_participant_id
	):
		push_error("Не удалось добавить участника в игру %s" % normalized)
		return false
	if not _hosted_code.is_empty():
		end_game(_hosted_code)
		_hosted_code = ""
	_start_session(
		normalized, participant_role, normalized_name, new_participant_id
	)
	return true


func get_language(code: String = "") -> String:
	if code.is_empty():
		return language
	var data := get_session_view(code)
	if data.is_empty():
		return LANGUAGE_RU
	return Loc.normalize_language(str(data.get("language", LANGUAGE_RU)))


func set_language(value: String) -> void:
	language = Loc.normalize_language(value)
	Loc.set_language(language)


func get_session(code: String) -> Dictionary:
	var data := get_session_view(code)
	if data.is_empty():
		return {}
	return data.duplicate(true)


# Read-only cached session accessor for internal polling. Callers MUST NOT
# mutate the returned dictionary or any nested value.
func get_session_view(code: String) -> Dictionary:
	var normalized := _normalize_code(code)
	if not _is_valid_code(normalized):
		return {}
	if _remote != null:
		if _remote_snapshot.is_empty() or normalized != game_code:
			return {}
		return _remote_snapshot
	var path := _session_file_path(normalized)
	var rev := _read_session_rev(normalized)
	if rev.is_empty():
		# Legacy/external session without a revision marker: no caching.
		_forget_session(normalized)
		if not FileAccess.file_exists(path):
			return {}
		return _read_session_file(path)
	var signature := _session_signature(rev, path)
	if _session_cache_sig.get(normalized, "") == signature:
		var cached = _session_cache.get(normalized)
		if typeof(cached) == TYPE_DICTIONARY:
			return cached
	var loaded := _read_session_file(path)
	if loaded.is_empty():
		_forget_session(normalized)
		return {}
	_session_cache[normalized] = loaded
	_session_cache_sig[normalized] = signature
	return loaded


func _read_session_file(path: String) -> Dictionary:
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


func _read_session_rev(normalized_code: String) -> String:
	var file := FileAccess.open(_session_rev_path(normalized_code), FileAccess.READ)
	if file == null:
		return ""
	var text := file.get_as_text().strip_edges()
	file.close()
	return text


func _session_signature(rev: String, session_path: String) -> String:
	return "%s|%d|%d" % [
		rev,
		FileAccess.get_modified_time(session_path),
		FileAccess.get_size(session_path),
	]


func _write_session_rev(normalized_code: String) -> String:
	_rev_seq = (_rev_seq + 1) % 1000000
	# Fixed-length token (26 ASCII chars): overwriting it in place through a
	# persistent handle keeps the file exact without truncating it again.
	var token := "%010d:%08x:%06d" % [
		int(Time.get_unix_time_from_system()), randi(), _rev_seq,
	]
	var file: FileAccess = _rev_handles.get(normalized_code)
	if file == null or not file.is_open():
		file = FileAccess.open(_session_rev_path(normalized_code), FileAccess.WRITE)
		if file == null:
			return ""
		_rev_handles[normalized_code] = file
	else:
		file.seek(0)
	file.store_string(token)
	file.flush()
	if file.get_error() != OK:
		_close_session_handles(normalized_code)
		return ""
	return token


func _forget_session(normalized_code: String) -> void:
	_session_cache.erase(normalized_code)
	_session_cache_sig.erase(normalized_code)


func _close_session_handles(normalized_code: String) -> void:
	var file = _session_handles.get(normalized_code)
	if file != null:
		file.close()
	_session_handles.erase(normalized_code)
	var rev_file = _rev_handles.get(normalized_code)
	if rev_file != null:
		rev_file.close()
	_rev_handles.erase(normalized_code)


func _sessions_dir_abs() -> String:
	if _sessions_abs_dir.is_empty():
		_sessions_abs_dir = ProjectSettings.globalize_path(SESSIONS_DIR)
	return _sessions_abs_dir


func _session_file_path(normalized_code: String) -> String:
	return "%s/%s.json" % [_sessions_dir_abs(), normalized_code]


func _session_rev_path(normalized_code: String) -> String:
	return "%s/%s.rev" % [_sessions_dir_abs(), normalized_code]


func get_current_round(code: String) -> int:
	return _current_round_from(get_session_view(code))


func is_final_round(code: String) -> bool:
	return get_current_round(code) >= MATCH_ROUNDS


func get_round_config(round_number: int = 0) -> Dictionary:
	var resolved := round_number
	if resolved <= 0:
		resolved = get_current_round(game_code)
	resolved = clampi(resolved, 1, MATCH_ROUNDS)
	var config_value = ROUND_CONFIGS.get(resolved, {})
	if typeof(config_value) != TYPE_DICTIONARY:
		return {}
	return config_value


func get_round_film_count(round_number: int = 0) -> int:
	return int(get_round_config(round_number).get("films", 2))


func get_round_points(round_number: int = 0) -> int:
	return int(get_round_config(round_number).get("points", 1000))


func get_round_deck_size(round_number: int = 0) -> int:
	return int(get_round_config(round_number).get("deck_size", 7))


func get_round_manual_picks(round_number: int = 0) -> int:
	return int(get_round_config(round_number).get("manual_picks", 7))


func get_round_random_picks(round_number: int = 0) -> int:
	return int(get_round_config(round_number).get("random_picks", 0))


func get_round_history(code: String, round_number: int = 0) -> Dictionary:
	var data := get_session_view(code)
	if data.is_empty():
		return {}
	var history_value = data.get("round_history", {})
	if typeof(history_value) != TYPE_DICTIONARY:
		return {}
	var history: Dictionary = history_value
	if round_number <= 0:
		return history.duplicate(true)
	var entry = history.get(str(round_number), {})
	if typeof(entry) != TYPE_DICTIONARY:
		return {}
	var result: Dictionary = entry
	return result.duplicate(true)


func get_round_player_deck(
	round_number: int, player_id: String
) -> Array[String]:
	var result: Array[String] = []
	if round_number < 1 or player_id.is_empty():
		return result
	var data := get_session_view(game_code)
	if data.is_empty():
		return result
	var participants_value = null
	if round_number == _current_round_from(data):
		participants_value = data.get("participants", [])
	else:
		var history_value = data.get("round_history", {})
		if typeof(history_value) != TYPE_DICTIONARY:
			return result
		var history: Dictionary = history_value
		var entry_value = history.get(str(round_number), {})
		if typeof(entry_value) != TYPE_DICTIONARY:
			return result
		var entry: Dictionary = entry_value
		participants_value = entry.get("participants", [])
	if typeof(participants_value) != TYPE_ARRAY:
		return result
	var participants: Array = participants_value
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("id", "")) != player_id:
			continue
		var deck_value = participant.get("deck", [])
		if typeof(deck_value) != TYPE_ARRAY:
			return result
		var deck: Array = deck_value
		for actor_value in deck:
			if actor_value == null:
				continue
			var actor_id := str(actor_value)
			if not actor_id.is_empty():
				result.append(actor_id)
		return result
	return result


func get_sidecar_prefix(code: String, round_number: int) -> String:
	var normalized := _normalize_code(code)
	if round_number <= 1:
		return normalized
	return "%s.r%d" % [normalized, round_number]


func _current_round_from(data: Dictionary) -> int:
	if data.is_empty():
		return 1
	return clampi(int(data.get("current_round", 1)), 1, MATCH_ROUNDS)


func get_participants(code: String) -> Array[Dictionary]:
	var participants: Array[Dictionary] = []
	var data := get_session_view(code)
	if data.is_empty():
		return participants

	var stored = data.get("participants", [])
	var used_avatars: Dictionary = {}
	if typeof(stored) == TYPE_ARRAY:
		for item in stored:
			if typeof(item) != TYPE_DICTIONARY:
				continue
			var participant: Dictionary = item
			var participant_name := str(participant.get("name", "")).strip_edges()
			var participant_role := str(participant.get("role", ""))
			if participant_name.is_empty():
				continue
			if (
				participant_role != ROLE_HOST
				and participant_role != ROLE_PLAYER
				and participant_role != ROLE_GUEST
			):
				continue
			var participant_avatar := ""
			if participant_role != ROLE_GUEST:
				participant_avatar = str(participant.get("avatar", ""))
				if (
					participant_avatar.is_empty()
					or used_avatars.has(participant_avatar)
				):
					participant_avatar = _fallback_avatar(
						participant_name, used_avatars
					)
				used_avatars[participant_avatar] = true
			participants.append(
				{
					"id": str(participant.get("id", "")),
					"name": participant_name,
					"role": participant_role,
					"avatar": participant_avatar,
					"drafted": participant.get("drafted") == true,
					"films_done": int(participant.get("films_done", 0)),
				}
			)

	if participants.is_empty():
		var owner_name := str(data.get("owner_name", "")).strip_edges()
		if not owner_name.is_empty():
			participants.append(
				{
					"id": "",
					"name": owner_name,
					"role": ROLE_HOST,
					"avatar": _fallback_avatar(owner_name),
					"drafted": false,
					"films_done": 0,
				}
			)
	return participants


func is_game_started(code: String) -> bool:
	var data := get_session_view(code)
	return not data.is_empty() and data.get("started") == true


func get_players_count(code: String) -> int:
	var data := get_session_view(code)
	if data.is_empty():
		return 0
	var count := 0
	var has_host := false
	var stored = data.get("participants", [])
	if typeof(stored) == TYPE_ARRAY:
		for item in stored:
			if typeof(item) != TYPE_DICTIONARY:
				continue
			var participant: Dictionary = item
			var participant_role := str(participant.get("role", ""))
			if participant_role == ROLE_HOST:
				has_host = true
				count += 1
			elif participant_role == ROLE_PLAYER:
				count += 1
	if (
		not has_host
		and not str(data.get("owner_name", "")).strip_edges().is_empty()
	):
		count += 1
	return count


func is_players_full(code: String) -> bool:
	return get_players_count(code) >= MAX_PLAYERS


func get_guests_count(code: String) -> int:
	var data := get_session_view(code)
	if data.is_empty():
		return 0
	var count := 0
	var stored = data.get("participants", [])
	if typeof(stored) == TYPE_ARRAY:
		for item in stored:
			if typeof(item) != TYPE_DICTIONARY:
				continue
			var participant: Dictionary = item
			if str(participant.get("role", "")) == ROLE_GUEST:
				count += 1
	return count


func is_guests_full(code: String) -> bool:
	return get_guests_count(code) >= MAX_GUESTS


func start_game(code: String) -> bool:
	if _remote != null:
		return await _remote.send_command("start_game", {})
	if not is_host:
		return false
	var normalized := _normalize_code(code)
	var data := get_session(normalized)
	if data.is_empty():
		return false

	var participants_value = data.get("participants", [])
	if typeof(participants_value) != TYPE_ARRAY:
		return false
	var participants: Array = participants_value

	var players_count := 0
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role == ROLE_HOST
			or participant_role == ROLE_PLAYER
		):
			players_count += 1

	if players_count < 2:
		return false
	if players_count % 2 == 1:
		if not _demote_last_player(participants):
			return false
		data["participants"] = participants

	data["started"] = true
	data["started_at"] = now()
	data.erase("current_round")
	data.erase("round_history")
	for key in ROUND_RUNTIME_KEYS:
		data.erase(key)
	return _write_session(normalized, data)


func _demote_last_player(participants: Array) -> bool:
	# Forced demotion keeps the player count even; it may exceed MAX_GUESTS
	# by one if the guest slots are already full.
	for index in range(participants.size() - 1, -1, -1):
		var item = participants[index]
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("role", "")) != ROLE_PLAYER:
			continue
		participant["role"] = ROLE_GUEST
		participant["avatar"] = ""
		participant["drafted"] = false
		participant["films_done"] = 0
		participant.erase("deck")
		return true
	return false


func mark_drafted() -> bool:
	if _remote != null:
		# The server marks a player as drafted automatically once the deck
		# reaches its target size.
		return role != ROLE_GUEST and not participant_id.is_empty()
	if role == ROLE_GUEST or participant_id.is_empty():
		return false

	var data := get_session(game_code)
	if data.is_empty():
		return false

	var participants = data.get("participants", [])
	if typeof(participants) != TYPE_ARRAY:
		return false

	var found := false
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("id", "")) == participant_id:
			participant["drafted"] = true
			found = true
			break

	if not found:
		return false
	data["participants"] = participants
	return _write_session(game_code, data)


func is_player_drafted(code: String, player_id: String) -> bool:
	if player_id.is_empty():
		return false
	for participant in get_participants(code):
		if str(participant.get("id", "")) == player_id:
			return participant.get("drafted") == true
	return false


func are_all_players_drafted(code: String) -> bool:
	var players_count := 0
	for participant in get_participants(code):
		var participant_role := str(participant.get("role", ""))
		if participant_role != ROLE_HOST and participant_role != ROLE_PLAYER:
			continue
		players_count += 1
		if participant.get("drafted") != true:
			return false
	return players_count > 0


func has_rules_shown(stage: String) -> bool:
	if participant_id.is_empty() or stage.is_empty():
		return false
	var data := get_session_view(game_code)
	if data.is_empty():
		return false
	var shown: Dictionary = _rules_shown(data)
	var player_value = shown.get(participant_id, {})
	if typeof(player_value) != TYPE_DICTIONARY:
		return false
	var player_shown: Dictionary = player_value
	return player_shown.get(stage) == true


func mark_rules_shown(stage: String) -> bool:
	if participant_id.is_empty() or stage.is_empty():
		return false
	if _remote != null:
		return await _remote.send_command(
			"mark_rules_shown", {"stage": stage}
		)
	var data := get_session(game_code)
	if data.is_empty():
		return false
	var shown := _rules_shown(data)
	var player_shown: Dictionary = {}
	var player_value = shown.get(participant_id, {})
	if typeof(player_value) == TYPE_DICTIONARY:
		player_shown = player_value
	if player_shown.get(stage) == true:
		return true
	player_shown[stage] = true
	shown[participant_id] = player_shown
	data["rules_shown"] = shown
	return _write_session(game_code, data)


func _rules_shown(data: Dictionary) -> Dictionary:
	var value = data.get("rules_shown", {})
	if typeof(value) == TYPE_DICTIONARY:
		var shown: Dictionary = value
		return shown
	return {}


func create_film_rounds() -> bool:
	if _remote != null:
		return false
	var data := get_session(game_code)
	if data.is_empty():
		return false
	var current_round := _current_round_from(data)
	if current_round == 2:
		return false
	var expected_rounds := get_round_film_count(current_round)
	var existing = data.get("film_rounds", [])
	if (
		typeof(existing) == TYPE_ARRAY
		and (existing as Array).size() >= expected_rounds
	):
		return true

	var players := _collect_drafted_players()
	if players.size() < 2 or players.size() % 2 != 0:
		return false

	var film_ids := _load_film_ids()
	if film_ids.is_empty():
		push_error("В films.json нет фильмов")
		return false

	players.shuffle()
	if current_round >= 3:
		data["film_rounds"] = _build_round_three_film_rounds(
			data, players, film_ids
		)
	else:
		data["film_rounds"] = _build_film_rounds(players, film_ids)
	data["films_assigned_at"] = now()
	return _write_session(game_code, data)


func create_film_rounds_from_choice() -> bool:
	if _remote != null:
		return false
	var data := get_session(game_code)
	if data.is_empty():
		return false
	if _current_round_from(data) != 2:
		return false
	var existing = data.get("film_rounds", [])
	if typeof(existing) == TYPE_ARRAY and (existing as Array).size() >= 2:
		return true

	var choice_value = data.get("film_choice", {})
	if typeof(choice_value) != TYPE_DICTIONARY:
		return false
	var choice: Dictionary = choice_value
	if str(choice.get("phase", "")) != "finished":
		return false
	var remaining_value = choice.get("remaining", [])
	if typeof(remaining_value) != TYPE_ARRAY:
		return false
	var remaining: Array = remaining_value
	if remaining.size() != 2:
		return false
	var first_film := str(remaining[0])
	var second_film := str(remaining[1])
	if (
		first_film.is_empty()
		or second_film.is_empty()
		or first_film == second_film
	):
		return false

	var players := _collect_drafted_players()
	if players.size() < 2 or players.size() % 2 != 0:
		return false

	players.shuffle()
	var pairings := _build_pairings(players)
	if pairings.size() < 2:
		return false

	var chosen_films := [first_film, second_film]
	var rounds: Array = []
	for round_index in range(2):
		var pairs_data: Array = []
		var pairs_value = pairings[round_index]
		if typeof(pairs_value) != TYPE_ARRAY:
			return false
		var pairs: Array = pairs_value
		for pair_value in pairs:
			if typeof(pair_value) != TYPE_ARRAY:
				continue
			var pair_players: Array = pair_value
			pairs_data.append(
				{
					"players": pair_players.duplicate(),
					"film": str(chosen_films[round_index]),
				}
			)
		if pairs_data.is_empty():
			return false
		rounds.append({"pairs": pairs_data})

	data["film_rounds"] = rounds
	data["films_assigned_at"] = now()
	data.erase("film_rules_pause")
	return _write_session(game_code, data)


func load_active_film_ids() -> Array[String]:
	return _load_film_ids()


func start_next_round() -> bool:
	if _remote != null:
		return false
	if not is_host or game_code.is_empty():
		return false
	var data := get_session(game_code)
	if data.is_empty() or data.get("started") != true:
		return false
	var current_round := _current_round_from(data)
	if current_round >= MATCH_ROUNDS:
		return false
	var voting_value = data.get("voting", {})
	if typeof(voting_value) != TYPE_DICTIONARY:
		return false
	var voting: Dictionary = voting_value
	if str(voting.get("phase", "")) != "finished":
		return false

	var archive: Dictionary = {}
	for key in ROUND_RUNTIME_KEYS:
		if not data.has(key):
			continue
		var value = data[key]
		if (
			typeof(value) == TYPE_DICTIONARY
			or typeof(value) == TYPE_ARRAY
		):
			archive[key] = value.duplicate(true)
		else:
			archive[key] = value
	var participants_value = data.get("participants", [])
	if typeof(participants_value) == TYPE_ARRAY:
		var archive_participants: Array = participants_value
		archive["participants"] = archive_participants.duplicate(true)
	archive["finished_at"] = now()

	var history_value = data.get("round_history", {})
	var history: Dictionary = {}
	if typeof(history_value) == TYPE_DICTIONARY:
		history = history_value
	history[str(current_round)] = archive
	data["round_history"] = history
	data["current_round"] = current_round + 1
	for key in ROUND_RUNTIME_KEYS:
		data.erase(key)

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

	if not _write_session(game_code, data):
		return false
	deck.clear()
	film = {}
	return true


func _collect_drafted_players() -> Array[String]:
	var players: Array[String] = []
	for participant in get_participants(game_code):
		var participant_role := str(participant.get("role", ""))
		if participant_role != ROLE_HOST and participant_role != ROLE_PLAYER:
			continue
		if participant.get("drafted") != true:
			players.clear()
			return players
		var participant_key := str(participant.get("id", ""))
		if participant_key.is_empty():
			players.clear()
			return players
		players.append(participant_key)
	return players


func get_film_rounds(code: String) -> Array:
	var data := get_session_view(code)
	if data.is_empty():
		return []
	var rounds = data.get("film_rounds", [])
	if typeof(rounds) != TYPE_ARRAY:
		return []
	var result: Array = rounds
	return result.duplicate(true)


func has_film_rounds(code: String) -> bool:
	var data := get_session_view(code)
	if data.is_empty():
		return false
	var rounds_value = data.get("film_rounds", [])
	if typeof(rounds_value) != TYPE_ARRAY:
		return false
	var rounds: Array = rounds_value
	return rounds.size() >= get_round_film_count(_current_round_from(data))


func get_my_film_ids() -> Array[String]:
	var result: Array[String] = []
	var data := get_session_view(game_code)
	if data.is_empty():
		return result
	var rounds_value = data.get("film_rounds", [])
	if typeof(rounds_value) != TYPE_ARRAY:
		return result
	var rounds: Array = rounds_value
	if rounds.size() < get_round_film_count(_current_round_from(data)):
		return result

	for round_data in rounds:
		var film_id := ""
		if typeof(round_data) == TYPE_DICTIONARY:
			var round_dict: Dictionary = round_data
			var pairs = round_dict.get("pairs", [])
			if typeof(pairs) == TYPE_ARRAY:
				for pair in pairs:
					if typeof(pair) != TYPE_DICTIONARY:
						continue
					var pair_dict: Dictionary = pair
					var pair_players = pair_dict.get("players", [])
					if (
						typeof(pair_players) == TYPE_ARRAY
						and pair_players.has(participant_id)
					):
						film_id = str(pair_dict.get("film", ""))
						break
		result.append(film_id)
	return result


func get_my_films_done() -> int:
	if participant_id.is_empty():
		return 0
	for participant in get_participants(game_code):
		if str(participant.get("id", "")) == participant_id:
			return int(participant.get("films_done", 0))
	return 0


func mark_film_done(round_number: int) -> bool:
	if _remote != null:
		if game_code.is_empty() or participant_id.is_empty():
			return false
		return await _remote.send_command(
			"mark_film_done", {"round": round_number}
		)
	if role == ROLE_GUEST or participant_id.is_empty():
		return false
	var data := get_session(game_code)
	if data.is_empty():
		return false
	var max_films := get_round_film_count(_current_round_from(data))
	if round_number < 1 or round_number > max_films:
		return false

	var participants = data.get("participants", [])
	if typeof(participants) != TYPE_ARRAY:
		return false

	var found := false
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("id", "")) == participant_id:
			var current := int(participant.get("films_done", 0))
			participant["films_done"] = maxi(current, round_number)
			found = true
			break

	if not found:
		return false
	data["participants"] = participants
	return _write_session(game_code, data)


func all_players_finished_films(code: String) -> bool:
	var required := get_round_film_count(get_current_round(code))
	var players_count := 0
	for participant in get_participants(code):
		var participant_role := str(participant.get("role", ""))
		if participant_role != ROLE_HOST and participant_role != ROLE_PLAYER:
			continue
		players_count += 1
		if int(participant.get("films_done", 0)) < required:
			return false
	return players_count > 0


func save_film_lineup(
	round_number: int, film_id: String, actor_ids: Array[String]
) -> bool:
	if _remote != null:
		if role == ROLE_GUEST or participant_id.is_empty():
			return false
		if game_code.is_empty() or film_id.is_empty() or actor_ids.size() != 3:
			return false
		return await _remote.send_command(
			"save_film_lineup",
			{
				"round": round_number,
				"film_id": film_id,
				"actor_ids": actor_ids,
			},
		)
	if role == ROLE_GUEST or participant_id.is_empty():
		return false
	if game_code.is_empty() or film_id.is_empty():
		return false
	var max_films := get_round_film_count(get_current_round(game_code))
	if round_number < 1 or round_number > max_films:
		return false
	if actor_ids.size() != 3:
		return false

	var clean: Array[String] = []
	for actor_id in actor_ids:
		if actor_id.is_empty():
			return false
		clean.append(actor_id)

	return _write_json(
		_film_lineup_path(game_code, round_number, participant_id),
		{
			"round": round_number,
			"film": film_id,
			"player": participant_id,
			"actors": clean,
		},
	)


func get_film_lineup(
	code: String, round_number: int, player_id: String
) -> Array[String]:
	var result: Array[String] = []
	if _remote != null:
		# Server snapshots do not expose lineups; web UI reads voting entries.
		return result
	var normalized := _normalize_code(code)
	if player_id.is_empty():
		return result
	var max_films := get_round_film_count(get_current_round(normalized))
	if round_number < 1 or round_number > max_films:
		return result

	var data := _read_json(
		_film_lineup_path(normalized, round_number, player_id)
	)
	if data.is_empty():
		return result

	var actors_value = data.get("actors", [])
	if typeof(actors_value) != TYPE_ARRAY:
		return result
	var actors: Array = actors_value
	for actor_value in actors:
		var actor_id := str(actor_value)
		if not actor_id.is_empty():
			result.append(actor_id)
	return result


func save_session(data: Dictionary) -> bool:
	if game_code.is_empty() or data.is_empty():
		return false
	return _write_session(game_code, data)


func game_exists(code: String) -> bool:
	var normalized := _normalize_code(code)
	if not _is_valid_code(normalized):
		return false
	if _remote != null:
		return not _remote_snapshot.is_empty() and normalized == game_code
	return FileAccess.file_exists(_session_file_path(normalized))


func end_game(code: String) -> void:
	var normalized := _normalize_code(code)
	if not _is_valid_code(normalized):
		return
	var path := _session_file_path(normalized)
	_close_session_handles(normalized)
	if FileAccess.file_exists(path):
		var error := DirAccess.remove_absolute(path)
		if error != OK:
			push_error("Не удалось удалить игру %s: %s" % [normalized, error])
	_clear_sidecar_files(normalized)
	if _hosted_code == normalized:
		_hosted_code = ""


func reset_all() -> void:
	if _remote != null:
		_remote.leave()
		_remote_snapshot = {}
		_remote_my_votes = {}
		_remote_rev = -1
		_last_error = {}
		game_code = ""
		role = ""
		is_host = false
		player_name = ""
		participant_id = ""
		_hosted_code = ""
		deck.clear()
		film = {}
		return
	if not game_code.is_empty():
		end_game(game_code)
	if not _hosted_code.is_empty():
		end_game(_hosted_code)
	game_code = ""
	role = ""
	is_host = false
	player_name = ""
	participant_id = ""
	_hosted_code = ""
	deck.clear()
	film = {}


func _start_session(
	code: String,
	session_role: String,
	name: String = "",
	session_participant_id: String = "",
) -> void:
	game_code = code
	role = session_role
	is_host = session_role == ROLE_HOST
	player_name = name.strip_edges()
	participant_id = session_participant_id
	set_language(get_language(code))
	deck.clear()
	film = {}


func _append_participant(
	code: String, name: String, role: String, new_participant_id: String
) -> bool:
	var data := get_session(code)
	if data.is_empty():
		return false

	var participants: Array = []
	var stored = data.get("participants", [])
	if typeof(stored) == TYPE_ARRAY:
		participants = stored

	var has_owner := false
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("role", "")) == ROLE_HOST:
			has_owner = true
			break

	if not has_owner:
		var owner_name := str(data.get("owner_name", "")).strip_edges()
		if not owner_name.is_empty():
			participants.append(
				{
					"id": "",
					"name": owner_name,
					"role": ROLE_HOST,
					"avatar": _pick_unique_avatar(
						_used_player_avatars(participants)
					),
					"drafted": false,
					"films_done": 0,
				}
			)

	var new_avatar := ""
	if role != ROLE_GUEST:
		new_avatar = _pick_unique_avatar(_used_player_avatars(participants))
	participants.append(
		{
			"id": new_participant_id,
			"name": name,
			"role": role,
			"avatar": new_avatar,
			"drafted": false,
			"films_done": 0,
		}
	)
	data["participants"] = participants
	return _write_session(code, data)


func _write_session(code: String, data: Dictionary) -> bool:
	var normalized := _normalize_code(code)
	var path := _session_file_path(normalized)
	var file: FileAccess = _session_handles.get(normalized)
	var created := false
	if file == null or not file.is_open():
		_session_handles.erase(normalized)
		file = FileAccess.open(path, FileAccess.READ_WRITE)
		if file == null:
			# First save for this session: create the file, then keep a handle.
			if not _write_json(path, data):
				return false
			created = true
			file = FileAccess.open(path, FileAccess.READ_WRITE)
		if file != null:
			_session_handles[normalized] = file
	if file != null and not created:
		# Rewrite the whole file through the persistent handle (truncate first so
		# shorter payloads leave no tail).
		file.resize(0)
		file.seek(0)
		file.store_string(JSON.stringify(data))
		file.flush()
		if file.get_error() != OK:
			_close_session_handles(normalized)
			if not _write_json(path, data):
				_forget_session(normalized)
				return false
	var rev := _write_session_rev(normalized)
	if rev.is_empty():
		_forget_session(normalized)
		return true
	_session_cache[normalized] = data.duplicate(true)
	_session_cache_sig[normalized] = _session_signature(rev, path)
	return true


func _build_round_three_film_rounds(
	data: Dictionary, players: Array[String], film_ids: Array[String]
) -> Array:
	var pairs_data: Array = []
	var used_films: Dictionary = {}
	var index := 0
	while index + 1 < players.size():
		var pair_players: Array = [players[index], players[index + 1]]
		var banned: Dictionary = {}
		for player_id in pair_players:
			var player_banned := _collect_player_history_films(
				data, str(player_id)
			)
			for film_id in player_banned.keys():
				banned[film_id] = true

		var candidates: Array[String] = []
		for film_id in film_ids:
			if banned.has(film_id) or used_films.has(film_id):
				continue
			candidates.append(film_id)
		if candidates.is_empty():
			for film_id in film_ids:
				if not banned.has(film_id):
					candidates.append(film_id)
		if candidates.is_empty():
			for film_id in film_ids:
				if not used_films.has(film_id):
					candidates.append(film_id)
		if candidates.is_empty():
			for film_id in film_ids:
				candidates.append(film_id)
		if candidates.is_empty():
			index += 2
			continue

		var chosen := candidates[randi() % candidates.size()]
		used_films[chosen] = true
		pairs_data.append({"players": pair_players, "film": chosen})
		index += 2

	if pairs_data.is_empty():
		return []
	return [{"pairs": pairs_data}]


func _collect_player_history_films(
	data: Dictionary, player_id: String
) -> Dictionary:
	var banned: Dictionary = {}
	if player_id.is_empty():
		return banned
	var history_value = data.get("round_history", {})
	if typeof(history_value) != TYPE_DICTIONARY:
		return banned
	var history: Dictionary = history_value
	for key in history.keys():
		var entry_value = history[key]
		if typeof(entry_value) != TYPE_DICTIONARY:
			continue
		var entry: Dictionary = entry_value
		var rounds_value = entry.get("film_rounds", [])
		if typeof(rounds_value) != TYPE_ARRAY:
			continue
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
				var players_value = pair.get("players", [])
				if typeof(players_value) != TYPE_ARRAY:
					continue
				var pair_players: Array = players_value
				if not pair_players.has(player_id):
					continue
				var film_id := str(pair.get("film", ""))
				if not film_id.is_empty():
					banned[film_id] = true
	return banned


func _build_film_rounds(
	players: Array[String], film_ids: Array[String]
) -> Array:
	var pairings := _build_pairings(players)
	var rounds: Array = []
	var player_films: Dictionary = {}

	for round_index in range(pairings.size()):
		var pairs_data: Array = []
		var used_films: Dictionary = {}
		var pairs = pairings[round_index]
		for pair_players in pairs:
			var film_id := _choose_film(
				film_ids,
				pair_players,
				player_films,
				used_films,
				round_index,
			)
			pairs_data.append({"players": pair_players, "film": film_id})
			used_films[film_id] = true
			for player_id in pair_players:
				player_films[str(player_id)] = film_id
		rounds.append({"pairs": pairs_data})
	return rounds


func _build_pairings(players: Array[String]) -> Array:
	var rounds: Array = []
	var count := players.size()
	if count == 0:
		return rounds
	if count == 1:
		rounds.append([[players[0]]])
		rounds.append([[players[0]]])
		return rounds
	if count == 2:
		var only_pair: Array = [players[0], players[1]]
		rounds.append([only_pair])
		rounds.append([only_pair.duplicate()])
		return rounds

	var arrangement: Array = players.duplicate()
	if count % 2 == 1:
		arrangement.append("__bye__")

	for _round_index in range(2):
		var round_pairs: Array = []
		var pair_count := int(arrangement.size() / 2)
		for i in range(pair_count):
			var first = arrangement[i]
			var second = arrangement[arrangement.size() - 1 - i]
			var pair: Array = []
			if str(first) != "__bye__":
				pair.append(str(first))
			if str(second) != "__bye__":
				pair.append(str(second))
			round_pairs.append(pair)
		rounds.append(round_pairs)
		arrangement = _rotate_arrangement(arrangement)
	return rounds


func _rotate_arrangement(arrangement: Array) -> Array:
	var rotated: Array = []
	rotated.append(arrangement[0])
	rotated.append(arrangement[arrangement.size() - 1])
	for i in range(1, arrangement.size() - 1):
		rotated.append(arrangement[i])
	return rotated


func _choose_film(
	film_ids: Array[String],
	pair_players: Array,
	player_films: Dictionary,
	used_films: Dictionary,
	round_index: int,
) -> String:
	var banned: Dictionary = {}
	if round_index > 0:
		for player_id in pair_players:
			var player_key := str(player_id)
			if player_films.has(player_key):
				banned[player_films[player_key]] = true

	var candidates: Array[String] = []
	for film_id in film_ids:
		if banned.has(film_id):
			continue
		if used_films.has(film_id):
			continue
		candidates.append(film_id)

	if candidates.is_empty():
		for film_id in film_ids:
			if not banned.has(film_id):
				candidates.append(film_id)

	if candidates.is_empty():
		for film_id in film_ids:
			candidates.append(film_id)

	return candidates[randi() % candidates.size()]


func ensure_actors_catalog() -> int:
	if _actors_status != -1:
		return _actors_status
	var file := FileAccess.open(ACTORS_PATH, FileAccess.READ)
	if file == null:
		_actors_status = CATALOG_OPEN_FAILED
		return _actors_status
	var parsed = JSON.parse_string(file.get_as_text())
	file.close()
	if typeof(parsed) != TYPE_DICTIONARY:
		_actors_status = CATALOG_CORRUPTED
		return _actors_status
	var data: Dictionary = parsed
	var items_value = data.get("actors", [])
	if typeof(items_value) != TYPE_ARRAY:
		_actors_status = CATALOG_NO_LIST
		return _actors_status
	var items: Array = items_value
	for item in items:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var actor: Dictionary = item
		_actors_list.append(actor)
		var id_value = actor.get("id")
		if id_value != null:
			var actor_id := str(id_value)
			if not actor_id.is_empty():
				_actors_by_id[actor_id] = actor
		var actor_name = actor.get("name")
		if actor_name != null:
			_actors_by_name[str(actor_name)] = actor
	_actors_status = CATALOG_OK
	return _actors_status


func get_actors_list() -> Array[Dictionary]:
	var copy: Array[Dictionary] = []
	copy.assign(_actors_list)
	return copy


func get_actors_by_id() -> Dictionary:
	return _actors_by_id.duplicate()


func get_actors_by_name() -> Dictionary:
	return _actors_by_name.duplicate()


func get_actor_pool() -> Array[Dictionary]:
	if _actors_pool_built:
		return _actor_pool_copy()
	_actors_pool_built = true
	if ensure_actors_catalog() != CATALOG_OK:
		return _actor_pool_copy()
	var known_photos := _known_photo_paths()
	for actor in _actors_list:
		if actor.get("in_game") != true:
			continue
		var photo_value = actor.get("photo")
		if typeof(photo_value) != TYPE_STRING:
			continue
		var photo_path := str(photo_value)
		if photo_path.is_empty():
			continue
		var exists := known_photos.has(photo_path)
		if not exists and known_photos.is_empty():
			exists = ResourceLoader.exists("res://" + photo_path)
		if not exists:
			continue
		_actors_pool.append(actor)
	return _actor_pool_copy()


func _actor_pool_copy() -> Array[Dictionary]:
	var copy: Array[Dictionary] = []
	copy.assign(_actors_pool)
	return copy


func _known_photo_paths() -> Dictionary:
	# Fast existence index for the unpacked project (source + .import pair).
	# When the directory cannot be listed (e.g. exported PCK), returns {} and
	# the caller falls back to ResourceLoader.exists per photo.
	var known: Dictionary = {}
	var dir := DirAccess.open("res://photos")
	if dir == null:
		return known
	var sources: Dictionary = {}
	var imported: Dictionary = {}
	for entry in dir.get_files():
		var file_name := str(entry)
		if file_name.ends_with(".import"):
			imported[file_name.substr(0, file_name.length() - 7)] = true
		else:
			sources[file_name] = true
	for file_name in imported.keys():
		if sources.has(file_name):
			known["photos/" + str(file_name)] = true
	return known


func ensure_films_catalog() -> int:
	if _films_status != -1:
		return _films_status
	var file := FileAccess.open(FILMS_PATH, FileAccess.READ)
	if file == null:
		_films_status = CATALOG_OPEN_FAILED
		return _films_status
	var parsed = JSON.parse_string(file.get_as_text())
	file.close()
	if typeof(parsed) != TYPE_DICTIONARY:
		_films_status = CATALOG_CORRUPTED
		return _films_status
	var data: Dictionary = parsed
	var items_value = data.get("films", [])
	if typeof(items_value) != TYPE_ARRAY:
		_films_status = CATALOG_NO_LIST
		return _films_status
	var items: Array = items_value
	for item in items:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var film: Dictionary = item
		var film_id := str(film.get("id", ""))
		if film_id.is_empty():
			continue
		_films_by_id[film_id] = film
		if film.get("in_game") == true:
			_active_film_ids.append(film_id)
	_films_status = CATALOG_OK
	return _films_status


func get_films_by_id() -> Dictionary:
	return _films_by_id.duplicate()


func get_active_film_ids() -> Array[String]:
	if ensure_films_catalog() != CATALOG_OK:
		return []
	return _active_film_ids.duplicate()


func _load_film_ids() -> Array[String]:
	return get_active_film_ids()


func _random_avatar() -> String:
	return str(AVATARS[randi() % AVATARS.size()])


func _used_player_avatars(participants: Array) -> Dictionary:
	var used: Dictionary = {}
	for item in participants:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var participant: Dictionary = item
		if str(participant.get("role", "")) == ROLE_GUEST:
			continue
		var avatar := str(participant.get("avatar", ""))
		if not avatar.is_empty():
			used[avatar] = true
	return used


func _pick_unique_avatar(used: Dictionary) -> String:
	var available: Array[String] = []
	for avatar_value in AVATARS:
		var avatar := str(avatar_value)
		if not used.has(avatar):
			available.append(avatar)
	if available.is_empty():
		return _random_avatar()
	return available[randi() % available.size()]


func _fallback_avatar(key: String, used: Dictionary = {}) -> String:
	var total := AVATARS.size()
	var start := posmod(hash(key), total)
	for offset in range(total):
		var avatar := str(AVATARS[(start + offset) % total])
		if not used.has(avatar):
			return avatar
	return str(AVATARS[start])


func _generate_code() -> String:
	var code := ""
	for i in range(CODE_LENGTH):
		code += CODE_CHARS.substr(randi() % CODE_CHARS.length(), 1)
	return code


func _generate_participant_id() -> String:
	var generated := ""
	for i in range(PARTICIPANT_ID_LENGTH):
		generated += CODE_CHARS.substr(randi() % CODE_CHARS.length(), 1)
	return generated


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


func _film_lineup_path(
	code: String, round_number: int, player_id: String
) -> String:
	var prefix := get_sidecar_prefix(code, get_current_round(code))
	return "%s/%s.lineup.%d.%s.json" % [
		SESSIONS_DIR,
		prefix,
		round_number,
		player_id,
	]


func _clear_sidecar_files(code: String) -> void:
	var dir_path := ProjectSettings.globalize_path(SESSIONS_DIR)
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return

	_close_session_handles(_normalize_code(code))
	_forget_session(_normalize_code(code))
	var prefixes: Array[String] = []
	for round_number in range(1, MATCH_ROUNDS + 1):
		var prefix := get_sidecar_prefix(code, round_number)
		prefixes.append(prefix + ".lineup.")
		prefixes.append(prefix + ".vote.")
	prefixes.append(_normalize_code(code) + ".rev")
	for file_name in dir.get_files():
		for prefix in prefixes:
			if file_name.begins_with(prefix):
				DirAccess.remove_absolute(dir_path + "/" + file_name)
				break


func _normalize_code(code: String) -> String:
	return code.strip_edges().to_upper()


func _is_valid_code(code: String) -> bool:
	if code.length() != CODE_LENGTH:
		return false
	for i in range(CODE_LENGTH):
		if not CODE_CHARS.contains(code[i]):
			return false
	return true


func _ensure_sessions_dir() -> void:
	var path := ProjectSettings.globalize_path(SESSIONS_DIR)
	if DirAccess.dir_exists_absolute(path):
		return

	var error := DirAccess.make_dir_recursive_absolute(path)
	if error != OK:
		push_error("Не удалось создать каталог сессий: %s" % error)

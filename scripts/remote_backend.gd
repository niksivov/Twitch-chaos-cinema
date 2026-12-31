extends Node

# WebSocket client used by GameState in web builds. Keeps the connection to the
# authoritative game server, stores the resume token, reconnects automatically
# and waits for command acknowledgements so callers get synchronous-looking
# results from coroutines.

signal state_updated
signal session_expired(key: String)

const SESSION_PATH := "user://remote_session.json"
const DEFAULT_URL := "ws://127.0.0.1:8000/ws"
const CONNECT_TIMEOUT_MS := 8000
const AUTH_TIMEOUT_MS := 8000
const COMMAND_TIMEOUT_MS := 6000
const RECONNECT_MIN_MS := 500
const RECONNECT_MAX_MS := 5000
const PING_INTERVAL_MS := 10000

var _setup_done := false
var _url := ""
var _ws: WebSocketPeer = null
var _joined := false
var _busy_auth := false
var _desired_online := false

var _auth_request: Dictionary = {}
var _auth_sent := false
var _auth_deadline_ms := 0
var _connect_deadline_ms := 0
var _waiter: Dictionary = {}
var _last_error: Dictionary = {}

var _pending_cmds: Dictionary = {}
var _next_cmd_id := 1

var _saved_code := ""
var _saved_token := ""

var _code := ""
var _token := ""
var _participant_id := ""
var _role := ""
var _name := ""
var _language := "ru"
var _rev := -1
var _state: Dictionary = {}
var _my_votes: Dictionary = {}

var _server_offset := 0.0
var _offset_set := false

var _last_ping_ms := 0
var _reconnect_at_ms := 0
var _reconnect_delay_ms := RECONNECT_MIN_MS


func _ready() -> void:
	setup()


func setup() -> void:
	if _setup_done:
		return
	_setup_done = true
	_url = _resolve_url()
	_load_stored_session()


func _process(_delta: float) -> void:
	if not _setup_done:
		return
	var now_ms := Time.get_ticks_msec()
	if _ws != null:
		_ws.poll()
		var ready := _ws.get_ready_state()
		if ready == WebSocketPeer.STATE_OPEN:
			if not _auth_sent and not _auth_request.is_empty():
				_auth_sent = true
				_auth_deadline_ms = now_ms + AUTH_TIMEOUT_MS
				_send_json(_auth_request)
			while _ws != null and _ws.get_available_packet_count() > 0:
				var packet := _ws.get_packet()
				if _ws == null:
					break
				if not _ws.was_string_packet():
					continue
				_handle_text(packet.get_string_from_utf8())
			if _ws != null and _ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
				if (
					not _joined
					and _auth_sent
					and _auth_deadline_ms > 0
					and now_ms > _auth_deadline_ms
				):
					_fail_auth("net_err_timeout", [])
				elif _joined and now_ms - _last_ping_ms >= PING_INTERVAL_MS:
					_last_ping_ms = now_ms
					_send_json({"type": "ping"})
		elif ready == WebSocketPeer.STATE_CLOSED:
			_on_socket_closed()
		elif (
			ready == WebSocketPeer.STATE_CONNECTING
			and _connect_deadline_ms > 0
			and now_ms > _connect_deadline_ms
		):
			_fail_auth("net_err_timeout", [])

	if (
		_ws == null
		and _desired_online
		and not _busy_auth
		and _reconnect_at_ms > 0
		and now_ms >= _reconnect_at_ms
	):
		_reconnect_at_ms = 0
		_begin_reconnect()


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------


func create_game(owner_name: String, lang: String) -> bool:
	return await _run_auth({"type": "create", "name": owner_name, "lang": lang})


func join_game(code: String, name: String, role: String) -> bool:
	return await _run_auth(
		{"type": "join", "code": code, "name": name, "role": role}
	)


func has_saved_session() -> bool:
	return not _saved_code.is_empty() and not _saved_token.is_empty()


func resume_saved() -> bool:
	if not has_saved_session():
		return false
	return await _run_auth(
		{"type": "resume", "code": _saved_code, "token": _saved_token}
	)


func leave() -> void:
	if _ws != null and _ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_send_json({"type": "leave"})
	_desired_online = false
	_reconnect_at_ms = 0
	_auth_request = {}
	_clear_stored_session()
	_close_socket()
	_state = {}
	_my_votes = {}
	_rev = -1
	_code = ""
	_token = ""
	_participant_id = ""
	_role = ""
	_name = ""
	_language = "ru"
	_last_error = {}


func send_command(cmd: String, args: Dictionary = {}) -> bool:
	if _ws == null or not _joined:
		return false
	if _ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return false
	var cmd_id := _next_cmd_id
	_next_cmd_id = (_next_cmd_id % 1000000000) + 1
	var entry := {"done": false, "ok": false, "error": ""}
	_pending_cmds[cmd_id] = entry
	var payload := {"type": "cmd", "id": cmd_id, "cmd": cmd, "args": args}
	if not _send_json(payload):
		_pending_cmds.erase(cmd_id)
		return false
	var deadline_ms := Time.get_ticks_msec() + COMMAND_TIMEOUT_MS
	while not entry["done"]:
		if _ws == null or not _joined:
			entry["done"] = true
			entry["ok"] = false
		elif Time.get_ticks_msec() >= deadline_ms:
			_pending_cmds.erase(cmd_id)
			return false
		else:
			await get_tree().process_frame
	_pending_cmds.erase(cmd_id)
	return entry["ok"] == true


func server_now() -> float:
	if _offset_set:
		return Time.get_unix_time_from_system() + _server_offset
	return Time.get_unix_time_from_system()


func get_state_view() -> Dictionary:
	return _state


func get_my_votes_view() -> Dictionary:
	return _my_votes


func get_my_vote(index: int) -> int:
	var value = _my_votes.get(str(index))
	if value == null:
		return -1
	var choice := int(value)
	if choice < 0 or choice > 1:
		return -1
	return choice


func get_code() -> String:
	return _code


func get_token() -> String:
	return _token


func get_participant_id() -> String:
	return _participant_id


func get_role() -> String:
	return _role


func get_player_name() -> String:
	return _name


func get_language() -> String:
	return _language


func get_rev() -> int:
	return _rev


func take_last_error() -> Dictionary:
	var err := _last_error
	_last_error = {}
	return err


# ---------------------------------------------------------------------------
# Auth / connect
# ---------------------------------------------------------------------------


func _run_auth(request: Dictionary) -> bool:
	if _busy_auth:
		_last_error = {"key": "net_err_timeout", "args": []}
		return false
	_busy_auth = true
	_desired_online = false
	_reconnect_at_ms = 0
	_auth_request = request.duplicate(true)
	_auth_sent = false
	_waiter = {"done": false, "ok": false, "key": "", "args": []}
	if not _start_connect():
		_fail_auth("net_err_connection", [])
	while not _waiter.get("done", false):
		await get_tree().process_frame
	var ok: bool = _waiter.get("ok", false) == true
	var err_key := str(_waiter.get("key", ""))
	var err_args: Array = _waiter.get("args", [])
	_waiter = {}
	_busy_auth = false
	if not ok:
		_last_error = {"key": err_key, "args": err_args}
	return ok


func _start_connect() -> bool:
	_close_socket()
	if _url.is_empty():
		return false
	_ws = WebSocketPeer.new()
	var err := _ws.connect_to_url(_url)
	if err != OK:
		_ws = null
		return false
	_connect_deadline_ms = Time.get_ticks_msec() + CONNECT_TIMEOUT_MS
	return true


func _begin_reconnect() -> void:
	if _code.is_empty() or _token.is_empty():
		_desired_online = false
		return
	_auth_request = {"type": "resume", "code": _code, "token": _token}
	_auth_sent = false
	if not _start_connect():
		_auth_request = {}
		_schedule_reconnect()


func _schedule_reconnect() -> void:
	if not _desired_online:
		return
	_reconnect_at_ms = Time.get_ticks_msec() + _reconnect_delay_ms
	_reconnect_delay_ms = mini(_reconnect_delay_ms * 2, RECONNECT_MAX_MS)


func _close_socket() -> void:
	if _ws != null:
		_ws.close()
		_ws = null
	_joined = false
	_connect_deadline_ms = 0
	_auth_deadline_ms = 0
	_auth_sent = false
	_fail_pending_commands()


func _on_socket_closed() -> void:
	_ws = null
	_joined = false
	_auth_sent = false
	_connect_deadline_ms = 0
	_auth_deadline_ms = 0
	_fail_pending_commands()
	_auth_request = {}
	if not _waiter.is_empty() and not _waiter.get("done", false):
		_waiter["done"] = true
		_waiter["ok"] = false
		_waiter["key"] = "net_err_connection"
		_waiter["args"] = []
		_last_error = {"key": "net_err_connection", "args": []}
		_desired_online = false
		return
	if _desired_online:
		_schedule_reconnect()


func _fail_auth(key: String, args: Array) -> void:
	_auth_request = {}
	_auth_sent = false
	_auth_deadline_ms = 0
	_close_socket()
	_last_error = {"key": key, "args": args.duplicate()}
	if not _waiter.is_empty() and not _waiter.get("done", false):
		_waiter["done"] = true
		_waiter["ok"] = false
		_waiter["key"] = key
		_waiter["args"] = args.duplicate()
	if key == "session_expired":
		_clear_stored_session()
		_state = {}
		_my_votes = {}
		_code = ""
		_token = ""
		_participant_id = ""
		_role = ""
		_name = ""
		_language = "ru"
		_rev = -1
		_desired_online = false
		_joined = false
		_reconnect_at_ms = 0
		session_expired.emit(key)
	elif _desired_online:
		_schedule_reconnect()


func _fail_pending_commands() -> void:
	for cmd_id in _pending_cmds.keys():
		var entry = _pending_cmds[cmd_id]
		if typeof(entry) == TYPE_DICTIONARY:
			entry["done"] = true
			entry["ok"] = false
			entry["error"] = "disconnected"
	_pending_cmds.clear()


# ---------------------------------------------------------------------------
# Incoming messages
# ---------------------------------------------------------------------------


func _handle_text(text: String) -> void:
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	var msg: Dictionary = parsed
	match str(msg.get("type", "")):
		"joined":
			_handle_joined(msg)
		"state":
			_handle_state(msg)
		"ack":
			_handle_ack(msg)
		"error":
			_handle_error(msg)
		"pong":
			_update_time(msg.get("server_time"))


func _handle_joined(msg: Dictionary) -> void:
	_code = str(msg.get("code", ""))
	_token = str(msg.get("token", ""))
	_participant_id = str(msg.get("participant_id", ""))
	_role = str(msg.get("role", ""))
	_name = str(msg.get("name", ""))
	_language = str(msg.get("language", "ru"))
	_rev = int(msg.get("rev", 0))
	var state_value = msg.get("state")
	_state = state_value if typeof(state_value) == TYPE_DICTIONARY else {}
	_my_votes = _normalize_votes(msg.get("my_votes"))
	_update_time(msg.get("server_time"))
	_save_stored_session()
	_auth_request = {}
	_auth_sent = false
	_auth_deadline_ms = 0
	_joined = true
	_desired_online = true
	_reconnect_at_ms = 0
	_reconnect_delay_ms = RECONNECT_MIN_MS
	_last_ping_ms = Time.get_ticks_msec()
	if not _waiter.is_empty() and not _waiter.get("done", false):
		_waiter["done"] = true
		_waiter["ok"] = true
		_waiter["key"] = ""
		_waiter["args"] = []
	state_updated.emit()


func _handle_state(msg: Dictionary) -> void:
	if not _joined:
		return
	_update_time(msg.get("server_time"))
	var code := str(msg.get("code", ""))
	if not code.is_empty():
		_code = code
	_rev = int(msg.get("rev", _rev))
	var state_value = msg.get("state")
	if typeof(state_value) == TYPE_DICTIONARY:
		_state = state_value
	else:
		_state = {}
	_my_votes = _normalize_votes(msg.get("my_votes"))
	state_updated.emit()


func _handle_ack(msg: Dictionary) -> void:
	var cmd_id := int(msg.get("id", -1))
	var rev_value = msg.get("rev")
	if rev_value != null:
		_rev = maxi(_rev, int(rev_value))
	var entry = _pending_cmds.get(cmd_id)
	if entry == null:
		return
	_pending_cmds.erase(cmd_id)
	entry["done"] = true
	entry["ok"] = msg.get("ok") == true
	var error_value = msg.get("error")
	entry["error"] = "" if error_value == null else str(error_value)


func _handle_error(msg: Dictionary) -> void:
	var key := str(msg.get("key", "error"))
	var args_value = msg.get("args", [])
	var args: Array = args_value if typeof(args_value) == TYPE_ARRAY else []
	_fail_auth(key, args)


func _normalize_votes(value) -> Dictionary:
	var result: Dictionary = {}
	if typeof(value) != TYPE_DICTIONARY:
		return result
	var votes: Dictionary = value
	for key in votes.keys():
		var choice_value = votes[key]
		if typeof(choice_value) == TYPE_INT or typeof(choice_value) == TYPE_FLOAT:
			result[str(key)] = int(choice_value)
	return result


func _update_time(value) -> void:
	if typeof(value) == TYPE_INT or typeof(value) == TYPE_FLOAT:
		_server_offset = float(value) - Time.get_unix_time_from_system()
		_offset_set = true


# ---------------------------------------------------------------------------
# Transport helpers
# ---------------------------------------------------------------------------


func _send_json(data: Dictionary) -> bool:
	if _ws == null:
		return false
	if _ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return false
	var err := _ws.send_text(JSON.stringify(data))
	return err == OK


func _resolve_url() -> String:
	if not OS.has_feature("web"):
		return DEFAULT_URL
	var configured = JavaScriptBridge.eval(
		"(typeof window !== 'undefined' && window.MY_MOVIE_API_URL) ? String(window.MY_MOVIE_API_URL) : ''",
		true,
	)
	var url := ""
	if configured != null:
		url = str(configured).strip_edges()
	if url.is_empty():
		var same_origin = JavaScriptBridge.eval(
			"(window.location.protocol === 'https:' ? 'wss://' : 'ws://') + window.location.host + '/ws'",
			true,
		)
		if same_origin != null:
			url = str(same_origin)
		if url.is_empty():
			return DEFAULT_URL
		return url
	if url.begins_with("https://"):
		url = "wss://" + url.substr(8)
	elif url.begins_with("http://"):
		url = "ws://" + url.substr(7)
	elif not url.contains("://"):
		var origin = JavaScriptBridge.eval(
			"(window.location.protocol === 'https:' ? 'wss://' : 'ws://') + window.location.host",
			true,
		)
		var prefix := "ws://127.0.0.1:8000" if origin == null else str(origin)
		if not url.begins_with("/"):
			url = "/" + url
		url = prefix + url
	if not url.ends_with("/ws"):
		if url.ends_with("/"):
			url += "ws"
		else:
			url += "/ws"
	return url


func _load_stored_session() -> void:
	if not FileAccess.file_exists(SESSION_PATH):
		return
	var file := FileAccess.open(SESSION_PATH, FileAccess.READ)
	if file == null:
		return
	var text := file.get_as_text()
	file.close()
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	var stored: Dictionary = parsed
	_saved_code = str(stored.get("code", "")).strip_edges().to_upper()
	_saved_token = str(stored.get("token", ""))


func _save_stored_session() -> void:
	if _code.is_empty() or _token.is_empty():
		return
	_saved_code = _code
	_saved_token = _token
	var file := FileAccess.open(SESSION_PATH, FileAccess.WRITE)
	if file == null:
		return
	file.store_string(JSON.stringify({"code": _code, "token": _token}))
	file.close()


func _clear_stored_session() -> void:
	_saved_code = ""
	_saved_token = ""
	if FileAccess.file_exists(SESSION_PATH):
		DirAccess.remove_absolute(SESSION_PATH)

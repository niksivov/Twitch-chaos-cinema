extends Control

const Loc = preload("res://scripts/localization.gd")

const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const DRAFT_SCENE := "res://scenes/draft.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const REFRESH_INTERVAL := 0.5
const CARD_COLUMNS := 4
const CARD_GAP := 6
const CARD_HEIGHT := 180.0
const CARD_MIN_WIDTH := 100.0
const AVATAR_SIZE := 128.0
const MAX_VISIBLE_ROWS := 2

var _refresh_elapsed := REFRESH_INTERVAL
var _participants_signature := "__uninitialized__"
var _avatar_textures: Dictionary = {}
var _leaving := false

@onready var code_label: Label = $Center/Card/Margin/Content/CodeLabel
@onready var players_title: Label = $Center/Card/Margin/Content/PlayersTitle
@onready var players_scroll: ScrollContainer = (
	$Center/Card/Margin/Content/PlayersScroll
)
@onready var players_list: VBoxContainer = (
	$Center/Card/Margin/Content/PlayersScroll/PlayersList
)
@onready var guests_title: Label = $Center/Card/Margin/Content/GuestsTitle
@onready var start_button: Button = $Center/Card/Margin/Content/StartButton
@onready var start_hint: Label = $Center/Card/Margin/Content/StartHint


func _ready() -> void:
	if GameState.game_code.is_empty():
		SceneTransition.change_scene(REGISTRATION_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	code_label.text = Loc.t("lobby_code", [GameState.game_code])
	start_button.text = Loc.t("lobby_start_button")
	start_button.visible = GameState.is_host
	start_button.disabled = not GameState.is_host
	start_button.pressed.connect(_on_start_pressed)
	_refresh()
	_check_started()


func _process(delta: float) -> void:
	if _leaving:
		return
	_refresh_elapsed += delta
	if _refresh_elapsed < REFRESH_INTERVAL:
		return
	_refresh_elapsed = 0.0
	_refresh()
	_check_started()


func _refresh() -> void:
	var participants := GameState.get_participants(GameState.game_code)
	_sync_my_role(participants)

	var signature := ""
	for participant in participants:
		signature += "%s|%s|%s;" % [
			participant["name"],
			participant["role"],
			participant.get("avatar", ""),
		]
	if signature == _participants_signature:
		return
	_participants_signature = signature

	_clear_list(players_list)

	var players: Array[Dictionary] = []
	var guests_count := 0
	for participant in participants:
		if str(participant["role"]) == GameState.ROLE_GUEST:
			guests_count += 1
		else:
			players.append(participant)

	_fill_cards(players_list, players)
	_update_scroll_height(players_scroll, players_list)

	players_title.text = Loc.t(
		"lobby_players_title", [players.size(), GameState.MAX_PLAYERS]
	)
	guests_title.text = Loc.t(
		"lobby_guests_title", [guests_count, GameState.MAX_GUESTS]
	)

	_update_start_state(players.size())


func _sync_my_role(participants: Array[Dictionary]) -> void:
	if GameState.participant_id.is_empty():
		return
	for participant in participants:
		if str(participant.get("id", "")) != GameState.participant_id:
			continue
		var session_role := str(participant.get("role", ""))
		if session_role.is_empty() or session_role == GameState.role:
			return
		GameState.role = session_role
		GameState.is_host = session_role == GameState.ROLE_HOST
		if session_role == GameState.ROLE_GUEST:
			GameState.deck.clear()
		return


func _update_start_state(players_count: int) -> void:
	start_button.visible = GameState.is_host
	start_button.disabled = not GameState.is_host or players_count < 2
	if not GameState.is_host:
		start_hint.text = ""
		return
	if players_count < 2:
		start_hint.text = Loc.t("lobby_hint_need_two")
	elif players_count % 2 == 1:
		start_hint.text = Loc.t("lobby_hint_odd")
	else:
		start_hint.text = Loc.t("lobby_hint_even")


func _clear_list(list: VBoxContainer) -> void:
	for child in list.get_children():
		list.remove_child(child)
		child.queue_free()


func _fill_cards(list: VBoxContainer, participants: Array[Dictionary]) -> void:
	if participants.is_empty():
		_add_name(list, Loc.t("lobby_empty_players"), true)
		return

	var row: HBoxContainer = null
	for index in range(participants.size()):
		if index % CARD_COLUMNS == 0:
			row = HBoxContainer.new()
			row.add_theme_constant_override("separation", CARD_GAP)
			list.add_child(row)
		row.add_child(_create_card(participants[index]))

	var remainder := participants.size() % CARD_COLUMNS
	if remainder != 0:
		for _slot in range(CARD_COLUMNS - remainder):
			var spacer := Control.new()
			spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
			row.add_child(spacer)


func _update_scroll_height(
	scroll: ScrollContainer, list: VBoxContainer
) -> void:
	var row_count := 0
	for child in list.get_children():
		if child is HBoxContainer:
			row_count += 1
	var visible_rows := clampi(row_count, 1, MAX_VISIBLE_ROWS)
	scroll.custom_minimum_size.y = (
		visible_rows * CARD_HEIGHT + (visible_rows - 1) * CARD_GAP
	)


func _create_card(participant: Dictionary) -> VBoxContainer:
	var card := VBoxContainer.new()
	card.custom_minimum_size = Vector2(CARD_MIN_WIDTH, CARD_HEIGHT)
	card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	card.alignment = BoxContainer.ALIGNMENT_CENTER
	card.add_theme_constant_override("separation", 4)
	card.mouse_filter = Control.MOUSE_FILTER_IGNORE

	var avatar_icon := TextureRect.new()
	avatar_icon.custom_minimum_size = Vector2(AVATAR_SIZE, AVATAR_SIZE)
	avatar_icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	avatar_icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	avatar_icon.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	avatar_icon.texture = _avatar_texture(str(participant.get("avatar", "")))
	avatar_icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	card.add_child(avatar_icon)

	var label := Label.new()
	label.text = str(participant.get("name", ""))
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.max_lines_visible = 2
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	label.add_theme_font_size_override("font_size", 16)
	label.add_theme_color_override("font_color", Color(0.09, 0.23, 0.39, 1))
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	card.add_child(label)

	return card


func _avatar_texture(avatar: String) -> Texture2D:
	if avatar.is_empty():
		return null
	if _avatar_textures.has(avatar):
		return _avatar_textures[avatar] as Texture2D
	var texture := load("res://" + avatar) as Texture2D
	_avatar_textures[avatar] = texture
	return texture


func _add_name(list: VBoxContainer, text: String, muted := false) -> void:
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	label.add_theme_font_size_override("font_size", 18)
	var color := Color(0.24, 0.42, 0.58, 1) if muted else Color(0.09, 0.23, 0.39, 1)
	label.add_theme_color_override("font_color", color)
	list.add_child(label)


func _check_started() -> void:
	if not GameState.is_game_started(GameState.game_code):
		return
	if GameState.role == GameState.ROLE_GUEST:
		_open_waiting()
	else:
		_open_draft()


func _on_start_pressed() -> void:
	if not GameState.is_host or _leaving:
		return
	start_button.disabled = true
	var started: bool = await GameState.start_game(GameState.game_code)
	if not started:
		if _leaving or not is_inside_tree():
			return
		start_button.disabled = false
		start_hint.text = Loc.t("lobby_start_failed")
		return
	_open_draft()


func _open_draft() -> void:
	_go_to_scene(DRAFT_SCENE)


func _open_waiting() -> void:
	_go_to_scene(WAITING_SCENE)


func _go_to_scene(scene_path: String) -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(scene_path)

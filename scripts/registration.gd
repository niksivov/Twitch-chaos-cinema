extends Control

const Loc = preload("res://scripts/localization.gd")

const LOBBY_SCENE := "res://scenes/lobby.tscn"
const DRAFT_SCENE := "res://scenes/draft.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const FILM_CHOICE_SCENE := "res://scenes/film_choice.tscn"
const GAME_SCENE := "res://scenes/game.tscn"
const VOTING_SCENE := "res://scenes/voting.tscn"
const RESULTS_SCENE := "res://scenes/results.tscn"

var _create_error_key := ""
var _create_error_args: Array = []
var _join_error_key := ""
var _join_error_args: Array = []
var _busy := false
var _resuming := false

@onready var create_title: Label = (
	$CardsCenter/Cards/CreateCard/Margin/Content/CreateTitle
)
@onready var name_label: Label = (
	$CardsCenter/Cards/CreateCard/Margin/Content/NameLabel
)
@onready var name_edit: LineEdit = $CardsCenter/Cards/CreateCard/Margin/Content/NameEdit
@onready var create_button: Button = (
	$CardsCenter/Cards/CreateCard/Margin/Content/CreateButton
)
@onready var language_select: OptionButton = (
	$CardsCenter/Cards/CreateCard/Margin/Content/LanguageSelect
)
@onready var create_error_label: Label = (
	$CardsCenter/Cards/CreateCard/Margin/Content/ErrorLabel
)
@onready var join_title: Label = (
	$CardsCenter/Cards/JoinCard/Margin/Content/JoinTitle
)
@onready var join_name_label: Label = (
	$CardsCenter/Cards/JoinCard/Margin/Content/JoinNameLabel
)
@onready var join_name_edit: LineEdit = (
	$CardsCenter/Cards/JoinCard/Margin/Content/JoinNameEdit
)
@onready var code_label: Label = (
	$CardsCenter/Cards/JoinCard/Margin/Content/CodeLabel
)
@onready var code_edit: LineEdit = $CardsCenter/Cards/JoinCard/Margin/Content/CodeEdit
@onready var join_as_player_button: Button = (
	$CardsCenter/Cards/JoinCard/Margin/Content/JoinAsPlayerButton
)
@onready var join_as_guest_button: Button = (
	$CardsCenter/Cards/JoinCard/Margin/Content/JoinAsGuestButton
)
@onready var join_error_label: Label = (
	$CardsCenter/Cards/JoinCard/Margin/Content/ErrorLabel
)


func _ready() -> void:
	GameState.set_language(GameState.language)
	_setup_language_select()

	create_button.disabled = true
	create_button.pressed.connect(_on_create_pressed)
	name_edit.text_changed.connect(_on_name_changed)
	name_edit.text_submitted.connect(_on_name_submitted)

	join_as_player_button.disabled = true
	join_as_guest_button.disabled = true
	join_as_player_button.pressed.connect(
		_on_join_pressed.bind(GameState.ROLE_PLAYER)
	)
	join_as_guest_button.pressed.connect(
		_on_join_pressed.bind(GameState.ROLE_GUEST)
	)
	join_name_edit.text_changed.connect(_on_join_name_changed)
	join_name_edit.text_submitted.connect(_on_join_name_submitted)
	code_edit.text_changed.connect(_on_code_changed)
	code_edit.text_submitted.connect(_on_code_submitted)

	_apply_language()
	var pending_error := GameState.take_last_error()
	if not pending_error.is_empty():
		_show_remote_error(false, pending_error)
	await _try_resume()


func _try_resume() -> void:
	if not GameState.is_remote() or not GameState.has_saved_remote_session():
		return
	_resuming = true
	_relayout_buttons()
	var ok: bool = await GameState.resume_saved_session()
	if not is_inside_tree():
		return
	_resuming = false
	_relayout_buttons()
	if ok:
		_route_after_resume()
		return
	var err := GameState.take_last_error()
	if not err.is_empty():
		_show_remote_error(false, err)


func _route_after_resume() -> void:
	if not GameState.is_game_started(GameState.game_code):
		_open_lobby()
		return
	if VotingState.has_voting():
		if VotingState.get_voting_phase() == VotingState.VOTING_PHASE_FINISHED:
			SceneTransition.change_scene(RESULTS_SCENE)
		else:
			SceneTransition.change_scene(VOTING_SCENE)
		return
	if GameState.role == GameState.ROLE_GUEST:
		SceneTransition.change_scene(WAITING_SCENE)
		return
	if not GameState.is_player_drafted(GameState.game_code, GameState.participant_id):
		SceneTransition.change_scene(DRAFT_SCENE)
		return
	var current_round := GameState.get_current_round(GameState.game_code)
	if current_round == 2 and not GameState.has_film_rounds(GameState.game_code):
		if (
			FilmSelectionState.has_selection()
			and not FilmSelectionState.is_finished()
		):
			SceneTransition.change_scene(FILM_CHOICE_SCENE)
		else:
			SceneTransition.change_scene(WAITING_SCENE)
		return
	if not GameState.are_all_players_drafted(GameState.game_code):
		SceneTransition.change_scene(WAITING_SCENE)
		return
	if GameState.has_film_rounds(GameState.game_code):
		var required := GameState.get_round_film_count(current_round)
		var films_done := GameState.get_my_films_done()
		var film_ids := GameState.get_my_film_ids()
		if (
			films_done < required
			and film_ids.size() >= required
			and not film_ids[films_done].is_empty()
		):
			SceneTransition.change_scene(GAME_SCENE)
			return
	SceneTransition.change_scene(WAITING_SCENE)


func _setup_language_select() -> void:
	language_select.clear()
	language_select.add_item("Русский", 0)
	language_select.add_item("English", 1)
	language_select.select(1 if GameState.language == Loc.LANGUAGE_EN else 0)
	language_select.item_selected.connect(_on_language_selected)


func _apply_language() -> void:
	create_title.text = Loc.t("reg_create_title")
	name_label.text = Loc.t("reg_your_name")
	create_button.text = Loc.t("reg_create_button")
	join_title.text = Loc.t("reg_join_title")
	join_name_label.text = Loc.t("reg_your_name")
	code_label.text = Loc.t("reg_game_code")
	code_edit.placeholder_text = Loc.t("reg_code_placeholder")
	join_as_player_button.text = Loc.t("reg_join_as_player")
	join_as_guest_button.text = Loc.t("reg_join_as_guest")
	_refresh_create_error_label()
	_refresh_join_error_label()


func _on_language_selected(index: int) -> void:
	var selected_language := (
		Loc.LANGUAGE_EN if index == 1 else Loc.LANGUAGE_RU
	)
	GameState.set_language(selected_language)
	_apply_language()


func _on_name_changed(new_text: String) -> void:
	create_button.disabled = (
		_busy or _resuming or new_text.strip_edges().is_empty()
	)
	_clear_create_error()


func _on_name_submitted(_new_text: String) -> void:
	_on_create_pressed()


func _on_create_pressed() -> void:
	if _busy or _resuming:
		return
	var player_name := name_edit.text.strip_edges()
	if player_name.is_empty():
		_show_create_error("reg_err_name_required")
		return

	_busy = true
	_relayout_buttons()
	var code: String = await GameState.create_game(player_name, GameState.language)
	if not is_inside_tree():
		return
	_busy = false
	_relayout_buttons()
	if code.is_empty():
		if GameState.is_remote():
			_show_remote_error(true, GameState.take_last_error())
		else:
			_show_create_error("reg_err_create_failed")
		return
	_open_lobby()


func _on_join_name_changed(_new_text: String) -> void:
	_update_join_buttons()
	_clear_join_error()


func _on_join_name_submitted(_new_text: String) -> void:
	if code_edit.text.strip_edges().is_empty():
		code_edit.grab_focus()
	else:
		_on_join_pressed(GameState.ROLE_PLAYER)


func _on_code_changed(_new_text: String) -> void:
	_update_join_buttons()
	_clear_join_error()


func _on_code_submitted(_new_text: String) -> void:
	_on_join_pressed(GameState.ROLE_PLAYER)


func _relayout_buttons() -> void:
	create_button.disabled = (
		_busy or _resuming or name_edit.text.strip_edges().is_empty()
	)
	_update_join_buttons()


func _update_join_buttons() -> void:
	var can_join := (
		not join_name_edit.text.strip_edges().is_empty()
		and not code_edit.text.strip_edges().is_empty()
	)
	join_as_player_button.disabled = not can_join or _busy or _resuming
	join_as_guest_button.disabled = not can_join or _busy or _resuming


func _on_join_pressed(participant_role: String) -> void:
	if _busy or _resuming:
		return
	var participant_name := join_name_edit.text.strip_edges()
	if participant_name.is_empty():
		_show_join_error("reg_err_name_required")
		return

	var code := code_edit.text.strip_edges().to_upper()
	if code.is_empty():
		_show_join_error("reg_err_code_required")
		return

	_busy = true
	_relayout_buttons()
	var joined: bool = await GameState.join_game(
		code, participant_name, participant_role
	)
	if not is_inside_tree():
		return
	_busy = false
	_relayout_buttons()
	if not joined:
		if GameState.is_remote():
			_show_remote_error(false, GameState.take_last_error())
			return
		if not GameState.game_exists(code):
			_show_join_error("reg_err_game_not_found")
		else:
			var is_player := participant_role == GameState.ROLE_PLAYER
			var players_full := GameState.is_players_full(code)
			var guests_full := GameState.is_guests_full(code)
			var started := GameState.is_game_started(code)
			if is_player and started:
				if guests_full:
					_show_join_error(
						"reg_err_started_guests_full",
						[GameState.MAX_GUESTS],
					)
				else:
					_show_join_error("reg_err_started_can_spectate")
			elif is_player and players_full:
				if guests_full:
					_show_join_error(
						"reg_err_players_and_guests_full",
						[GameState.MAX_PLAYERS, GameState.MAX_GUESTS],
					)
				else:
					_show_join_error(
						"reg_err_players_full_can_spectate",
						[GameState.MAX_PLAYERS],
					)
			elif not is_player and guests_full:
				if not started and not players_full:
					_show_join_error(
						"reg_err_guests_full_can_play",
						[GameState.MAX_GUESTS],
					)
				else:
					_show_join_error(
						"reg_err_guests_full",
						[GameState.MAX_GUESTS],
					)
			else:
				_show_join_error("reg_err_join_failed")
		return
	_open_lobby()


func _show_remote_error(is_create: bool, err: Dictionary) -> void:
	var key := str(err.get("key", ""))
	if key.is_empty():
		key = "reg_err_create_failed" if is_create else "reg_err_join_failed"
	var args_value = err.get("args", [])
	var args: Array = []
	if typeof(args_value) == TYPE_ARRAY:
		args = (args_value as Array).duplicate()
	if is_create:
		_show_create_error(key, args)
	else:
		_show_join_error(key, args)


func _show_create_error(key: String, args: Array = []) -> void:
	_create_error_key = key
	_create_error_args = args.duplicate()
	_refresh_create_error_label()


func _show_join_error(key: String, args: Array = []) -> void:
	_join_error_key = key
	_join_error_args = args.duplicate()
	_refresh_join_error_label()


func _clear_create_error() -> void:
	_create_error_key = ""
	_create_error_args = []
	_refresh_create_error_label()


func _clear_join_error() -> void:
	_join_error_key = ""
	_join_error_args = []
	_refresh_join_error_label()


func _refresh_create_error_label() -> void:
	if _create_error_key.is_empty():
		create_error_label.text = Loc.t("reg_err_name_required")
		create_error_label.visible = false
		return
	create_error_label.text = Loc.t(_create_error_key, _create_error_args)
	create_error_label.visible = true


func _refresh_join_error_label() -> void:
	if _join_error_key.is_empty():
		join_error_label.text = Loc.t("reg_err_game_not_found")
		join_error_label.visible = false
		return
	join_error_label.text = Loc.t(_join_error_key, _join_error_args)
	join_error_label.visible = true


func _open_lobby() -> void:
	SceneTransition.change_scene(LOBBY_SCENE)

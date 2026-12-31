extends Control

const Loc = preload("res://scripts/localization.gd")

const REGISTRATION_SCENE := "res://scenes/registration.tscn"
const LOBBY_SCENE := "res://scenes/lobby.tscn"
const DRAFT_SCENE := "res://scenes/draft.tscn"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const VOTING_SCENE := "res://scenes/voting.tscn"

const ROW_HEIGHT := 36.0
const ROW_SEPARATION := 8
const MAX_TABLE_HEIGHT := 270.0
const REFRESH_INTERVAL := 0.25
const ROW_FONT_SIZE := 22
const WINNER_ROW_HEIGHT := 46.0
const WINNER_FONT_SIZE := 28
const WINNER_LABEL_FONT_SIZE := 16
const WINNER_LABEL_BG := Color(1.0, 0.95, 0.8, 1.0)
const WINNER_LABEL_TEXT_COLOR := Color(0.55, 0.36, 0.02, 1)
const TEXT_COLOR := Color(0.09, 0.23, 0.39, 1)
const MUTED_COLOR := Color(0.42, 0.52, 0.62, 1)
const FIRST_PLACE_COLOR := Color(0.72, 0.52, 0.08, 1)

var _refresh_elapsed := REFRESH_INTERVAL
var _leaving := false
var _displayed_round := 1
var _is_final := false

@onready var scroll: ScrollContainer = $Center/Page/Card/Margin/Content/Scroll
@onready var rows_box: VBoxContainer = (
	$Center/Page/Card/Margin/Content/Scroll/Rows
)
@onready var buttons: HBoxContainer = (
	$Center/Page/Card/Margin/Content/Buttons
)
@onready var place_header: Label = (
	$Center/Page/Card/Margin/Content/Header/PlaceHeader
)
@onready var player_header: Label = (
	$Center/Page/Card/Margin/Content/Header/PlayerHeader
)
@onready var restart_button: Button = (
	$Center/Page/Card/Margin/Content/Buttons/RestartButton
)
@onready var home_button: Button = (
	$Center/Page/Card/Margin/Content/Buttons/HomeButton
)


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
	if VotingState.get_voting_phase() != VotingState.VOTING_PHASE_FINISHED:
		_open_scene(VOTING_SCENE)
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	_displayed_round = GameState.get_current_round(GameState.game_code)
	_is_final = _displayed_round >= GameState.MATCH_ROUNDS

	place_header.text = Loc.t("results_place")
	player_header.text = Loc.t("results_player")
	restart_button.text = Loc.t("results_restart")
	home_button.text = Loc.t("results_home")
	buttons.visible = _is_final
	restart_button.visible = (
		_is_final
		and GameState.role != GameState.ROLE_GUEST
		and not GameState.participant_id.is_empty()
	)
	home_button.visible = _is_final
	restart_button.pressed.connect(_on_restart_pressed)
	home_button.pressed.connect(_on_home_pressed)
	_build_table()


func _process(delta: float) -> void:
	if _leaving:
		return
	_refresh_elapsed += delta
	if _refresh_elapsed < REFRESH_INTERVAL:
		return
	_refresh_elapsed = 0.0
	_check_state()


func _check_state() -> void:
	if GameState.game_code.is_empty():
		return
	if not GameState.game_exists(GameState.game_code):
		_open_scene(REGISTRATION_SCENE)
		return
	if not GameState.is_game_started(GameState.game_code):
		_open_scene(LOBBY_SCENE)
		return
	var round_number := GameState.get_current_round(GameState.game_code)
	var voting := VotingState.get_voting()
	if round_number != _displayed_round or voting.is_empty():
		_leave_for_round(round_number)
		return
	if str(voting.get("phase", "")) != VotingState.VOTING_PHASE_FINISHED:
		_open_scene(VOTING_SCENE)


func _leave_for_round(round_number: int) -> void:
	if _leaving:
		return
	if not _is_final and round_number > _displayed_round:
		if GameState.role == GameState.ROLE_GUEST:
			_open_scene(WAITING_SCENE)
		else:
			_open_scene(DRAFT_SCENE)
		return
	_open_scene(WAITING_SCENE)


func _on_restart_pressed() -> void:
	if (
		_leaving
		or GameState.participant_id.is_empty()
		or GameState.role == GameState.ROLE_GUEST
	):
		return
	restart_button.disabled = true
	home_button.disabled = true
	var restarted: bool = await MatchClock.restart_match()
	if not is_inside_tree() or _leaving:
		return
	if not restarted:
		restart_button.disabled = false
		home_button.disabled = false
		return
	_open_scene(LOBBY_SCENE)


func _on_home_pressed() -> void:
	if _leaving:
		return
	restart_button.disabled = true
	home_button.disabled = true
	GameState.reset_all()
	_open_scene(REGISTRATION_SCENE)


func _build_table() -> void:
	for child in rows_box.get_children():
		child.free()

	# Intermediate screens show the running total (after R1 it equals R1,
	# after R2 it is R1 + R2); the final screen shows all three rounds.
	var points := VotingState.get_player_points_total()
	var ranking: Array[Dictionary] = []
	for participant in GameState.get_participants(GameState.game_code):
		var participant_role := str(participant.get("role", ""))
		if (
			participant_role != GameState.ROLE_HOST
			and participant_role != GameState.ROLE_PLAYER
		):
			continue
		var participant_key := str(participant.get("id", ""))
		ranking.append(
			{
				"name": str(participant.get("name", "")),
				"points": int(points.get(participant_key, 0)),
			}
		)

	ranking.sort_custom(_sort_ranking)
	if ranking.is_empty():
		_add_empty_row()
		scroll.custom_minimum_size = Vector2(0, ROW_HEIGHT)
		return

	var last_points := -1
	var last_place := 0
	var winner_rows := 0
	for i in range(ranking.size()):
		var row: Dictionary = ranking[i]
		var row_points := int(row.get("points", 0))
		var place := i + 1
		if row_points == last_points:
			place = last_place
		else:
			last_place = place
		last_points = row_points
		var is_winner := _is_final and place == 1
		if is_winner:
			winner_rows += 1
		_add_row(place, str(row.get("name", "")), row_points, is_winner)

	scroll.custom_minimum_size = Vector2(
		0, _table_height(ranking.size(), winner_rows)
	)


func _sort_ranking(first: Dictionary, second: Dictionary) -> bool:
	var first_points := int(first.get("points", 0))
	var second_points := int(second.get("points", 0))
	if first_points != second_points:
		return first_points > second_points
	return (
		str(first.get("name", "")).nocasecmp_to(
			str(second.get("name", ""))
		) < 0
	)


func _add_row(
	place: int,
	player_name: String,
	points: int,
	is_winner: bool = false,
) -> void:
	var color := FIRST_PLACE_COLOR if place == 1 else TEXT_COLOR
	var row := HBoxContainer.new()
	row.custom_minimum_size = Vector2(
		0, WINNER_ROW_HEIGHT if is_winner else ROW_HEIGHT
	)
	row.add_theme_constant_override("separation", 12)

	row.add_child(
		_make_cell(
			str(place),
			100.0,
			HORIZONTAL_ALIGNMENT_CENTER,
			color,
		)
	)
	var name_cell := _make_cell(
		player_name,
		0.0 if is_winner else 430.0,
		HORIZONTAL_ALIGNMENT_LEFT,
		color,
		WINNER_FONT_SIZE if is_winner else ROW_FONT_SIZE,
	)
	name_cell.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	name_cell.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	name_cell.clip_text = true
	row.add_child(name_cell)
	if is_winner:
		row.add_child(_make_winner_badge())
	row.add_child(
		_make_cell(
			_format_points(points),
			180.0,
			HORIZONTAL_ALIGNMENT_RIGHT,
			color,
		)
	)

	rows_box.add_child(row)


func _make_winner_badge() -> PanelContainer:
	var badge := PanelContainer.new()
	badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.size_flags_horizontal = Control.SIZE_SHRINK_END
	badge.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var style := StyleBoxFlat.new()
	style.bg_color = WINNER_LABEL_BG
	style.border_color = FIRST_PLACE_COLOR
	style.border_width_left = 2
	style.border_width_top = 2
	style.border_width_right = 2
	style.border_width_bottom = 2
	style.corner_radius_top_left = 10
	style.corner_radius_top_right = 10
	style.corner_radius_bottom_right = 10
	style.corner_radius_bottom_left = 10
	style.content_margin_left = 10.0
	style.content_margin_top = 3.0
	style.content_margin_right = 10.0
	style.content_margin_bottom = 3.0
	badge.add_theme_stylebox_override("panel", style)
	var label := Label.new()
	label.text = Loc.t("results_winner")
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_size_override("font_size", WINNER_LABEL_FONT_SIZE)
	label.add_theme_color_override("font_color", WINNER_LABEL_TEXT_COLOR)
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.add_child(label)
	return badge


func _make_cell(
	text: String,
	width: float,
	alignment: HorizontalAlignment,
	color: Color,
	font_size: int = ROW_FONT_SIZE,
) -> Label:
	var label := Label.new()
	label.text = text
	label.custom_minimum_size = Vector2(width, 0)
	label.horizontal_alignment = alignment
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_size_override("font_size", font_size)
	label.add_theme_color_override("font_color", color)
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return label


func _add_empty_row() -> void:
	var label := Label.new()
	label.text = Loc.t("results_no_players")
	label.custom_minimum_size = Vector2(0, ROW_HEIGHT)
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_size_override("font_size", 20)
	label.add_theme_color_override("font_color", MUTED_COLOR)
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rows_box.add_child(label)


func _table_height(rows_count: int, winner_rows: int = 0) -> float:
	var separations := maxi(rows_count - 1, 0) * ROW_SEPARATION
	var height := (
		rows_count * ROW_HEIGHT
		+ winner_rows * (WINNER_ROW_HEIGHT - ROW_HEIGHT)
		+ separations
	)
	return minf(maxf(height, ROW_HEIGHT), MAX_TABLE_HEIGHT)


func _format_points(points: int) -> String:
	return Loc.format_points(points)


func _open_scene(scene_path: String) -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(scene_path)

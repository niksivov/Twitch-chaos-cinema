extends Control

const Loc = preload("res://scripts/localization.gd")

const CARD_SCENE = preload("res://scenes/components/actor_card.tscn")
const ACTORS_PATH = "res://actors.json"
const FILMS_PATH = "res://films.json"
const WAITING_SCENE := "res://scenes/waiting.tscn"
const DECK_SIZE = 7
const SLOT_COUNT = 3
const FILM_ROUNDS = 2
const TIMER_WARNING_SECONDS := 10.0
const TIMER_COLOR := Color(0.07, 0.2, 0.34, 1)
const TIMER_WARNING_COLOR := Color(0.72, 0.16, 0.14, 1)
const PLATE_TEXT_COLOR := Color(0.09, 0.23, 0.39, 1)
const PLATE_ERROR_COLOR := Color(0.65, 0.1, 0.1, 1)
const POLL_INTERVAL := 0.2

var _match_round := 1
var _deck_size := DECK_SIZE
var _film_count := FILM_ROUNDS
var _deck: Array[Dictionary] = []
var _deck_cards: Array[ActorCard] = []
var _all_actors: Array[Dictionary] = []
var _actors_by_id: Dictionary = {}
var _actors_by_name: Dictionary = {}
var _films_by_id: Dictionary = {}
var _selected_actor_id := ""
var _placed_by_slot: Dictionary = {}
var _slot_characters: Array[String] = []
var _round_number := 1
var _current_film_id := ""
var _time_left := 0.0
var _timer_expired := false
var _finishing := false
var _leaving := false
var _rules_active := false
var _poll_elapsed := 0.0

@onready var deck_box: HBoxContainer = $DeckArea/DeckSlots
@onready var ready_button: Button = $DeckArea/ReadyButton
@onready var subtitle: Label = $SubtitleCenter/SubtitlePlate/Subtitle
@onready var timer_label: Label = $TimerLabel
@onready var poster: TextureRect = $Board/PosterHolder/PosterFrame/Poster
@onready var film_title: Label = $Board/PosterHolder/FilmTitle
@onready var slot_nodes: Array[ActorSlot] = [
	$Board/Slots/Slot1 as ActorSlot,
	$Board/Slots/Slot2 as ActorSlot,
	$Board/Slots/Slot3 as ActorSlot,
]
@onready var cast_nodes: Array[ActorSlot] = [
	$Board/Cast/Cast1 as ActorSlot,
	$Board/Cast/Cast2 as ActorSlot,
	$Board/Cast/Cast3 as ActorSlot,
]


func _ready() -> void:
	if GameState.game_code.is_empty() or GameState.role == GameState.ROLE_GUEST:
		_open_waiting()
		return

	GameState.set_language(GameState.get_language(GameState.game_code))
	_match_round = GameState.get_current_round(GameState.game_code)
	_deck_size = GameState.get_round_deck_size(_match_round)
	_film_count = GameState.get_round_film_count(_match_round)
	var film_ids := GameState.get_my_film_ids()
	var films_done := GameState.get_my_films_done()
	if (
		films_done >= _film_count
		or film_ids.size() < _film_count
		or film_ids[films_done].is_empty()
	):
		_open_waiting()
		return

	_load_actors()
	_load_films()
	_deck = _collect_deck()
	_create_deck_cards()
	_setup_slots()
	ready_button.pressed.connect(_on_ready_pressed)
	_start_round(films_done + 1)
	_time_left = MatchClock.get_film_time_left()
	_update_timer_label()
	if _time_left <= 0.0 and MatchClock.is_film_time_up():
		_on_time_up()
		return
	var rules_stage := "game"
	if _match_round == 2:
		rules_stage = "game_r2"
	elif _match_round >= 3:
		rules_stage = "game_r3"
	if films_done == 0 and not GameState.has_rules_shown(rules_stage):
		await _show_rules(rules_stage)


func _show_rules(stage: String) -> void:
	_rules_active = true
	_update_ready_button()
	timer_label.visible = false
	await GameState.mark_rules_shown(stage)
	await MatchClock.pause_film_clock_for_rules()
	if not is_inside_tree() or _leaving:
		return
	RulesOverlay.play(stage)
	await RulesOverlay.finished
	if not is_inside_tree() or _leaving:
		return
	_rules_active = false
	if _timer_expired:
		return
	await MatchClock.anchor_film_clock_after_rules()
	if not is_inside_tree() or _leaving:
		return
	_time_left = MatchClock.get_film_time_left()
	_update_timer_label()
	_update_ready_button()
	timer_label.visible = true
	if _time_left <= 0.0 and MatchClock.is_film_time_up():
		_on_time_up()


func _process(delta: float) -> void:
	if _leaving or _rules_active:
		return

	_time_left = maxf(_time_left - delta, 0.0)
	_update_timer_label()
	_poll_elapsed += delta
	if _poll_elapsed < POLL_INTERVAL:
		return
	_poll_elapsed = 0.0

	_time_left = MatchClock.get_film_time_left()
	_update_timer_label()
	if _time_left <= 0.0 and not _timer_expired:
		_on_time_up()

	var films_done := GameState.get_my_films_done()
	if films_done >= _film_count and not _finishing:
		if _timer_expired:
			_open_waiting_after_delay()
		else:
			_open_waiting()
		return


func _update_timer_label() -> void:
	if _timer_expired:
		return
	var seconds := ceili(_time_left)
	timer_label.text = "%02d" % seconds
	var color := (
		TIMER_WARNING_COLOR if seconds <= TIMER_WARNING_SECONDS else TIMER_COLOR
	)
	timer_label.add_theme_color_override("font_color", color)


func _on_time_up() -> void:
	if _timer_expired or _leaving:
		return
	_timer_expired = true
	_time_left = 0.0
	timer_label.text = "00"
	timer_label.add_theme_color_override("font_color", TIMER_WARNING_COLOR)
	_set_plate_text(Loc.t("game_time_up"))

	for slot in slot_nodes:
		slot.set_interactive(false)
	for card in _deck_cards:
		card.set_interactive(false)
	_update_ready_button()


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
	_all_actors = GameState.get_actors_list()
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


func _collect_deck() -> Array[Dictionary]:
	var result: Array[Dictionary] = []

	var deck_ids := MatchClock.get_my_deck_ids()
	for actor_id in deck_ids:
		var actor := _find_actor(actor_id)
		if actor.is_empty():
			continue
		result.append(actor)
		if result.size() >= _deck_size:
			break
	if not result.is_empty():
		return result

	if not GameState.deck.is_empty():
		for actor in GameState.deck:
			result.append(actor)
			if result.size() >= _deck_size:
				break
		return result

	print("Game: GameState пуст — использую тестовую команду")
	for actor in _all_actors:
		if result.size() >= _deck_size:
			break
		if actor.get("in_game") != true:
			continue
		if _photo_path(actor).is_empty():
			continue
		result.append(actor)

	if result.size() < _deck_size:
		push_error("В команде меньше %d актёров" % _deck_size)
	return result


func _create_deck_cards() -> void:
	for i in range(_deck_size):
		var card := CARD_SCENE.instantiate() as ActorCard
		deck_box.add_child(card)
		if i < _deck.size():
			card.set_interactive(true)
			card.setup(_deck[i], true)
			card.card_pressed.connect(_on_deck_card_pressed.bind(i))
		else:
			card.set_interactive(false)
			card.setup({}, true)
		_deck_cards.append(card)


func _setup_slots() -> void:
	for slot in slot_nodes:
		slot.set_interactive(true)
		slot.setup({})
		slot.slot_pressed.connect(_on_slot_pressed)

	for cast_slot in cast_nodes:
		cast_slot.set_interactive(false)
		cast_slot.setup({}, Loc.t("slot_no_data"))


func _start_round(round_number: int) -> void:
	_round_number = round_number
	_selected_actor_id = ""
	_placed_by_slot.clear()

	for cast_slot in cast_nodes:
		cast_slot.setup({}, Loc.t("slot_no_data"))

	var film_ids := GameState.get_my_film_ids()
	_current_film_id = ""
	if round_number - 1 < film_ids.size():
		_current_film_id = film_ids[round_number - 1]
	_show_film(_current_film_id)

	for i in range(slot_nodes.size()):
		var slot := slot_nodes[i]
		slot.set_interactive(true)
		slot.setup({}, Loc.t("slot_free"), _slot_character(i))

	var progress := MatchClock.get_film_progress(round_number)
	for i in range(mini(progress.size(), SLOT_COUNT)):
		var actor_id := progress[i]
		if actor_id.is_empty():
			continue
		var actor := _find_deck_actor(actor_id)
		if actor.is_empty():
			continue
		_placed_by_slot[i] = actor_id
		slot_nodes[i].setup(actor, Loc.t("slot_free"), _slot_character(i))

	_refresh_deck_cards()
	_update_plate_text()
	_update_ready_button()


func _show_film(film_id: String) -> void:
	_slot_characters.clear()
	var film_value = _films_by_id.get(film_id)
	if typeof(film_value) != TYPE_DICTIONARY:
		push_error("Фильм %s не найден" % film_id)
		poster.texture = null
		film_title.text = ""
		return

	var film: Dictionary = film_value
	GameState.film = film
	film_title.text = _film_title(film)

	var poster_path := str(film.get("poster", ""))
	if poster_path.is_empty():
		poster.texture = null
	else:
		poster.texture = load("res://" + poster_path) as Texture2D

	var roles := _in_game_roles(film)

	for i in range(cast_nodes.size()):
		var cast_slot := cast_nodes[i]
		if i >= roles.size():
			cast_slot.setup({}, Loc.t("slot_no_data"))
			_slot_characters.append("")
			continue
		var role: Dictionary = roles[i]
		_slot_characters.append(_role_character(role))
		cast_slot.setup(_make_cast_actor(role))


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


func _on_deck_card_pressed(actor: Dictionary, index: int) -> void:
	if _finishing or _timer_expired or _rules_active:
		return
	if index < 0 or index >= _deck_cards.size():
		return

	var actor_id := _actor_id(actor)
	if actor_id.is_empty() or _is_placed(actor_id):
		return

	if _selected_actor_id == actor_id:
		_selected_actor_id = ""
	else:
		_selected_actor_id = actor_id

	_refresh_deck_cards()


func _on_slot_pressed(slot: ActorSlot) -> void:
	if _finishing or _timer_expired or _rules_active:
		return

	var slot_index := slot_nodes.find(slot)
	if slot_index == -1:
		return

	if _placed_by_slot.has(slot_index):
		_placed_by_slot.erase(slot_index)
		slot.setup({}, Loc.t("slot_free"), _slot_character(slot_index))
		await _save_progress()
		if not is_inside_tree() or _leaving:
			return
		_refresh_deck_cards()
		_update_plate_text()
		_update_ready_button()
		return

	if _selected_actor_id.is_empty():
		return

	var actor := _find_deck_actor(_selected_actor_id)
	if actor.is_empty():
		return

	_placed_by_slot[slot_index] = _selected_actor_id
	slot.setup(actor, Loc.t("slot_free"), _slot_character(slot_index))
	_selected_actor_id = ""
	await _save_progress()
	if not is_inside_tree() or _leaving:
		return
	_refresh_deck_cards()
	_update_plate_text()
	_update_ready_button()


func _save_progress() -> void:
	var actor_ids: Array[String] = []
	for slot_index in range(SLOT_COUNT):
		actor_ids.append(str(_placed_by_slot.get(slot_index, "")))
	await MatchClock.save_film_progress(_round_number, actor_ids)


func _on_ready_pressed() -> void:
	if _finishing or _timer_expired or _rules_active or _leaving:
		return
	if _placed_by_slot.size() < SLOT_COUNT:
		return
	await _finish_round()


func _finish_round() -> void:
	if _finishing or _timer_expired:
		return
	_finishing = true
	_update_ready_button()

	var actor_ids: Array[String] = []
	for slot_index in range(SLOT_COUNT):
		actor_ids.append(str(_placed_by_slot.get(slot_index, "")))

	var saved: bool = await GameState.save_film_lineup(
		_round_number, _current_film_id, actor_ids
	)
	if not is_inside_tree() or _leaving:
		return
	if not saved:
		push_error("Не удалось сохранить подбор фильма")
		_finishing = false
		_set_plate_text(Loc.t("game_save_error"), true)
		_update_ready_button()
		return

	for slot in slot_nodes:
		slot.set_interactive(false)
	for card in _deck_cards:
		card.set_interactive(false)
	_set_plate_text(Loc.t("game_film_ready", [_round_number]))

	var marked: bool = await GameState.mark_film_done(_round_number)
	if not is_inside_tree() or _leaving:
		return
	if not marked:
		push_error("Не удалось отметить готовность фильма")

	await get_tree().create_timer(0.9).timeout
	if not is_inside_tree() or _leaving:
		return

	if _round_number >= _film_count:
		_open_waiting()
		return

	if MatchClock.is_film_time_up() or GameState.get_my_films_done() >= _film_count:
		_finishing = false
		_on_time_up()
		return

	_finishing = false
	_start_round(_round_number + 1)


func _open_waiting() -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	SceneTransition.change_scene(WAITING_SCENE)


func _open_waiting_after_delay() -> void:
	if _leaving:
		return
	_leaving = true
	set_process(false)
	await get_tree().create_timer(0.9).timeout
	SceneTransition.change_scene(WAITING_SCENE)


func _refresh_deck_cards() -> void:
	for i in range(_deck_cards.size()):
		var card := _deck_cards[i]
		if i >= _deck.size():
			continue

		var actor_id := _actor_id(_deck[i])
		var is_placed := _is_placed(actor_id)
		card.set_interactive(not is_placed)
		card.modulate = (
			Color(1, 1, 1, 0.35) if is_placed else Color(1, 1, 1)
		)
		card.self_modulate = (
			Color(1.0, 0.84, 0.42)
			if actor_id == _selected_actor_id
			else Color(1, 1, 1)
		)


func _update_plate_text() -> void:
	_set_plate_text(
		Loc.t(
			"game_plate",
			[_round_number, _placed_by_slot.size(), SLOT_COUNT],
		)
	)


func _set_plate_text(text: String, is_error: bool = false) -> void:
	subtitle.text = text
	subtitle.add_theme_color_override(
		"font_color", PLATE_ERROR_COLOR if is_error else PLATE_TEXT_COLOR
	)


func _update_ready_button() -> void:
	ready_button.text = Loc.t("game_ready_button")
	ready_button.disabled = (
		_placed_by_slot.size() < SLOT_COUNT
		or _finishing
		or _timer_expired
		or _rules_active
		or _leaving
	)


func _slot_character(index: int) -> String:
	if index < 0 or index >= _slot_characters.size():
		return ""
	return _slot_characters[index]


func _find_actor(actor_id: String) -> Dictionary:
	var value = _actors_by_id.get(actor_id)
	if typeof(value) != TYPE_DICTIONARY:
		return {}
	var actor: Dictionary = value
	return actor


func _find_deck_actor(actor_id: String) -> Dictionary:
	for actor in _deck:
		if _actor_id(actor) == actor_id:
			return actor
	return {}


func _is_placed(actor_id: String) -> bool:
	return _placed_by_slot.values().has(actor_id)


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

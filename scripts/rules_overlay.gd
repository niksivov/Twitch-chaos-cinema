extends CanvasLayer

const Loc = preload("res://scripts/localization.gd")

signal finished

const HOLD_TIME := 5.0
const FADE_IN_TIME := 0.22
const FADE_OUT_TIME := 0.28
const CARD_WIDTH := 900.0

const BACKDROP_COLOR := Color(0.02, 0.09, 0.16, 0.66)
const CARD_BACKGROUND := Color(1, 1, 1, 0.97)
const CARD_BORDER := Color(0.09, 0.23, 0.39, 1.0)
const TITLE_COLOR := Color(0.07, 0.2, 0.34, 1.0)
const BODY_COLOR := Color(0.18, 0.36, 0.54, 1.0)
const DIVIDER_COLOR := Color(0.09, 0.23, 0.39, 0.14)
const BADGE_TEXT := Color(1, 1, 1, 1.0)

# Deep palette accents: teal, gold, lilac, film blue.
const ACCENT_COLORS := [
	Color(0.169, 0.561, 0.659, 1.0),
	Color(0.722, 0.522, 0.078, 1.0),
	Color(0.486, 0.361, 0.769, 1.0),
	Color(0.247, 0.494, 0.678, 1.0),
]

const RULES := {
	"draft": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Собери команду из 7 актёров",
				"body": (
					"На каждом шаге — 3 кандидата и 15 секунд на выбор. "
					+ "Не успеешь — игра выберет случайно."
				),
			},
		],
	},
	"game": {
		"title": "Правила игры",
		"items": [
			{
				"number": 2,
				"title": "Предложи своих актёров на известные роли",
				"body": (
					"В каждом фильме 3 роли. Распредели по ним актёров "
					+ "из своей команды. На оба фильма — 60 секунд."
				),
			},
		],
	},
	"voting": {
		"title": "Правила игры",
		"items": [
			{
				"number": 3,
				"title": "Голосуй и получай голоса",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
			{
				"number": 4,
				"title": "Набери больше всех очков",
				"body": (
					"Очки за фильм зависят от доли голосов — "
					+ "1 000 за каждый."
				),
			},
		],
	},
	"voting_guest": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Голосуй",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
		],
	},
	"draft_r2": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Собери команду из 7 актёров",
				"body": (
					"На каждом шаге — 3 кандидата и 15 секунд на выбор. "
					+ "Не успеешь — игра выберет случайно."
				),
			},
		],
	},
	"film_choice": {
		"title": "Правила игры",
		"items": [
			{
				"number": 2,
				"title": "Исключи один фильм",
				"body": (
					"Игроки по очереди исключат по одному фильму. "
					+ "На ход — 15 секунд; не успеешь — игра исключит "
					+ "случайный фильм."
				),
			},
			{
				"number": 3,
				"title": "Останутся два фильма",
				"body": (
					"Когда в списке останется два фильма, выбор закончится. "
					+ "Каждый игрок сыграет оба оставшихся фильма."
				),
			},
		],
	},
	"game_r2": {
		"title": "Правила игры",
		"items": [
			{
				"number": 4,
				"title": "Предложи своих актёров на известные роли",
				"body": (
					"В каждом фильме 3 роли. Распредели по ним актёров "
					+ "из своей команды. На оба фильма — 60 секунд."
				),
			},
		],
	},
	"voting_r2": {
		"title": "Правила игры",
		"items": [
			{
				"number": 5,
				"title": "Голосуй и получай голоса",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
			{
				"number": 6,
				"title": "Набери больше всех очков",
				"body": (
					"Очки за фильм зависят от доли голосов — "
					+ "2 000 за каждый."
				),
			},
		],
	},
	"voting_guest_r2": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Голосуй",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
		],
	},
	"draft_r3": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Собери команду из 4 актёров",
				"body": (
					"Выбери двух актёров: на каждом шаге — 3 кандидата и "
					+ "15 секунд на выбор. Не успеешь — игра выберет случайно. "
					+ "Ещё двое актёров достанутся команде случайно."
				),
			},
		],
	},
	"game_r3": {
		"title": "Правила игры",
		"items": [
			{
				"number": 2,
				"title": "Предложи своих актёров на известные роли",
				"body": (
					"В фильме 3 роли. Распредели по ним актёров из своей "
					+ "команды из 4 человек — один останется в запасе. "
					+ "На фильм — 60 секунд."
				),
			},
		],
	},
	"voting_r3": {
		"title": "Правила игры",
		"items": [
			{
				"number": 3,
				"title": "Голосуй и получай голоса",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
			{
				"number": 4,
				"title": "Набери больше всех очков",
				"body": (
					"Очки за фильм зависят от доли голосов — "
					+ "3 000 за каждый."
				),
			},
		],
	},
	"voting_guest_r3": {
		"title": "Правила игры",
		"items": [
			{
				"number": 1,
				"title": "Голосуй",
				"body": "Голосуй за лучший альтернативный актёрский состав.",
			},
		],
	},
}

const RULES_EN := {
	"draft": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Build a team of 7 actors",
				"body": (
					"At each step — 3 candidates and 15 seconds to choose. "
					+ "If time runs out, the game picks at random."
				),
			},
		],
	},
	"game": {
		"title": "Game Rules",
		"items": [
			{
				"number": 2,
				"title": "Suggest your actors for the famous roles",
				"body": (
					"Each film has 3 roles. Assign actors from your team "
					+ "to them. You have 60 seconds for both films."
				),
			},
		],
	},
	"voting": {
		"title": "Game Rules",
		"items": [
			{
				"number": 3,
				"title": "Vote and earn votes",
				"body": "Vote for the best alternative cast.",
			},
			{
				"number": 4,
				"title": "Score the most points",
				"body": (
					"Points for a film depend on the share of votes — "
					+ "1,000 for each."
				),
			},
		],
	},
	"voting_guest": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Vote",
				"body": "Vote for the best alternative cast.",
			},
		],
	},
	"draft_r2": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Build a team of 7 actors",
				"body": (
					"At each step — 3 candidates and 15 seconds to choose. "
					+ "If time runs out, the game picks at random."
				),
			},
		],
	},
	"film_choice": {
		"title": "Game Rules",
		"items": [
			{
				"number": 2,
				"title": "Exclude one film",
				"body": (
					"Players take turns excluding one film each. "
					+ "You have 15 seconds per turn; if time runs out, "
					+ "the game excludes a random film."
				),
			},
			{
				"number": 3,
				"title": "Two films will remain",
				"body": (
					"When two films remain in the list, the selection "
					+ "ends. Each player will play both remaining films."
				),
			},
		],
	},
	"game_r2": {
		"title": "Game Rules",
		"items": [
			{
				"number": 4,
				"title": "Suggest your actors for the famous roles",
				"body": (
					"Each film has 3 roles. Assign actors from your team "
					+ "to them. You have 60 seconds for both films."
				),
			},
		],
	},
	"voting_r2": {
		"title": "Game Rules",
		"items": [
			{
				"number": 5,
				"title": "Vote and earn votes",
				"body": "Vote for the best alternative cast.",
			},
			{
				"number": 6,
				"title": "Score the most points",
				"body": (
					"Points for a film depend on the share of votes — "
					+ "2,000 for each."
				),
			},
		],
	},
	"voting_guest_r2": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Vote",
				"body": "Vote for the best alternative cast.",
			},
		],
	},
	"draft_r3": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Build a team of 4 actors",
				"body": (
					"Pick two actors: at each step — 3 candidates and "
					+ "15 seconds to choose. If time runs out, the game "
					+ "picks at random. Two more actors will be assigned "
					+ "to the team at random."
				),
			},
		],
	},
	"game_r3": {
		"title": "Game Rules",
		"items": [
			{
				"number": 2,
				"title": "Suggest your actors for the famous roles",
				"body": (
					"The film has 3 roles. Assign actors from your team "
					+ "of 4 — one will stay on the bench. "
					+ "You have 60 seconds for the film."
				),
			},
		],
	},
	"voting_r3": {
		"title": "Game Rules",
		"items": [
			{
				"number": 3,
				"title": "Vote and earn votes",
				"body": "Vote for the best alternative cast.",
			},
			{
				"number": 4,
				"title": "Score the most points",
				"body": (
					"Points for a film depend on the share of votes — "
					+ "3,000 for each."
				),
			},
		],
	},
	"voting_guest_r3": {
		"title": "Game Rules",
		"items": [
			{
				"number": 1,
				"title": "Vote",
				"body": "Vote for the best alternative cast.",
			},
		],
	},
}

var _active := false
var _generation := 0
var _tween: Tween
var _root: Control
var _card: PanelContainer
var _content: VBoxContainer


func _ready() -> void:
	layer = 90
	process_mode = Node.PROCESS_MODE_ALWAYS
	_build_nodes()


func is_active() -> bool:
	return _active


func play(stage: String) -> void:
	var rules_source := RULES_EN if Loc.is_english() else RULES
	var rules_value = rules_source.get(stage)
	if typeof(rules_value) != TYPE_DICTIONARY:
		return
	var rules: Dictionary = rules_value

	_generation += 1
	var token := _generation
	if _tween != null and _tween.is_valid():
		_tween.kill()

	_build_content(rules)
	_active = true
	_root.visible = true
	_root.mouse_filter = Control.MOUSE_FILTER_STOP
	_root.modulate.a = 0.0
	_card.scale = Vector2(0.94, 0.94)
	_update_card_pivot()

	var hold := maxf(HOLD_TIME - FADE_IN_TIME - FADE_OUT_TIME, 0.0)
	_tween = create_tween()
	_tween.tween_property(_root, "modulate:a", 1.0, FADE_IN_TIME)
	_tween.parallel().tween_property(
		_card, "scale", Vector2.ONE, FADE_IN_TIME
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	_tween.tween_interval(hold)
	_tween.tween_property(_root, "modulate:a", 0.0, FADE_OUT_TIME)
	_tween.parallel().tween_property(
		_card, "scale", Vector2(0.98, 0.98), FADE_OUT_TIME
	).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	_tween.finished.connect(_on_presented.bind(token))


func _on_presented(token: int) -> void:
	if token != _generation:
		return
	_root.visible = false
	_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_active = false
	finished.emit()


func _build_nodes() -> void:
	_root = Control.new()
	_root.name = "Root"
	_root.visible = false
	_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.modulate = Color(1, 1, 1, 0)
	add_child(_root)
	_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var backdrop := ColorRect.new()
	backdrop.name = "Backdrop"
	backdrop.color = BACKDROP_COLOR
	backdrop.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(backdrop)
	backdrop.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var center := CenterContainer.new()
	center.name = "Center"
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(center)
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	_card = PanelContainer.new()
	_card.name = "Card"
	_card.custom_minimum_size = Vector2(CARD_WIDTH, 0.0)
	_card.mouse_filter = Control.MOUSE_FILTER_STOP
	center.add_child(_card)

	var card_style := StyleBoxFlat.new()
	card_style.bg_color = CARD_BACKGROUND
	card_style.border_width_left = 4
	card_style.border_width_top = 4
	card_style.border_width_right = 4
	card_style.border_width_bottom = 4
	card_style.border_color = CARD_BORDER
	card_style.corner_radius_top_left = 18
	card_style.corner_radius_top_right = 18
	card_style.corner_radius_bottom_right = 18
	card_style.corner_radius_bottom_left = 18
	card_style.shadow_color = Color(0, 0, 0, 0.25)
	card_style.shadow_size = 12
	card_style.shadow_offset = Vector2(0, 6)
	_card.add_theme_stylebox_override("panel", card_style)

	var margin := MarginContainer.new()
	margin.name = "Margin"
	margin.add_theme_constant_override("margin_left", 46)
	margin.add_theme_constant_override("margin_top", 36)
	margin.add_theme_constant_override("margin_right", 46)
	margin.add_theme_constant_override("margin_bottom", 40)
	_card.add_child(margin)

	_content = VBoxContainer.new()
	_content.name = "Content"
	_content.add_theme_constant_override("separation", 20)
	margin.add_child(_content)

	_card.resized.connect(_update_card_pivot)


func _update_card_pivot() -> void:
	if _card == null:
		return
	_card.pivot_offset = _card.size * 0.5


func _build_content(rules: Dictionary) -> void:
	for child in _content.get_children():
		_content.remove_child(child)
		child.queue_free()

	var title := Label.new()
	title.text = str(rules.get("title", ""))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 37)
	title.add_theme_color_override("font_color", TITLE_COLOR)
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_content.add_child(title)

	var divider := ColorRect.new()
	divider.custom_minimum_size = Vector2(0, 2)
	divider.color = DIVIDER_COLOR
	divider.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_content.add_child(divider)

	var items = rules.get("items", [])
	if typeof(items) != TYPE_ARRAY:
		return
	for item_value in items:
		if typeof(item_value) != TYPE_DICTIONARY:
			continue
		var item: Dictionary = item_value
		_content.add_child(_make_item(item))


func _make_item(item: Dictionary) -> HBoxContainer:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 20)
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE

	var number := int(item.get("number", 1))
	var accent: Color = ACCENT_COLORS[
		posmod(number - 1, ACCENT_COLORS.size())
	]

	var badge := PanelContainer.new()
	badge.custom_minimum_size = Vector2(52, 52)
	badge.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var badge_style := StyleBoxFlat.new()
	badge_style.bg_color = accent
	badge_style.corner_radius_top_left = 26
	badge_style.corner_radius_top_right = 26
	badge_style.corner_radius_bottom_right = 26
	badge_style.corner_radius_bottom_left = 26
	badge_style.shadow_color = Color(0, 0, 0, 0.14)
	badge_style.shadow_size = 3
	badge_style.shadow_offset = Vector2(0, 2)
	badge.add_theme_stylebox_override("panel", badge_style)
	row.add_child(badge)

	var number_label := Label.new()
	number_label.text = str(number)
	number_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	number_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	number_label.add_theme_font_size_override("font_size", 27)
	number_label.add_theme_color_override("font_color", BADGE_TEXT)
	number_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.add_child(number_label)

	var text_box := VBoxContainer.new()
	text_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	text_box.add_theme_constant_override("separation", 7)
	text_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(text_box)

	var heading := Label.new()
	heading.text = str(item.get("title", ""))
	heading.add_theme_font_size_override("font_size", 27)
	heading.add_theme_color_override("font_color", TITLE_COLOR)
	heading.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	heading.mouse_filter = Control.MOUSE_FILTER_IGNORE
	text_box.add_child(heading)

	var body := Label.new()
	body.text = str(item.get("body", ""))
	body.add_theme_font_size_override("font_size", 22)
	body.add_theme_color_override("font_color", BODY_COLOR)
	body.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	body.mouse_filter = Control.MOUSE_FILTER_IGNORE
	text_box.add_child(body)

	return row

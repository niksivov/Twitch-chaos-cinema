class_name ActorCard
extends PanelContainer

const Loc = preload("res://scripts/localization.gd")

signal card_pressed(actor: Dictionary)

var actor: Dictionary = {}

var _interactive := false
var _compact := false
var _show_films := false
var _photo_texture_path := ""

@onready var photo: TextureRect = $Layout/Photo
@onready var name_label: Label = $Layout/Name
@onready var films_box: VBoxContainer = $Layout/Films
@onready var film_labels: Array[Label] = [
	$Layout/Films/Film1 as Label,
	$Layout/Films/Film2 as Label,
	$Layout/Films/Film3 as Label,
]


func _ready() -> void:
	set_interactive(_interactive)


func set_interactive(value: bool) -> void:
	_interactive = value
	mouse_filter = Control.MOUSE_FILTER_STOP if value else Control.MOUSE_FILTER_IGNORE
	mouse_default_cursor_shape = (
		Control.CURSOR_POINTING_HAND if value else Control.CURSOR_ARROW
	)


func setup(
	actor_data: Dictionary, compact_mode: bool = false, show_films: bool = false
) -> void:
	actor = actor_data
	_compact = compact_mode
	_show_films = show_films and not compact_mode
	_apply_layout()
	_apply_films()

	if actor.is_empty():
		photo.texture = null
		_photo_texture_path = ""
		name_label.text = Loc.t("actor_empty")
		name_label.add_theme_color_override("font_color", Color(0.45, 0.55, 0.65))
		return

	name_label.add_theme_color_override("font_color", Color(0.09, 0.23, 0.39))

	var photo_value = actor.get("photo")
	var photo_path := str(photo_value) if photo_value != null else ""
	if photo_path.is_empty():
		photo.texture = null
		_photo_texture_path = ""
	elif photo_path != _photo_texture_path:
		_photo_texture_path = photo_path
		photo.texture = load("res://" + photo_path) as Texture2D

	name_label.text = Loc.actor_name(actor)


func _apply_films() -> void:
	var films: Array = []
	if _show_films and not actor.is_empty():
		var films_value = actor.get("top_films", [])
		if typeof(films_value) == TYPE_ARRAY:
			films = films_value

	var any_visible := false
	for index in range(film_labels.size()):
		var label := film_labels[index]
		if index >= films.size() or typeof(films[index]) != TYPE_DICTIONARY:
			label.text = ""
			label.visible = false
			continue
		var film: Dictionary = films[index]
		var title := Loc.film_title(film)
		var character := Loc.character_name(film)
		if title.is_empty() and character.is_empty():
			label.text = ""
			label.visible = false
			continue
		if character.is_empty():
			label.text = title
		elif title.is_empty():
			label.text = character
		else:
			label.text = "%s (%s)" % [title, character]
		label.visible = true
		any_visible = true
	films_box.visible = _show_films and any_visible


func _apply_layout() -> void:
	var layout := $Layout as VBoxContainer
	if _compact:
		custom_minimum_size = Vector2(150, 166)
		photo.custom_minimum_size = Vector2(134, 112)
		photo.size_flags_horizontal = Control.SIZE_FILL
		name_label.custom_minimum_size = Vector2(0, 34)
		name_label.add_theme_font_size_override("font_size", 12)
		layout.add_theme_constant_override("separation", 4)
		layout.alignment = BoxContainer.ALIGNMENT_BEGIN
	elif _show_films:
		custom_minimum_size = Vector2(350, 390)
		photo.custom_minimum_size = Vector2(168, 210)
		photo.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		name_label.custom_minimum_size = Vector2(0, 42)
		name_label.add_theme_font_size_override("font_size", 18)
		layout.add_theme_constant_override("separation", 5)
		layout.alignment = BoxContainer.ALIGNMENT_CENTER
	else:
		custom_minimum_size = Vector2(250, 384)
		photo.custom_minimum_size = Vector2(234, 310)
		photo.size_flags_horizontal = Control.SIZE_FILL
		name_label.custom_minimum_size = Vector2(0, 52)
		name_label.add_theme_font_size_override("font_size", 20)
		layout.add_theme_constant_override("separation", 6)
		layout.alignment = BoxContainer.ALIGNMENT_BEGIN


func _gui_input(event: InputEvent) -> void:
	if not _interactive:
		return
	if event is InputEventMouseButton:
		var mouse_event := event as InputEventMouseButton
		if mouse_event.pressed and mouse_event.button_index == MOUSE_BUTTON_LEFT:
			card_pressed.emit(actor)
			accept_event()

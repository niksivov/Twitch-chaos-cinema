class_name ActorSlot
extends PanelContainer

const Loc = preload("res://scripts/localization.gd")

signal slot_pressed(slot: ActorSlot)

var actor: Dictionary = {}

var _interactive := false
var _empty_hint := ""
var _character_override := ""
var _photo_texture_path := ""

@onready var photo: TextureRect = $Layout/PhotoFrame/Photo
@onready var plus_label: Label = $Layout/PhotoFrame/Plus
@onready var name_label: Label = $Layout/Text/Name
@onready var character_label: Label = $Layout/Text/Character


func _ready() -> void:
	set_interactive(_interactive)


func set_interactive(value: bool) -> void:
	_interactive = value
	mouse_filter = Control.MOUSE_FILTER_STOP if value else Control.MOUSE_FILTER_IGNORE
	mouse_default_cursor_shape = (
		Control.CURSOR_POINTING_HAND if value else Control.CURSOR_ARROW
	)
	_update_tooltip()


func setup(
	actor_data: Dictionary,
	empty_hint: String = "",
	character_override: String = ""
) -> void:
	actor = actor_data
	_empty_hint = empty_hint if not empty_hint.is_empty() else Loc.t("slot_free")
	_character_override = character_override
	if actor.is_empty():
		_show_empty()
	else:
		_show_actor()
	_update_tooltip()


func _show_empty() -> void:
	photo.texture = null
	_photo_texture_path = ""
	plus_label.visible = true
	name_label.text = (
		_empty_hint if not _empty_hint.is_empty() else Loc.t("slot_free")
	)
	name_label.add_theme_color_override("font_color", Color(0.42, 0.52, 0.62))
	var character := _character_text()
	character_label.text = character
	character_label.visible = not character.is_empty()


func _show_actor() -> void:
	plus_label.visible = false
	var photo_value = actor.get("photo")
	var photo_path := str(photo_value) if photo_value != null else ""
	if photo_path.is_empty():
		photo.texture = null
		_photo_texture_path = ""
	elif photo_path != _photo_texture_path:
		_photo_texture_path = photo_path
		photo.texture = load("res://" + photo_path) as Texture2D

	name_label.text = Loc.actor_name(actor)
	name_label.add_theme_color_override("font_color", Color(0.09, 0.23, 0.39))

	var character := _character_text()
	character_label.text = character
	character_label.visible = not character.is_empty()


func _character_text() -> String:
	if not _character_override.is_empty():
		return _character_override
	var character_value = actor.get("character")
	if character_value != null:
		return str(character_value)
	return ""


func _update_tooltip() -> void:
	if _interactive and not actor.is_empty():
		tooltip_text = Loc.t("slot_return_tooltip")
	else:
		tooltip_text = ""


func _gui_input(event: InputEvent) -> void:
	if not _interactive:
		return
	if event is InputEventMouseButton:
		var mouse_event := event as InputEventMouseButton
		if mouse_event.pressed and mouse_event.button_index == MOUSE_BUTTON_LEFT:
			slot_pressed.emit(self)
			accept_event()

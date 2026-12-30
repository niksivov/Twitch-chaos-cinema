extends CanvasLayer

const Loc = preload("res://scripts/localization.gd")

@onready var hint_label: Label = $TopBar/Row/Badge/Content/Hint
@onready var code_label: Label = $TopBar/Row/Badge/Content/CodeLabel


func _ready() -> void:
	if GameState.game_code.is_empty():
		visible = false
		return
	GameState.set_language(GameState.get_language(GameState.game_code))
	hint_label.text = Loc.t("badge_join_spectators")
	code_label.text = Loc.t("badge_code", [GameState.game_code])

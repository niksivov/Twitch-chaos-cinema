extends RefCounted

const LANGUAGE_RU := "ru"
const LANGUAGE_EN := "en"

static var _language := LANGUAGE_RU

const TRANSLATIONS := {
	"ru": {
		"reg_create_title": "Создать игру",
		"reg_create_button": "Создать игру",
		"reg_join_title": "Присоединиться к игре",
		"reg_your_name": "Ваше имя",
		"reg_game_code": "Код игры",
		"reg_code_placeholder": "4 символа",
		"reg_join_as_player": "Присоединиться как игрок",
		"reg_join_as_guest": "Присоединиться как зритель",
		"reg_err_name_required": "Введите ваше имя",
		"reg_err_create_failed": "Не удалось создать игру",
		"reg_err_code_required": "Введите код игры",
		"reg_err_game_not_found": "Игра с таким кодом не найдена",
		"reg_err_join_failed": "Не удалось присоединиться к игре",
		"reg_err_started_guests_full": (
			"Игра уже началась, зрителей уже максимум (%d)"
		),
		"reg_err_started_can_spectate": (
			"Игра уже началась, можно присоединиться как зритель"
		),
		"reg_err_players_and_guests_full": (
			"В игре уже максимум игроков (%d) и зрителей (%d)"
		),
		"reg_err_players_full_can_spectate": (
			"В игре уже максимум игроков (%d), можно присоединиться как зритель"
		),
		"reg_err_guests_full_can_play": (
			"В игре уже максимум зрителей (%d), можно присоединиться как игрок"
		),
		"reg_err_guests_full": "В игре уже максимум зрителей (%d)",
		"session_expired": (
			"Сессия истекла — создайте игру заново или присоединитесь по коду"
		),
		"rate_limited": "Слишком много запросов — подождите немного",
		"net_err_connection": "Нет соединения с сервером",
		"net_err_timeout": "Сервер не отвечает — попробуйте ещё раз",
		"lobby_code": "Код игры: %s",
		"lobby_players_title": "Игроки (%d/%d)",
		"lobby_guests_title": "Зрители (%d/%d)",
		"lobby_empty_players": "Пока никого",
		"lobby_hint_need_two": "Для старта нужно минимум 2 игрока",
		"lobby_hint_odd": (
			"Игроков нечётное число — последний станет зрителем"
		),
		"lobby_hint_even": "Игроков чётное число — можно начинать",
		"lobby_start_button": "Старт",
		"lobby_start_failed": (
			"Не удалось начать игру: нужно минимум 2 игрока"
		),
		"waiting_players": "Ожидание игроков…",
		"waiting_teams": "Собрано команд: %d из %d",
		"waiting_all_ready": "Все игроки готовы",
		"waiting_starting_choice": "Начинаем выбор фильмов…",
		"waiting_assigning_films": "Фильмы распределяются…",
		"waiting_round_new_teams": "Раунд %d · Собираем новые команды",
		"waiting_film_choice": "Выбор фильмов",
		"waiting_films_chosen_starting": (
			"Фильмы выбраны — начинаем игру…"
		),
		"waiting_players_excluding": (
			"Игроки исключают фильмы, которые не будут играть"
		),
		"waiting_voting": "Голосование",
		"waiting_finding_best": "Определяем лучшие подборы",
		"waiting_films_done": "Заполнено фильмов: %d из %d",
		"waiting_voting_starting": "Голосование начинается…",
		"waiting_players_filling": (
			"Игроки заполняют карточки к своим фильмам"
		),
		"waiting_wait_fill": (
			"Ожидаем, пока все игроки заполнят карточки"
		),
		"ticker_excluded_auto": "Случайно исключён фильм %s",
		"ticker_excluded": "Исключён фильм %s",
		"ticker_actor_picked": "Кто-то выбрал %s",
		"ticker_film_assigned": "Кому-то достался фильм %s",
		"slot_free": "Свободно",
		"slot_no_data": "Нет данных",
		"actor_empty": "Пусто",
		"slot_return_tooltip": "Нажмите, чтобы вернуть актёра в команду",
		"draft_start_failed": "Не удалось начать драфт",
		"draft_actors_open_failed": "Не удалось открыть actors.json",
		"draft_actors_corrupted": "actors.json повреждён",
		"draft_actors_no_list": "В actors.json нет списка актёров",
		"draft_actors_min": (
			"Нужно минимум %d актёров с фото и флагом «В игре»"
		),
		"draft_prompt": "Выбери актёра для команды (%d/%d)",
		"draft_selected": "Выбран: %s",
		"draft_team_complete": "Команда собрана: %d из %d",
		"fc_subtitle": "Выбор фильмов",
		"fc_my_turn": "Твой ход, исключи один фильм",
		"fc_exclude_tooltip": "Исключить фильм",
		"fc_wait_tooltip": "Сейчас ходит другой игрок",
		"fc_chip_current": " · сейчас выбирает",
		"fc_chip_done": " · уже выбрал",
		"player_fallback": "Игрок",
		"game_time_up": "Время вышло — фильмы заполняются автоматически",
		"game_save_error": "Не удалось сохранить фильм — попробуй ещё раз",
		"game_film_ready": "Фильм %d готов",
		"game_plate": "Фильм %d. Предложи своих актёров на роли (%d/%d)",
		"game_ready_button": "Готово",
		"voting_can_vote": "Выбери лучший вариант",
		"status_waiting": "Ожидание",
		"voting_save_failed": "Не удалось сохранить голос",
		"results_place": "МЕСТО",
		"results_player": "ИГРОК",
		"results_restart": "Сыграть ещё",
		"results_home": "На главную",
		"results_winner": "ПОБЕДИТЕЛЬ",
		"results_no_players": "Нет игроков",
		"badge_join_spectators": "Присоединяйтесь к зрителям",
		"badge_code": "Код: %s",
		"round_title": "Раунд %d",
	},
	"en": {
		"reg_create_title": "Create Game",
		"reg_create_button": "Create Game",
		"reg_join_title": "Join Game",
		"reg_your_name": "Your Name",
		"reg_game_code": "Game Code",
		"reg_code_placeholder": "4 characters",
		"reg_join_as_player": "Join as Player",
		"reg_join_as_guest": "Join as Spectator",
		"reg_err_name_required": "Enter your name",
		"reg_err_create_failed": "Could not create the game",
		"reg_err_code_required": "Enter the game code",
		"reg_err_game_not_found": "No game found with this code",
		"reg_err_join_failed": "Could not join the game",
		"reg_err_started_guests_full": (
			"The game has already started and the spectator limit is reached (%d)"
		),
		"reg_err_started_can_spectate": (
			"The game has already started. You can join as a spectator"
		),
		"reg_err_players_and_guests_full": (
			"The game already has the maximum number of players (%d) and spectators (%d)"
		),
		"reg_err_players_full_can_spectate": (
			"The game already has the maximum number of players (%d). You can join as a spectator"
		),
		"reg_err_guests_full_can_play": (
			"The game already has the maximum number of spectators (%d). You can join as a player"
		),
		"reg_err_guests_full": (
			"The game already has the maximum number of spectators (%d)"
		),
		"session_expired": (
			"The session has expired — create a game again or join by code"
		),
		"rate_limited": "Too many requests — please wait a bit",
		"net_err_connection": "No connection to the server",
		"net_err_timeout": "The server is not responding — please try again",
		"lobby_code": "Game Code: %s",
		"lobby_players_title": "Players (%d/%d)",
		"lobby_guests_title": "Spectators (%d/%d)",
		"lobby_empty_players": "No one yet",
		"lobby_hint_need_two": "At least 2 players are needed to start",
		"lobby_hint_odd": (
			"Odd number of players — the last one will become a spectator"
		),
		"lobby_hint_even": "Even number of players — ready to start",
		"lobby_start_button": "Start",
		"lobby_start_failed": (
			"Could not start the game: at least 2 players are needed"
		),
		"waiting_players": "Waiting for players…",
		"waiting_teams": "Teams assembled: %d of %d",
		"waiting_all_ready": "All players are ready",
		"waiting_starting_choice": "Starting film selection…",
		"waiting_assigning_films": "Assigning films…",
		"waiting_round_new_teams": "Round %d · Building new teams",
		"waiting_film_choice": "Film Selection",
		"waiting_films_chosen_starting": "Films selected — starting the game…",
		"waiting_players_excluding": (
			"Players are excluding films that won't be played"
		),
		"waiting_voting": "Voting",
		"waiting_finding_best": "Finding the best lineups",
		"waiting_films_done": "Films completed: %d of %d",
		"waiting_voting_starting": "Voting is starting…",
		"waiting_players_filling": (
			"Players are filling in their film lineups"
		),
		"waiting_wait_fill": (
			"Waiting for all players to finish their lineups"
		),
		"ticker_excluded_auto": "Film %s was excluded at random",
		"ticker_excluded": "Film %s was excluded",
		"ticker_actor_picked": "Someone picked %s",
		"ticker_film_assigned": "Someone was assigned the film %s",
		"slot_free": "Open",
		"slot_no_data": "No data",
		"actor_empty": "Empty",
		"slot_return_tooltip": "Click to return the actor to your team",
		"draft_start_failed": "Could not start the draft",
		"draft_actors_open_failed": "Could not open actors.json",
		"draft_actors_corrupted": "actors.json is corrupted",
		"draft_actors_no_list": "No actor list in actors.json",
		"draft_actors_min": (
			"At least %d actors with a photo and the \"In Game\" flag are required"
		),
		"draft_prompt": "Choose an actor for your team (%d/%d)",
		"draft_selected": "Selected: %s",
		"draft_team_complete": "Team complete: %d of %d",
		"fc_subtitle": "Film Selection",
		"fc_my_turn": "Your turn — exclude one film",
		"fc_exclude_tooltip": "Exclude this film",
		"fc_wait_tooltip": "Another player is choosing now",
		"fc_chip_current": " · choosing now",
		"fc_chip_done": " · already chose",
		"player_fallback": "Player",
		"game_time_up": "Time's up — films are being filled in automatically",
		"game_save_error": "Could not save the film — please try again",
		"game_film_ready": "Film %d is ready",
		"game_plate": "Film %d. Assign your actors to the roles (%d/%d)",
		"game_ready_button": "Ready",
		"voting_can_vote": "Choose the best option",
		"status_waiting": "Waiting",
		"voting_save_failed": "Could not save your vote",
		"results_place": "PLACE",
		"results_player": "PLAYER",
		"results_restart": "Play Again",
		"results_home": "Main Menu",
		"results_winner": "WINNER",
		"results_no_players": "No players",
		"badge_join_spectators": "Join as a spectator",
		"badge_code": "Code: %s",
		"round_title": "Round %d",
	},
}


static func normalize_language(language: String) -> String:
	return LANGUAGE_EN if language == LANGUAGE_EN else LANGUAGE_RU


static func set_language(language: String) -> void:
	_language = normalize_language(language)


static func get_language() -> String:
	return _language


static func is_english() -> bool:
	return _language == LANGUAGE_EN


static func t(key: String, args: Array = []) -> String:
	var table: Dictionary = TRANSLATIONS.get(_language, TRANSLATIONS[LANGUAGE_RU])
	var fallback: Dictionary = TRANSLATIONS[LANGUAGE_RU]
	var text := str(table.get(key, fallback.get(key, key)))
	if not args.is_empty():
		return text % args
	return text


static func film_title(film: Dictionary) -> String:
	if _language == LANGUAGE_EN:
		return _first_text([film.get("title_en"), film.get("title_ru")])
	return _first_text([film.get("title_ru"), film.get("title_en")])


static func actor_name(actor: Dictionary) -> String:
	if _language == LANGUAGE_EN:
		return _first_text([actor.get("name"), actor.get("name_ru")])
	return _first_text([actor.get("name_ru"), actor.get("name")])


static func role_actor_name(role: Dictionary, actor: Dictionary = {}) -> String:
	if _language == LANGUAGE_EN:
		return _first_text([
			role.get("actor"),
			actor.get("name"),
			role.get("actor_ru"),
			actor.get("name_ru"),
		])
	return _first_text([
		role.get("actor_ru"),
		actor.get("name_ru"),
		role.get("actor"),
		actor.get("name"),
	])


static func character_name(entry: Dictionary) -> String:
	if _language == LANGUAGE_EN:
		return _first_text([entry.get("character"), entry.get("character_ru")])
	return _first_text([entry.get("character_ru"), entry.get("character")])


static func format_points(points: int) -> String:
	var sign := "-" if points < 0 else ""
	var digits := str(absi(points))
	var separator := "," if _language == LANGUAGE_EN else " "
	var result := ""
	for index in range(digits.length()):
		if index > 0 and (digits.length() - index) % 3 == 0:
			result += separator
		result += digits[index]
	return sign + result


static func _first_text(values: Array) -> String:
	for value in values:
		if value == null:
			continue
		var text := str(value).strip_edges()
		if not text.is_empty():
			return text
	return ""

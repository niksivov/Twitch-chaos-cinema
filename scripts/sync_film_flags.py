# -*- coding: utf-8 -*-
"""Переносит плюсы/минусы и русские имена персонажей из films.xlsx в films.json.

Плюс/минус у фильма и у каждой роли хранится в поле ``in_game``:
``true`` — участвует, ``false`` — не участвует, ``null`` — не решено.

Если в films.xlsx есть столбцы «Персонаж i (рус)», оттуда же переносится
поле ``character_ru``. Пустая ячейка оставляет значение в films.json как есть.

Запуск:  py scripts/sync_film_flags.py
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B

FILM_FLAG = "В игре (фильм)"
ROLE_FLAG = "В игре (роль {})"
CHARACTER_RU = "Персонаж {} (рус)"
IMDB_HEADER = "IMDb"
ROLE_COUNT = 5


def load_marks() -> dict[str, dict]:
    import openpyxl

    path = B.ROOT / "films.xlsx"
    if not path.exists():
        return {}

    wb = openpyxl.load_workbook(path, read_only=True, data_only=True)
    ws = wb.active
    headers = [cell.value for cell in ws[1]]
    character_headers = [CHARACTER_RU.format(i) for i in range(1, ROLE_COUNT + 1)]
    try:
        url_idx = headers.index(IMDB_HEADER)
        film_idx = headers.index(FILM_FLAG)
        actor_idx = [headers.index(f"Актёр {i}") for i in range(1, ROLE_COUNT + 1)]
        role_idx = [
            headers.index(ROLE_FLAG.format(i)) for i in range(1, ROLE_COUNT + 1)
        ]
    except ValueError:
        wb.close()
        print("В films.xlsx нет нужных столбцов — films.json не изменён.")
        return {}

    if all(name in headers for name in character_headers):
        character_idx = [headers.index(name) for name in character_headers]
    else:
        character_idx = [None] * ROLE_COUNT

    marks = {}
    for row in ws.iter_rows(min_row=2, values_only=True):
        url = row[url_idx]
        if not url:
            continue
        film_id = str(url).rstrip("/").rsplit("/", 1)[-1]
        roles = {}
        for slot in range(ROLE_COUNT):
            actor = row[actor_idx[slot]]
            if not actor:
                continue
            ru_idx = character_idx[slot]
            ru_value = row[ru_idx] if ru_idx is not None else None
            roles[str(actor).strip()] = {
                "flag": B.flag_value(row[role_idx[slot]]),
                "character_ru": (
                    str(ru_value).strip() if ru_value is not None else ""
                ),
            }
        marks[film_id] = {
            "film": B.flag_value(row[film_idx]),
            "roles": roles,
            "has_character_ru": character_idx[0] is not None,
        }
    wb.close()
    return marks


def main() -> None:
    path = B.ROOT / "films.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    films = data.get("films", [])
    marks = load_marks()
    if not marks:
        return

    updated_characters = 0
    has_character_ru = any(item.get("has_character_ru") for item in marks.values())
    for film in films:
        film_marks = marks.get(film.get("id", ""))
        if not film_marks:
            continue
        film["in_game"] = film_marks["film"]
        for role in film.get("roles", []):
            actor = str(role.get("actor", "")).strip()
            role_marks = film_marks["roles"].get(actor, {})
            role["in_game"] = role_marks.get("flag")
            character_ru = role_marks.get("character_ru", "")
            if character_ru and role.get("character_ru") != character_ru:
                role["character_ru"] = character_ru
                updated_characters += 1

    path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")

    films_plus = sum(1 for film in films if film.get("in_game") is True)
    films_minus = sum(1 for film in films if film.get("in_game") is False)
    films_empty = sum(1 for film in films if film.get("in_game") is None)
    roles = [role for film in films for role in film.get("roles", [])]
    roles_plus = sum(1 for role in roles if role.get("in_game") is True)
    roles_minus = sum(1 for role in roles if role.get("in_game") is False)
    roles_empty = sum(1 for role in roles if role.get("in_game") is None)
    print(
        "Фильмы: "
        f"+{films_plus}, −{films_minus}, пусто {films_empty}; "
        f"роли: +{roles_plus}, −{roles_minus}, пусто {roles_empty}"
    )
    if has_character_ru:
        print(f"Русские имена персонажей: обновлено {updated_characters}")

    for film in films:
        selected = sum(
            1 for role in film.get("roles", []) if role.get("in_game") is True
        )
        if selected < 3:
            print(f"Мало ролей в игре: {film.get('title_ru')} — {selected}")


if __name__ == "__main__":
    main()

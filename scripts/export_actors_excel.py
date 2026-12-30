# -*- coding: utf-8 -*-
"""Экспорт actors.json в простой actors.xlsx: один лист, 28 столбцов."""
import json
from pathlib import Path

import openpyxl
from openpyxl.utils import get_column_letter

ROOT = Path(__file__).resolve().parent.parent
JSON_PATH = ROOT / "actors.json"
XLSX_PATH = ROOT / "actors.xlsx"

FILM_COUNT = 3
BASE_HEADERS = [
    "№",
    "ID IMDb",
    "Имя",
    "Имя по-русски",
    "Пол",
    "Код пола",
    "Гражданство",
    "Страна рождения",
    "Сумма голосов IMDb",
    "IMDb",
    "Wikidata",
    "Фото",
]
FILM_HEADERS = []
for _index in range(1, FILM_COUNT + 1):
    FILM_HEADERS += [
        f"Фильм {_index} (рус.)",
        f"Фильм {_index} (ориг.)",
        f"Год {_index}",
        f"Персонаж {_index} (рус.)",
        f"Персонаж {_index} (ориг.)",
    ]
HEADERS = BASE_HEADERS + FILM_HEADERS + ["В игре"]


def flag_mark(value) -> str | None:
    if value is True:
        return "+"
    if value is False:
        return "-"
    return None


def read_marks(ws) -> dict[str, object]:
    headers = [cell.value for cell in ws[1]]
    try:
        id_idx = headers.index("ID IMDb")
        flag_idx = headers.index("В игре")
    except ValueError:
        return {}
    marks = {}
    for row in ws.iter_rows(min_row=2, values_only=True):
        actor_id = row[id_idx]
        if actor_id:
            marks[str(actor_id).strip()] = row[flag_idx]
    return marks


def apply_column_widths(ws) -> None:
    ws.column_dimensions["D"].width = 30.57
    ws.column_dimensions["J"].width = 43.14
    ws.column_dimensions["L"].width = 22.14
    for offset, header in enumerate(FILM_HEADERS):
        column = get_column_letter(len(BASE_HEADERS) + 1 + offset)
        if header.startswith("Год "):
            ws.column_dimensions[column].width = 8.0
        elif header.endswith("(ориг.)"):
            ws.column_dimensions[column].width = 32.0
        else:
            ws.column_dimensions[column].width = 28.0
    ws.column_dimensions[get_column_letter(len(HEADERS))].width = 10.0


def main() -> None:
    data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
    actors = data.get("actors", [])
    if not actors:
        raise SystemExit("actors.json пуст")

    if XLSX_PATH.exists():
        wb = openpyxl.load_workbook(XLSX_PATH)
        ws = wb.active
        ws.title = "Актёры"
        existing_marks = read_marks(ws)
    else:
        wb = openpyxl.Workbook()
        ws = wb.active
        ws.title = "Актёры"
        ws.append(HEADERS)
        existing_marks = {}
        ws.freeze_panes = "E1"

    apply_column_widths(ws)
    for col, header in enumerate(HEADERS, 1):
        ws.cell(row=1, column=col, value=header)

    for row_idx, actor in enumerate(actors, start=2):
        mark = existing_marks.get(
            actor["id"], flag_mark(actor.get("in_game"))
        )
        values = [
            actor.get("rank"),
            actor.get("id"),
            actor.get("name"),
            actor.get("name_ru"),
            actor.get("gender_ru"),
            actor.get("gender"),
            ", ".join(actor.get("citizenship") or []),
            actor.get("birth_country"),
            actor.get("score"),
            actor.get("imdb_url"),
            actor.get("wikidata_id"),
            actor.get("photo"),
        ]
        top_films = actor.get("top_films") or []
        for index in range(FILM_COUNT):
            if index < len(top_films):
                film = top_films[index]
                values += [
                    film.get("title_ru") or film.get("title_en") or "",
                    film.get("title_en") or "",
                    film.get("year"),
                    film.get("character_ru") or film.get("character") or "",
                    film.get("character") or "",
                ]
            else:
                values += ["", "", None, "", ""]
        values.append(mark)

        for col, value in enumerate(values, 1):
            ws.cell(row=row_idx, column=col, value=value)

        imdb_url = actor.get("imdb_url")
        ws.cell(row=row_idx, column=10).hyperlink = imdb_url or None
        ws.cell(row=row_idx, column=11).hyperlink = None
        ws.cell(row=row_idx, column=12).hyperlink = None

    last_row = len(actors) + 1
    if ws.max_row > last_row:
        ws.delete_rows(last_row + 1, ws.max_row - last_row)
    last_col = get_column_letter(len(HEADERS))
    ws.auto_filter.ref = f"A1:{last_col}{last_row}"

    wb.save(XLSX_PATH)
    print(f"Записан actors.xlsx: {len(actors)} актёров, столбцов {len(HEADERS)}, строк {last_row}")


if __name__ == "__main__":
    main()

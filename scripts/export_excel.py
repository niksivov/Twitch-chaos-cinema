# -*- coding: utf-8 -*-
"""Экспорт actors.json в аккуратный Excel: актёры, топ-фильмы и описание данных."""
import json
from datetime import datetime
from pathlib import Path

from openpyxl import Workbook
from openpyxl.formatting.rule import DataBarRule, FormulaRule
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.worksheet.properties import PageSetupProperties
from openpyxl.worksheet.table import Table, TableStyleInfo

ROOT = Path(__file__).resolve().parent.parent
JSON_PATH = ROOT / "actors.json"
XLSX_PATH = ROOT / "actors.xlsx"

HEADER_FILL = PatternFill("solid", fgColor="1F3864")
HEADER_FONT = Font(name="Calibri", size=10, bold=True, color="FFFFFF")
SECTION_FILL = PatternFill("solid", fgColor="D9E2F3")
SECTION_FONT = Font(name="Calibri", size=11, bold=True, color="1F3864")
BODY_FONT = Font(name="Calibri", size=10)
MUTED_FONT = Font(name="Calibri", size=9, color="666666")
LINK_FONT = Font(name="Calibri", size=10, color="0563C1", underline="single")
THIN = Side(style="thin", color="D9D9D9")
BORDER = Border(left=THIN, right=THIN, top=THIN, bottom=THIN)
WRAP = Alignment(vertical="center", wrap_text=True)
CENTER = Alignment(horizontal="center", vertical="center", wrap_text=True)
TOP3_FILL = PatternFill("solid", fgColor="FFF2CC")


def as_text(value) -> str:
    return "" if value is None else str(value)


def join_list(value) -> str:
    if isinstance(value, list):
        return ", ".join(str(v) for v in value if v)
    return as_text(value)


def style_header(ws, row: int, columns: int) -> None:
    for col in range(1, columns + 1):
        cell = ws.cell(row=row, column=col)
        cell.fill = HEADER_FILL
        cell.font = HEADER_FONT
        cell.alignment = CENTER
        cell.border = BORDER
    ws.row_dimensions[row].height = 32


def set_widths(ws, widths: dict[int, float]) -> None:
    for col, width in widths.items():
        ws.column_dimensions[ws.cell(row=1, column=col).column_letter].width = width


def build_actors_sheet(wb: Workbook, actors: list[dict]) -> None:
    ws = wb.active
    ws.title = "Актёры"
    ws.sheet_properties.tabColor = "1F4E79"

    headers = [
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
    ws.append(headers)

    for actor in actors:
        ws.append(
            [
                actor.get("rank"),
                actor.get("id"),
                actor.get("name"),
                actor.get("name_ru"),
                actor.get("gender_ru"),
                actor.get("gender"),
                join_list(actor.get("citizenship")),
                actor.get("birth_country"),
                actor.get("score"),
                actor.get("imdb_url"),
                actor.get("wikidata_id"),
                actor.get("photo"),
            ]
        )

    last_row = ws.max_row
    style_header(ws, 1, len(headers))
    set_widths(
        ws,
        {
            1: 6, 2: 13, 3: 27, 4: 31, 5: 12, 6: 10, 7: 34, 8: 21,
            9: 19, 10: 38, 11: 13, 12: 27,
        },
    )

    for row in ws.iter_rows(min_row=2, max_row=last_row, max_col=len(headers)):
        for cell in row:
            cell.font = BODY_FONT
            cell.border = BORDER
            cell.alignment = WRAP
        ws.row_dimensions[row[0].row].height = 24

    for row in range(2, last_row + 1):
        for col in (1, 2, 5, 6):
            ws.cell(row=row, column=col).alignment = CENTER
        ws.cell(row=row, column=9).number_format = "#,##0"
        for col in (10, 11):
            cell = ws.cell(row=row, column=col)
            if not cell.value:
                continue
            if col == 11:
                cell.hyperlink = f"https://www.wikidata.org/wiki/{cell.value}"
            else:
                cell.hyperlink = cell.value
            cell.font = LINK_FONT

    table = Table(displayName="ActorsTable", ref=f"A1:L{last_row}")
    table.tableStyleInfo = TableStyleInfo(
        name="TableStyleMedium2",
        showFirstColumn=False,
        showLastColumn=False,
        showRowStripes=True,
        showColumnStripes=False,
    )
    ws.add_table(table)
    ws.freeze_panes = "C2"

    ws.conditional_formatting.add(
        f"I2:I{last_row}",
        DataBarRule(
            start_type="num",
            start_value=0,
            end_type="max",
            color="5B9BD5",
            showValue=True,
        ),
    )
    ws.conditional_formatting.add(
        f"A2:L{last_row}",
        FormulaRule(formula=["$A2<=3"], fill=TOP3_FILL),
    )

    ws.page_setup.orientation = "landscape"
    ws.page_setup.fitToWidth = 1
    ws.page_setup.fitToHeight = 0
    ws.sheet_properties.pageSetUpPr = PageSetupProperties(fitToPage=True)
    ws.print_title_rows = "1:1"


def build_about_sheet(wb: Workbook, data: dict) -> None:
    ws = wb.create_sheet("О данных")
    ws.sheet_properties.tabColor = "A6A6A6"
    ws.sheet_view.showGridLines = False

    ws.column_dimensions["A"].width = 31
    ws.column_dimensions["B"].width = 26
    ws.column_dimensions["C"].width = 62
    ws.column_dimensions["D"].width = 68

    ws["A1"] = "База актёров для киноигры"
    ws["A1"].font = Font(name="Calibri", size=20, bold=True, color="1F3864")
    ws["A2"] = f"Пилот: {data.get('count', len(data.get('actors', [])))} актёров"
    ws["A2"].font = Font(name="Calibri", size=11, color="666666")

    raw_date = data.get("generated_at")
    try:
        generated = datetime.fromisoformat(raw_date).strftime("%d.%m.%Y %H:%M UTC")
    except (TypeError, ValueError):
        generated = as_text(raw_date)

    stats = data.get("stats") or {}
    summary = [
        ("Собрано", generated),
        ("Записей", data.get("count", len(data.get("actors", [])))),
        ("Источники", "IMDb datasets · Wikidata · Wikimedia Commons"),
        (
            "Метрика",
            "Сумма голосов IMDb за фильмы, где актёр указан в главном составе",
        ),
    ]
    row = 4
    for label, value in summary:
        ws.cell(row=row, column=1, value=label).font = Font(
            name="Calibri", size=10, bold=True, color="1F3864"
        )
        cell = ws.cell(row=row, column=2, value=value)
        cell.font = BODY_FONT
        cell.alignment = Alignment(vertical="top", wrap_text=True)
        ws.merge_cells(start_row=row, start_column=2, end_row=row, end_column=4)
        ws.row_dimensions[row].height = 21
        row += 1

    row += 1
    ws.cell(row=row, column=1, value="Статистика сбора").font = SECTION_FONT
    ws.cell(row=row, column=1).fill = SECTION_FILL
    for col in range(2, 5):
        ws.cell(row=row, column=col).fill = SECTION_FILL
    row += 1

    stats_rows = [
        ("Фильмов с 500+ голосами", stats.get("movies")),
        ("Актёрских кредитов", stats.get("credits")),
        ("С фотографиями", stats.get("with_photo")),
        ("С полом", stats.get("with_gender")),
        ("С гражданством", stats.get("with_citizenship")),
        ("Со страной рождения", stats.get("with_birth_country")),
        ("Без фото", ", ".join(stats.get("missing_photo") or []) or "—"),
        ("Без пола", ", ".join(stats.get("missing_gender") or []) or "—"),
        ("Без страны и гражданства", ", ".join(stats.get("missing_country") or []) or "—"),
    ]
    for label, value in stats_rows:
        ws.cell(row=row, column=1, value=label).font = BODY_FONT
        cell = ws.cell(row=row, column=2, value=value)
        cell.font = BODY_FONT
        cell.alignment = Alignment(horizontal="left", vertical="center")
        if isinstance(value, int):
            cell.number_format = "#,##0"
        row += 1

    row += 1
    ws.cell(row=row, column=1, value="Поля и источники").font = SECTION_FONT
    ws.cell(row=row, column=1).fill = SECTION_FILL
    for col in range(2, 5):
        ws.cell(row=row, column=col).fill = SECTION_FILL
    row += 1

    field_headers = ["Колонка Excel", "Поле в actors.json", "Источник", "Что означает"]
    for col, title in enumerate(field_headers, 1):
        cell = ws.cell(row=row, column=col, value=title)
        cell.fill = HEADER_FILL
        cell.font = HEADER_FONT
        cell.alignment = CENTER
        cell.border = BORDER
    ws.row_dimensions[row].height = 28
    row += 1

    fields = [
        ("№", "rank", "IMDb", "Место в рейтинге по сумме голосов"),
        ("ID IMDb", "id", "IMDb", "Идентификатор nconst, например nm0000168"),
        ("Имя", "name", "IMDb", "Сценическое имя, как в титрах"),
        ("Имя по-русски", "name_ru", "Wikidata", "Русская подпись; в спорных случаях — заголовок ruwiki"),
        ("Пол", "gender_ru", "Wikidata P21", "Мужской или женский"),
        ("Код пола", "gender", "Wikidata P21", "male / female, строго бинарный"),
        ("Гражданство", "citizenship", "Wikidata P27", "Может быть несколько стран, включая натурализацию и почётные звания"),
        ("Страна рождения", "birth_country", "Wikidata P19 → P17", "Страна места рождения; может отличаться от гражданства"),
        ("Сумма голосов IMDb", "score", "IMDb", "Сумма голосов всех фильмов актёра"),
        ("IMDb", "imdb_url", "IMDb", "Ссылка на профиль"),
        ("Wikidata", "wikidata_id", "Wikidata", "QID сущности"),
        ("Фото", "photo", "Wikimedia Commons P18", "Путь к локальному файлу в папке photos/"),
    ]
    for name, key, source, description in fields:
        values = [name, key, source, description]
        for col, value in enumerate(values, 1):
            cell = ws.cell(row=row, column=col, value=value)
            cell.font = BODY_FONT
            cell.alignment = WRAP
            cell.border = BORDER
        ws.row_dimensions[row].height = 28
        row += 1

    row += 1
    ws.cell(row=row, column=1, value="Важные оговорки").font = SECTION_FONT
    ws.cell(row=row, column=1).fill = SECTION_FILL
    for col in range(2, 5):
        ws.cell(row=row, column=col).fill = SECTION_FILL
    row += 1

    notes = [
        "Гражданство и страна рождения — разные поля. Например, Киану Ривз имеет гражданство Канады, а родился в Ливане.",
        "Гражданство может включать натурализацию и почётные звания: у Тома Хэнкса есть Греция, у Сэмюэла Л. Джексона — Габон.",
        "Пол строго бинарный: male / female. Если в Wikidata нет мужского или женского значения P21, поле останется пустым, а не будет угадано по IMDb.",
        "Фотографии — свободные изображения с Wikimedia Commons, поэтому стиль и кадрирование различаются. При публикации нужна атрибуция.",
        "IMDb-датасеты бесплатны для личного/некоммерческого использования; для коммерческого проекта нужна лицензия IMDb.",
    ]
    for note in notes:
        cell = ws.cell(row=row, column=1, value="•")
        cell.font = BODY_FONT
        cell.alignment = Alignment(horizontal="center", vertical="top")
        cell = ws.cell(row=row, column=2, value=note)
        cell.font = BODY_FONT
        cell.alignment = Alignment(vertical="top", wrap_text=True)
        ws.merge_cells(start_row=row, start_column=2, end_row=row, end_column=4)
        ws.row_dimensions[row].height = 32
        row += 1

    ws.sheet_view.showGridLines = False


def main() -> None:
    with open(JSON_PATH, encoding="utf-8") as f:
        data = json.load(f)

    actors = data.get("actors", [])
    if not actors:
        raise SystemExit("В actors.json нет записей")

    wb = Workbook()
    build_actors_sheet(wb, actors)
    build_about_sheet(wb, data)

    wb.properties.title = "База актёров для киноигры"
    wb.properties.subject = "Пилот: 50 актёров"
    wb.properties.creator = "My Movie"
    wb.properties.description = (
        "IMDb datasets + Wikidata + Wikimedia Commons. "
        "Метрика: сумма голосов IMDb за фильмы, где актёр в главном составе."
    )

    wb.save(XLSX_PATH)
    print(f"Записан {XLSX_PATH.name}: {len(actors)} актёров, {XLSX_PATH.stat().st_size:,} байт")


if __name__ == "__main__":
    main()

# -*- coding: utf-8 -*-
"""
Сборщик базы популярных фильмов (дополняет существующую базу до TOP_N).

Этапы:
  1. Отбор TOP_N фильмов по числу голосов IMDb (movie, не adult, 500+ голосов).
  2. До 5 разных актёров на фильм из title.principals (actor/actress) по ordering;
     повторные кредиты одного актёра схлопываются до первой роли.
  3. Русские названия, постеры, русские имена актёров и персонажей —
     из data/films_cache.json (готовится scripts/enrich_films_cache.py).
  4. Слияние с текущими films.json и films.xlsx: уже существующие фильмы
     сохраняются как есть, новые добавляются в конец; дубли по IMDb ID исключены.
  5. Экспорт films.json и films.xlsx (один лист, без оформления).

Запуск:  py scripts/build_films.py   (сначала один раз py scripts/enrich_films_cache.py)
Переменные: TOP_N (по умолчанию 1000).
"""
import copy
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

import duckdb
import openpyxl

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
POSTERS = ROOT / "posters"
CACHE = DATA / "films_cache.json"
TOP_N = int(os.environ.get("TOP_N", "1000"))

FILM_FLAG = "В игре (фильм)"
ROLE_FLAG = "В игре (роль {})"
IMDB_HEADER = "IMDb"


def log(msg: str) -> None:
    print(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


def character_name(raw: str | None) -> str:
    if not raw:
        return ""
    try:
        values = json.loads(raw)
    except json.JSONDecodeError:
        return raw.strip()
    if isinstance(values, str):
        return values.strip()
    return " / ".join(str(v).strip() for v in values if str(v).strip())


def sql_path(path: Path) -> str:
    return str(path).replace("\\", "/").replace("'", "''")


def pick_top(limit: int) -> list[dict]:
    con = duckdb.connect(":memory:")
    con.execute("SET threads=4")
    con.execute("SET memory_limit='2GB'")
    con.execute(f"SET temp_directory='{sql_path(DATA / 'tmp')}'")
    basics = B.read_tsv("title.basics.tsv.gz", B.BASICS_COLS)
    ratings = B.read_tsv("title.ratings.tsv.gz", B.RATINGS_COLS)
    principals = B.read_tsv("title.principals.tsv.gz", B.PRINCIPALS_COLS)
    names = B.read_tsv("name.basics.tsv.gz", B.NAMES_COLS)

    log(f"Отбираю топ-{limit} фильмов по числу голосов IMDb...")
    film_rows = con.execute(
        f"""
        SELECT b.tconst, b.primaryTitle
        FROM {basics} b
        JOIN {ratings} r USING (tconst)
        WHERE b.titleType = 'movie' AND b.isAdult = '0'
          AND r.numVotes >= 500
        ORDER BY r.numVotes DESC, b.tconst
        LIMIT {limit}
        """
    ).fetchall()
    ids = [row[0] for row in film_rows]
    con.execute("CREATE TEMP TABLE selected (tconst VARCHAR)")
    con.executemany(
        "INSERT INTO selected VALUES (?)", [(film_id,) for film_id in ids]
    )

    log("Читаю роли (actor/actress) и имена актёров...")
    con.execute(
        f"""
        CREATE TEMP TABLE credits AS
        SELECT p.tconst, p.ordering, p.nconst, p.characters
        FROM {principals} p
        SEMI JOIN selected s ON s.tconst = p.tconst
        WHERE p.category IN ('actor', 'actress')
        """
    )
    rows = con.execute(
        f"""
        WITH first_credit AS (
            SELECT tconst, ordering, nconst, characters,
                   ROW_NUMBER() OVER (
                       PARTITION BY tconst, nconst ORDER BY ordering
                   ) AS actor_rn
            FROM credits
        ),
        ranked AS (
            SELECT tconst, ordering, nconst, characters,
                   ROW_NUMBER() OVER (
                       PARTITION BY tconst ORDER BY ordering
                   ) AS rn
            FROM first_credit
            WHERE actor_rn = 1
        )
        SELECT r.tconst, r.ordering, r.nconst, n.primaryName, r.characters
        FROM ranked r
        JOIN {names} n USING (nconst)
        WHERE r.rn <= 5
        ORDER BY r.tconst, r.ordering
        """
    ).fetchall()
    con.close()

    by_film: dict[str, list[dict]] = {film_id: [] for film_id in ids}
    for tconst, _ordering, nconst, actor, characters in rows:
        by_film[tconst].append(
            {
                "actor": actor,
                "actor_id": nconst,
                "character": character_name(characters),
            }
        )
    return [
        {"id": film_id, "title_en": title, "roles": by_film.get(film_id, [])}
        for film_id, title in film_rows
    ]


def load_marks() -> dict[str, dict]:
    """Сохраняет плюсы/минусы из уже заполненного films.xlsx (ключ — IMDb ID)."""
    path = ROOT / "films.xlsx"
    if not path.exists():
        return {}

    wb = openpyxl.load_workbook(path, read_only=True, data_only=True)
    ws = wb.active
    headers = [cell.value for cell in ws[1]]
    try:
        url_idx = headers.index(IMDB_HEADER)
        film_idx = headers.index(FILM_FLAG)
        role_idx = [
            (headers.index(f"Актёр {i}"), headers.index(ROLE_FLAG.format(i)))
            for i in range(1, 6)
        ]
    except ValueError:
        wb.close()
        return {}

    marks = {}
    for row in ws.iter_rows(min_row=2, values_only=True):
        url = row[url_idx]
        if not url:
            continue
        film_id = str(url).rstrip("/").rsplit("/", 1)[-1]
        marks[film_id] = {
            "film": row[film_idx],
            "roles": {
                str(row[actor_idx]).strip(): row[flag_idx]
                for actor_idx, flag_idx in role_idx
                if row[actor_idx]
            },
        }
    wb.close()
    return marks


def load_old_films() -> dict[str, dict]:
    path = ROOT / "films.json"
    if not path.exists():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    result: dict[str, dict] = {}
    for item in data.get("films", []):
        if isinstance(item, dict) and str(item.get("id", "")).strip():
            result[str(item["id"])] = item
    return result


def find_poster(film_id: str) -> Path | None:
    for path in sorted(POSTERS.glob(f"{film_id}.*")):
        if path.suffix.lower() in (".jpg", ".jpeg", ".png", ".webp"):
            if path.stat().st_size > 5000:
                return path
    return None


def character_ru_for(
    cache: dict, film_id: str, actor_id: str, character_en: str
) -> tuple[str, bool]:
    value = cache.get("characters", {}).get(f"{film_id}|{actor_id}")
    text = str(value or "").strip()
    if text:
        return text, True
    return character_en, False


def sync_old_role_character_ru(
    role: dict, character_ru: str
) -> None:
    updated: dict = {}
    for key, value in role.items():
        if key == "character_ru":
            continue
        updated[key] = value
        if key == "character":
            updated["character_ru"] = character_ru
    if "character_ru" not in updated:
        updated["character_ru"] = character_ru
    role.clear()
    role.update(updated)


def flag_mark(value) -> str | None:
    if value is True:
        return "+"
    if value is False:
        return "-"
    return None


def main() -> None:
    POSTERS.mkdir(exist_ok=True)
    cache = json.loads(CACHE.read_text(encoding="utf-8"))
    films = pick_top(TOP_N)
    old_films = load_old_films()
    marks = load_marks()

    out_films: list[dict] = []
    problems: list[str] = []
    seen_ids: set[str] = set()

    for rank, film in enumerate(films, start=1):
        film_id = film["id"]
        if film_id in seen_ids:
            problems.append(f"{film_id}: дубль фильма в выборке — пропущен")
            continue
        seen_ids.add(film_id)

        old = old_films.get(film_id)
        if old is not None:
            # Старые записи сохраняются, но дополняются русскими именами персонажей.
            record = copy.deepcopy(old)
            if int(old.get("rank", 0)) != rank:
                problems.append(
                    f"{film_id}: старый ранг {old.get('rank')} != новый {rank}"
                )
            meta_by_actor = {
                str(role.get("actor", "")).strip(): role
                for role in film["roles"]
            }
            for old_role in record.get("roles", []):
                if not isinstance(old_role, dict):
                    continue
                actor = str(old_role.get("actor", "")).strip()
                meta = meta_by_actor.get(actor)
                if meta is None:
                    problems.append(
                        f"{film_id}: роль {actor} не найдена в текущих данных IMDb"
                    )
                    continue
                character_en = str(
                    old_role.get("character") or meta.get("character") or ""
                )
                character_ru, resolved = character_ru_for(
                    cache, film_id, meta["actor_id"], character_en
                )
                if not resolved:
                    problems.append(
                        f"{film_id}: нет русского персонажа {actor} ({character_en})"
                    )
                sync_old_role_character_ru(old_role, character_ru)
            out_films.append(record)
            continue

        meta = cache.get("films", {}).get(film_id, {})
        title_ru = str(meta.get("title_ru") or "").strip()
        if not title_ru:
            problems.append(f"{film_id}: нет русского названия")
            title_ru = film["title_en"]

        film_marks = marks.get(film_id, {})
        film_mark = film_marks.get("film") if film_marks else None
        old_role_marks = film_marks.get("roles", {}) if film_marks else {}

        roles = []
        role_actors: set[str] = set()
        for role in film["roles"]:
            actor = role["actor"]
            if actor in role_actors:
                problems.append(f"{film_id}: повтор актёра {actor}")
                continue
            role_actors.add(actor)
            actor_ru = str(
                cache.get("people", {}).get(role["actor_id"]) or ""
            ).strip()
            if not actor_ru:
                problems.append(
                    f"{film_id}: нет русского имени {role['actor']} ({role['actor_id']})"
                )
                actor_ru = actor
            if not role["character"]:
                problems.append(f"{film_id}: нет персонажа {role['actor']}")
            character_ru, resolved = character_ru_for(
                cache, film_id, role["actor_id"], role["character"]
            )
            if not resolved:
                problems.append(
                    f"{film_id}: нет русского персонажа {role['actor']} "
                    f"({role['character']})"
                )
            roles.append(
                {
                    "actor": actor,
                    "actor_ru": actor_ru,
                    "character": role["character"],
                    "character_ru": character_ru,
                    "in_game": B.flag_value(old_role_marks.get(actor)),
                }
            )
        if len(roles) != 5:
            problems.append(f"{film_id}: ролей {len(roles)}, нужно 5")

        poster_path = find_poster(film_id)
        if poster_path is None:
            problems.append(f"{film_id}: постер не найден")
        out_films.append(
            {
                "rank": rank,
                "id": film_id,
                "title_ru": title_ru,
                "title_en": film["title_en"],
                "poster": (
                    poster_path.relative_to(ROOT).as_posix()
                    if poster_path is not None
                    else None
                ),
                "in_game": B.flag_value(film_mark),
                "roles": roles,
            }
        )
        log(f"{rank}. {title_ru} / {film['title_en']}")

    ranks = [int(item.get("rank", 0)) for item in out_films]
    if len(set(ranks)) != len(ranks):
        problems.append("Дублируются ранги фильмов")
    if len(seen_ids) != len(films):
        problems.append("Количество уникальных ID не совпадает с выборкой")

    out = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "source": "IMDb datasets + Wikidata + Wikimedia Commons",
        "metric": "число голосов IMDb",
        "count": len(out_films),
        "films": out_films,
    }
    (ROOT / "films.json").write_text(
        json.dumps(out, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    log(f"Записан films.json ({len(out_films)} фильмов)")

    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Фильмы"
    header = ["№", FILM_FLAG, "Название (рус)", "Название (англ)", "Постер"]
    for i in range(1, 6):
        header += [
            f"Актёр {i}",
            f"Актёр {i} (рус)",
            f"Персонаж {i}",
            f"Персонаж {i} (рус)",
            ROLE_FLAG.format(i),
        ]
    header.append(IMDB_HEADER)
    ws.append(header)

    for film in out_films:
        imdb_url = f"https://www.imdb.com/title/{film['id']}/"
        row = [
            film["rank"],
            flag_mark(film.get("in_game")),
            film["title_ru"],
            film["title_en"],
            film.get("poster"),
        ]
        for role in film.get("roles", []):
            row += [
                role.get("actor"),
                role.get("actor_ru"),
                role.get("character"),
                role.get("character_ru") or role.get("character"),
                flag_mark(role.get("in_game")),
            ]
        row.append(imdb_url)
        ws.append(row)
        ws.cell(row=ws.max_row, column=len(header)).hyperlink = imdb_url

    ws.freeze_panes = "E1"
    ws.auto_filter.ref = f"A1:{ws.cell(row=ws.max_row, column=len(header)).column_letter}{ws.max_row}"
    wb.save(ROOT / "films.xlsx")
    log("Записан films.xlsx")

    old_count = sum(1 for item in out_films if item["id"] in old_films)
    log(f"Сохранено старых записей: {old_count}, добавлено новых: {len(out_films) - old_count}")
    if problems:
        log(f"ПРОБЛЕМЫ ({len(problems)}):")
        for problem in problems[:50]:
            log(f"  {problem}")
        if len(problems) > 50:
            log(f"  ... и ещё {len(problems) - 50}")
    else:
        log(
            f"Проверка пройдена: {len(out_films)} фильмов, "
            "по 5 разных ролей, все поля заполнены."
        )


if __name__ == "__main__":
    main()

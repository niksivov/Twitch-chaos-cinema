# -*- coding: utf-8 -*-
"""
Топ-3 самых популярных фильма каждого актёра и персонажи (оригинал + русский).

Этапы:
  1. IMDb-датасеты через DuckDB: для каждого актёра берём 3 фильма
     (movie, не adult, 500+ голосов) с наибольшим числом голосов IMDb.
     Повторные кредиты в одном фильме схлопываются, основной ролью считается
     запись с минимальным ordering.
  2. Wikidata: русские названия фильмов и русские имена персонажей
     (P453 «character role» у утверждений P161 «cast member»).
  3. Если у персонажа нет русского имени в Wikidata — машинный перевод
     (Google Translate) с кэшем; при необходимости перевод можно поправить
     вручную в data/actor_top_films_cache.json -> "overrides".
  4. Машинные имена аккуратно нормализуются: заглавная буква, «г-н» →
     «Мистер», «г-жа» → «Мисс/Миссис», «доктор» → «Доктор» и т. п.

Запуск:  py scripts/build_actor_top_films.py
После него:  py scripts/export_actors_excel.py  (обновит actors.xlsx)
"""
import concurrent.futures
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

import duckdb

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B

ROOT = B.ROOT
DATA = B.DATA
ACTORS_PATH = ROOT / "actors.json"
CACHE_PATH = DATA / "actor_top_films_cache.json"

TOP_FILMS_COUNT = 3
MIN_VOTES = 500
WIKIDATA_BATCH_SIZE = 50
WIKIDATA_RETRY_BATCH_SIZE = 10
TRANSLATE_WORKERS = 5

SPARQL_PREFIXES = """
PREFIX wdt: <http://www.wikidata.org/prop/direct/>
PREFIX p: <http://www.wikidata.org/prop/>
PREFIX ps: <http://www.wikidata.org/prop/statement/>
PREFIX pq: <http://www.wikidata.org/prop/qualifier/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
PREFIX schema: <http://schema.org/>
"""


# ---------------------------------------------------------------------------
# DuckDB: топ-3 фильма по голосам IMDb
# ---------------------------------------------------------------------------
def _sql_path(path: Path) -> str:
    return str(path).replace("\\", "/").replace("'", "''")


def character_name(raw: str | None) -> str:
    if not raw:
        return ""
    try:
        values = json.loads(raw)
    except json.JSONDecodeError:
        return raw.strip()
    if isinstance(values, list):
        return " / ".join(str(value).strip() for value in values if str(value).strip())
    return str(values).strip()


def compute_top_films(actor_ids: list[str]) -> dict[str, list[dict]]:
    ids = [actor_id for actor_id in dict.fromkeys(actor_ids) if actor_id]
    if not ids:
        return {}

    tmp = DATA / "tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    con = duckdb.connect(":memory:")
    try:
        con.execute("SET threads=2")
        con.execute("SET memory_limit='1.5GB'")
        con.execute(f"SET temp_directory='{_sql_path(tmp)}'")

        B.log("Считаю топ-3 фильма для каждого актёра по голосам IMDb...")
        con.execute(
            f"""
            CREATE TEMP TABLE movies AS
            SELECT b.tconst,
                   b.primaryTitle AS title,
                   TRY_CAST(b.startYear AS INTEGER) AS film_year,
                   TRY_CAST(r.numVotes AS BIGINT) AS votes,
                   r.averageRating AS rating
            FROM {B.read_tsv('title.basics.tsv.gz', B.BASICS_COLS)} b
            JOIN {B.read_tsv('title.ratings.tsv.gz', B.RATINGS_COLS)} r USING (tconst)
            WHERE b.titleType = 'movie'
              AND b.isAdult = '0'
              AND TRY_CAST(r.numVotes AS BIGINT) >= {MIN_VOTES}
            """
        )
        con.execute("CREATE TEMP TABLE target_actors (nconst VARCHAR)")
        con.executemany(
            "INSERT INTO target_actors VALUES (?)", [(actor_id,) for actor_id in ids]
        )
        con.execute(
            f"""
            CREATE TEMP TABLE credits AS
            SELECT p.nconst, p.tconst, p.ordering, p.characters
            FROM {B.read_tsv('title.principals.tsv.gz', B.PRINCIPALS_COLS)} p
            JOIN movies m USING (tconst)
            JOIN target_actors t ON t.nconst = p.nconst
            WHERE p.category IN ('actor', 'actress')
            """
        )
        # Один фильм — одна позиция: основная роль по минимальному ordering.
        con.execute(
            """
            CREATE TEMP TABLE primary_roles AS
            SELECT nconst, tconst,
                   arg_min(COALESCE(characters, '[]'), ordering) AS characters
            FROM credits
            GROUP BY nconst, tconst
            """
        )
        rows = con.execute(
            f"""
            SELECT nconst, characters, tconst, title, film_year, votes, rating
            FROM (
                SELECT r.nconst, r.characters, m.tconst, m.title, m.film_year,
                       m.votes, m.rating,
                       ROW_NUMBER() OVER (
                           PARTITION BY r.nconst
                           ORDER BY m.votes DESC, m.rating DESC NULLS LAST, m.tconst
                       ) AS position
                FROM primary_roles r
                JOIN movies m USING (tconst)
            )
            WHERE position <= {TOP_FILMS_COUNT}
            ORDER BY nconst, position
            """
        ).fetchall()
    finally:
        con.close()

    result: dict[str, list[dict]] = {}
    for nconst, characters, film_id, title, film_year, votes, rating in rows:
        result.setdefault(nconst, []).append(
            {
                "id": film_id,
                "title_en": title,
                "year": int(film_year) if film_year is not None else None,
                "votes": int(votes) if votes is not None else None,
                "rating": float(rating) if rating is not None else None,
                "character": character_name(characters),
            }
        )
    return result


# ---------------------------------------------------------------------------
# Кэш
# ---------------------------------------------------------------------------
def load_cache() -> dict:
    if CACHE_PATH.exists():
        try:
            data = json.loads(CACHE_PATH.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("films", {})
                data.setdefault("translations", {})
                data.setdefault("overrides", {})
                return data
        except (json.JSONDecodeError, OSError) as exc:
            B.log(f"Кэш {CACHE_PATH.name} не прочитан ({exc}); начинаю с пустого")
    return {"films": {}, "translations": {}, "overrides": {}}


def save_cache(cache: dict) -> None:
    CACHE_PATH.parent.mkdir(parents=True, exist_ok=True)
    CACHE_PATH.write_text(
        json.dumps(cache, ensure_ascii=False, indent=1) + "\n", encoding="utf-8"
    )


# ---------------------------------------------------------------------------
# Wikidata: русские названия фильмов и имена персонажей
# ---------------------------------------------------------------------------
def _sparql(query: str, attempts: int = 4) -> list[dict] | None:
    data = urllib.parse.urlencode({"query": query, "format": "json"}).encode("utf-8")
    for attempt in range(1, attempts + 1):
        try:
            req = urllib.request.Request(
                B.WIKIDATA_SPARQL,
                data=data,
                headers={
                    "User-Agent": B.UA,
                    "Accept": "application/sparql-results+json",
                    "Content-Type": "application/x-www-form-urlencoded",
                },
            )
            with urllib.request.urlopen(req, timeout=120) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            return payload["results"]["bindings"]
        except urllib.error.HTTPError as exc:
            wait = 15 * attempt if exc.code == 429 else 3 * attempt
            B.log(
                f"  Wikidata SPARQL: {exc}; пауза {wait} с "
                f"(попытка {attempt}/{attempts})"
            )
            time.sleep(wait)
        except Exception as exc:  # noqa: BLE001 - retry network errors
            wait = 3 * attempt
            B.log(
                f"  Wikidata SPARQL: {exc}; пауза {wait} с "
                f"(попытка {attempt}/{attempts})"
            )
            time.sleep(wait)
    return None


def _wiki_title_from_url(url: str | None) -> str | None:
    if not url:
        return None
    slug = urllib.parse.unquote(url.rsplit("/", 1)[-1]).replace("_", " ").strip()
    return slug or None


def _fetch_wikidata_batch(film_ids: list[str]) -> dict | None:
    values = " ".join(f'"{film_id}"' for film_id in film_ids)

    titles_query = f"""{SPARQL_PREFIXES}
SELECT ?imdb ?titleRu ?ruwiki WHERE {{
  VALUES ?imdb {{ {values} }}
  ?film wdt:P345 ?imdb .
  OPTIONAL {{ ?film rdfs:label ?titleRu . FILTER(LANG(?titleRu) = "ru") }}
  OPTIONAL {{
    ?ruwiki schema:about ?film ;
            schema:isPartOf <https://ru.wikipedia.org/> .
  }}
}}"""
    title_rows = _sparql(titles_query)
    if title_rows is None:
        return None
    titles: dict[str, dict] = {}
    for row in title_rows:
        imdb = row["imdb"]["value"]
        item = titles.setdefault(imdb, {"title_ru": None, "ruwiki": None})
        title_ru = row.get("titleRu", {}).get("value")
        ruwiki = row.get("ruwiki", {}).get("value")
        if title_ru and not item["title_ru"]:
            item["title_ru"] = title_ru
        if ruwiki and not item["ruwiki"]:
            item["ruwiki"] = ruwiki

    roles_query = f"""{SPARQL_PREFIXES}
SELECT ?imdb ?actorImdb ?roleRu ?roleEn WHERE {{
  VALUES ?imdb {{ {values} }}
  ?film wdt:P345 ?imdb .
  ?film p:P161 ?statement .
  ?statement ps:P161 ?actor .
  ?actor wdt:P345 ?actorImdb .
  ?statement pq:P453 ?character .
  OPTIONAL {{ ?character rdfs:label ?roleRu . FILTER(LANG(?roleRu) = "ru") }}
  OPTIONAL {{ ?character rdfs:label ?roleEn . FILTER(LANG(?roleEn) = "en") }}
}}"""
    role_rows = _sparql(roles_query)
    if role_rows is None:
        return None
    roles: dict[str, dict[str, list[dict]]] = {}
    for row in role_rows:
        imdb = row["imdb"]["value"]
        actor_id = row["actorImdb"]["value"]
        character_en = (row.get("roleEn") or {}).get("value") or ""
        character_ru = (row.get("roleRu") or {}).get("value") or ""
        if not character_en and not character_ru:
            continue
        variants = roles.setdefault(imdb, {}).setdefault(actor_id, [])
        variant = {"character": character_en, "character_ru": character_ru}
        if variant not in variants:
            variants.append(variant)

    fetched: dict[str, dict] = {}
    for film_id in film_ids:
        title_data = titles.get(film_id, {})
        fetched[film_id] = {
            "title_ru": title_data.get("title_ru") or None,
            "ruwiki": _wiki_title_from_url(title_data.get("ruwiki")),
            "roles": roles.get(film_id, {}),
        }
    return fetched


def fetch_wikidata_missing(cache: dict, film_ids: list[str]) -> None:
    films_cache = cache.setdefault("films", {})
    missing = [film_id for film_id in film_ids if film_id not in films_cache]
    if not missing:
        B.log(f"Wikidata: все {len(film_ids)} фильмов уже в кэше")
        return

    B.log(f"Wikidata: запрашиваю данные для {len(missing)} фильмов...")
    batches = [
        missing[start : start + WIKIDATA_BATCH_SIZE]
        for start in range(0, len(missing), WIKIDATA_BATCH_SIZE)
    ]
    for index, batch in enumerate(batches, start=1):
        fetched = _fetch_wikidata_batch(batch)
        if fetched is None:
            B.log(f"  Wikidata: батч {index}/{len(batches)} не получен")
            continue
        films_cache.update(fetched)
        save_cache(cache)
        B.log(f"  Wikidata: батч {index}/{len(batches)} ({len(batch)} фильмов)")
        time.sleep(0.5)

    remaining = [film_id for film_id in missing if film_id not in films_cache]
    if remaining:
        B.log(f"Wikidata: повторяю {len(remaining)} фильмов малыми батчами...")
        for start in range(0, len(remaining), WIKIDATA_RETRY_BATCH_SIZE):
            batch = remaining[start : start + WIKIDATA_RETRY_BATCH_SIZE]
            fetched = _fetch_wikidata_batch(batch)
            if fetched is None:
                continue
            films_cache.update(fetched)
            save_cache(cache)
            time.sleep(0.5)
    still_missing = [film_id for film_id in missing if film_id not in films_cache]
    if still_missing:
        B.log(f"Wikidata: не получено {len(still_missing)} фильмов (повтор при следующем запуске)")
    else:
        B.log(f"Wikidata: данные по всем {len(film_ids)} фильмам в кэше")


# ---------------------------------------------------------------------------
# Русские имена персонажей
# ---------------------------------------------------------------------------
def normalize_name(value: str) -> str:
    value = (value or "").replace("’", "'").replace("`", "'")
    value = re.sub(r"[^\w]+", " ", value.lower(), flags=re.UNICODE)
    return re.sub(r"\s+", " ", value).strip()


def pick_wikidata_character(variants: list[dict], character_en: str) -> str | None:
    if not variants:
        return None
    target = normalize_name(character_en)
    exact = None
    for variant in variants:
        if target and normalize_name(variant.get("character", "")) == target:
            exact = variant
            break
    if exact is not None:
        return (exact.get("character_ru") or "").strip() or None
    # Единственная роль в фильме может называться в Wikidata чуть иначе.
    if len(variants) == 1:
        return (variants[0].get("character_ru") or "").strip() or None
    return None


def clean_ruwiki_title(title: str | None) -> str | None:
    if not title:
        return None
    cleaned = re.sub(
        r"\s*\((?:фильм|мультфильм|кинофильм|телефильм)[^)]*\)\s*$",
        "",
        title,
        flags=re.IGNORECASE,
    ).strip()
    return cleaned or title


def normalize_character_ru(character_en: str, value: str) -> str:
    """Приводит русское имя персонажа к аккуратному виду для карточки."""
    text = (value or "").strip()
    if not text:
        return text
    english = (character_en or "").strip()
    honorific = "Мисс " if re.match(r"Ms\.", english) else "Миссис "
    replacements = (
        (r"^г-н\s+", "Мистер "),
        (r"^г-жа\s+", honorific),
        (r"^миссис\s+", "Миссис "),
        (r"^мистер\s+", "Мистер "),
        (r"^доктор\s+", "Доктор "),
        (r"^сержант\s+", "Сержант "),
        (r"^лейтенант\s+", "Лейтенант "),
        (r"^дядя\s+", "Дядя "),
        (r"^тётя\s+", "Тётя "),
    )
    for pattern, replacement in replacements:
        updated = re.sub(pattern, replacement, text, count=1, flags=re.IGNORECASE)
        if updated != text:
            text = updated
            break
    if text[0].islower():
        text = text[0].upper() + text[1:]
    return text


def machine_translate(text: str, attempts: int = 4) -> str | None:
    params = {"client": "gtx", "sl": "en", "tl": "ru", "dt": "t", "q": text}
    url = (
        "https://translate.googleapis.com/translate_a/single?"
        + urllib.parse.urlencode(params)
    )
    for attempt in range(1, attempts + 1):
        try:
            req = urllib.request.Request(
                url,
                headers={
                    "User-Agent": "Mozilla/5.0 (compatible; MovieGamePilot/0.1)",
                },
            )
            with urllib.request.urlopen(req, timeout=25) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            segments = payload[0] if isinstance(payload, list) and payload else []
            translated = "".join(
                str(segment[0]) for segment in segments if segment and segment[0]
            ).strip()
            if translated:
                return translated
        except urllib.error.HTTPError as exc:
            wait = 5 * attempt if exc.code in (429, 500, 502, 503, 504) else 2 * attempt
            time.sleep(wait)
        except Exception:  # noqa: BLE001 - retry network errors
            time.sleep(2 * attempt)
    return None


def machine_translate_missing(cache: dict, names: list[str]) -> None:
    translations = cache.setdefault("translations", {})
    pending = []
    for name in dict.fromkeys(names):
        if not name:
            continue
        existing = translations.get(name)
        if isinstance(existing, dict) and existing.get("ru"):
            continue
        pending.append(name)
    if not pending:
        return

    B.log(f"Перевод персонажей (Google Translate): {len(pending)} имён...")
    done = 0
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=TRANSLATE_WORKERS) as pool:
        futures = {pool.submit(machine_translate, name): name for name in pending}
        for future in concurrent.futures.as_completed(futures):
            name = futures[future]
            try:
                translated = future.result()
            except Exception:  # noqa: BLE001
                translated = None
            if translated:
                translations[name] = {"ru": translated, "source": "machine"}
                done += 1
                if done % 50 == 0:
                    save_cache(cache)
                    B.log(f"  переведено {done}/{len(pending)}")
            else:
                failed.append(name)
    save_cache(cache)
    B.log(f"  переведено: {done}")
    if failed:
        B.log(
            f"  не удалось перевести: {len(failed)} "
            f"(повтор при следующем запуске): {', '.join(failed[:5])}"
        )


# ---------------------------------------------------------------------------
# Сборка top_films для актёров
# ---------------------------------------------------------------------------
def enrich_actors(actors: list[dict]) -> dict:
    started = time.time()
    actor_ids = [str(actor.get("id", "")) for actor in actors if actor.get("id")]
    cache = load_cache()

    top_by_actor = compute_top_films(actor_ids)
    all_film_ids = sorted(
        {film["id"] for films in top_by_actor.values() for film in films}
    )
    total_positions = sum(len(films) for films in top_by_actor.values())
    B.log(f"Позиций «актёр — фильм»: {total_positions}; уникальных фильмов: {len(all_film_ids)}")

    fetch_wikidata_missing(cache, all_film_ids)

    overrides = cache.setdefault("overrides", {})
    translations = cache.setdefault("translations", {})
    films_cache = cache.setdefault("films", {})

    resolved: dict[tuple[str, str], tuple[str, str]] = {}
    pending_names: set[str] = set()
    for actor_id, films in top_by_actor.items():
        for film in films:
            film_id = film["id"]
            character_en = film["character"]
            key = f"{film_id}|{actor_id}"
            override = overrides.get(key)
            if override:
                resolved[(film_id, actor_id)] = (str(override), "manual")
                continue
            translation = translations.get(character_en)
            if (
                isinstance(translation, dict)
                and translation.get("source") == "manual"
                and translation.get("ru")
            ):
                resolved[(film_id, actor_id)] = (translation["ru"], "manual")
                continue
            role_variants = (
                films_cache.get(film_id, {}).get("roles", {}).get(actor_id, [])
            )
            character_ru = pick_wikidata_character(role_variants, character_en)
            if character_ru:
                resolved[(film_id, actor_id)] = (
                    normalize_character_ru(character_en, character_ru),
                    "wikidata",
                )
                continue
            if (
                isinstance(translation, dict)
                and translation.get("source") == "machine"
                and translation.get("ru")
            ):
                resolved[(film_id, actor_id)] = (
                    normalize_character_ru(character_en, translation["ru"]),
                    "machine",
                )
                continue
            if character_en:
                pending_names.add(character_en)

    if pending_names:
        machine_translate_missing(cache, sorted(pending_names))

    stats = {
        "actors": 0,
        "with_3": 0,
        "with_2": 0,
        "with_1": 0,
        "positions": 0,
        "unique_films": len(all_film_ids),
        "title_fallbacks": 0,
        "translation_sources": {"wikidata": 0, "machine": 0, "manual": 0, "fallback": 0},
        "missing_titles": [],
    }

    for actor in actors:
        actor_id = str(actor.get("id", ""))
        raw_films = top_by_actor.get(actor_id, [])
        top_films = []
        for film in raw_films:
            film_id = film["id"]
            film_cache_entry = films_cache.get(film_id, {})
            title_en = film["title_en"]
            title_ru = (film_cache_entry.get("title_ru") or "").strip()
            if not title_ru:
                title_ru = clean_ruwiki_title(film_cache_entry.get("ruwiki")) or ""
            if not title_ru:
                title_ru = title_en
                stats["title_fallbacks"] += 1
                stats["missing_titles"].append(title_en)
            character_en = film["character"]
            resolution = resolved.get((film_id, actor_id))
            if resolution is None:
                translation = translations.get(character_en)
                if (
                    isinstance(translation, dict)
                    and translation.get("ru")
                ):
                    source = str(translation.get("source") or "machine")
                    if source not in stats["translation_sources"]:
                        source = "machine"
                    character_ru = translation["ru"]
                    if source != "manual":
                        character_ru = normalize_character_ru(
                            character_en, character_ru
                        )
                else:
                    character_ru = character_en
                    source = "fallback"
            else:
                character_ru, source = resolution
            stats["translation_sources"][source] += 1
            top_films.append(
                {
                    "id": film_id,
                    "title_ru": title_ru,
                    "title_en": title_en,
                    "year": film["year"],
                    "votes": film["votes"],
                    "rating": film["rating"],
                    "character": character_en,
                    "character_ru": character_ru,
                }
            )
        actor["top_films"] = top_films
        if top_films:
            stats["actors"] += 1
            stats["positions"] += len(top_films)
            if len(top_films) >= 3:
                stats["with_3"] += 1
            elif len(top_films) == 2:
                stats["with_2"] += 1
            else:
                stats["with_1"] += 1

    B.log(
        "Готово: "
        f"актёров с фильмами {stats['actors']}, "
        f"по 3 — {stats['with_3']}, по 2 — {stats['with_2']}, по 1 — {stats['with_1']}; "
        f"позиций {stats['positions']}; "
        f"переводы: {stats['translation_sources']}; "
        f"названий без перевода: {len(stats['missing_titles'])}; "
        f"время {round(time.time() - started, 1)} с"
    )
    return stats


def main() -> None:
    if not ACTORS_PATH.exists():
        raise SystemExit("actors.json не найден")
    data = json.loads(ACTORS_PATH.read_text(encoding="utf-8"))
    actors = data.get("actors", [])
    if not actors:
        raise SystemExit("actors.json пуст")

    enrich_actors(actors)
    data["actors"] = actors
    data["top_films_updated_at"] = datetime.now(timezone.utc).isoformat()
    ACTORS_PATH.write_text(
        json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    B.log("Записан actors.json")
    B.build_preview(actors, data.get("stats", {}))
    B.log("Записан actors_preview.html")


if __name__ == "__main__":
    main()

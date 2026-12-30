# -*- coding: utf-8 -*-
"""
Расширение кэша базы фильмов до TOP_N (по умолчанию 1000) без потери старых данных.

Что делает:
  1. Отбирает TOP_N фильмов IMDb (movie, не adult, 500+ голосов) и до 5 разных
     актёров на фильм (повторные кредиты одного актёра схлопываются по ordering).
  2. Дополняет data/films_cache.json (существующие записи не перезаписываются):
     - films: русское название, ссылки ru/en-вики, URL постера (Wikidata + Wikipedia);
     - people: русские имена актёров (старые кэши + Wikidata + перевод с кэшем);
     - characters: русские имена персонажей (кэш топ-фильмов + Wikidata + перевод).
  3. Скачивает недостающие постеры в posters/ (проверка типа/размера, ретраи,
     докачка при повторном запуске).

Запуск:  py scripts/enrich_films_cache.py
Переменные: TOP_N (по умолчанию 1000).
"""
import concurrent.futures
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path

import duckdb

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B
import build_actor_top_films as T

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
POSTERS = ROOT / "posters"
FILMS_CACHE = DATA / "films_cache.json"
ACTORS_PATH = ROOT / "actors.json"
WIKIDATA_CACHE = DATA / "wikidata_cache.json"
TOP_N = int(os.environ.get("TOP_N", "1000"))

WIKIDATA_BATCH = 50
WIKIDATA_RETRY_BATCH = 10
TRANSLATE_WORKERS = 5
POSTER_WORKERS = 3

SPARQL_PREFIXES = T.SPARQL_PREFIXES


def log(msg: str) -> None:
    print(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


def sql_path(path: Path) -> str:
    return str(path).replace("\\", "/").replace("'", "''")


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


# ---------------------------------------------------------------------------
# 1. Отбор фильмов и ролей (IMDb -> DuckDB)
# ---------------------------------------------------------------------------
def pick_films(limit: int) -> list[dict]:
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

    log("Читаю роли (actor/actress) для выбранных фильмов...")
    con.execute(
        f"""
        CREATE TEMP TABLE credits AS
        SELECT p.tconst, p.ordering, p.nconst, p.characters
        FROM {principals} p
        SEMI JOIN selected s ON s.tconst = p.tconst
        WHERE p.category IN ('actor', 'actress')
        """
    )
    role_rows = con.execute(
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
    for tconst, _ordering, nconst, actor, characters in role_rows:
        by_film[tconst].append(
            {
                "actor": actor,
                "actor_id": nconst,
                "character": character_name(characters),
            }
        )
    films = []
    for film_id, title in film_rows:
        films.append(
            {
                "id": film_id,
                "title_en": title,
                "roles": by_film.get(film_id, []),
            }
        )
    return films


# ---------------------------------------------------------------------------
# Кэш
# ---------------------------------------------------------------------------
def load_films_cache() -> dict:
    if FILMS_CACHE.exists():
        data = json.loads(FILMS_CACHE.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise SystemExit("films_cache.json повреждён")
    else:
        data = {}
    if not isinstance(data.get("films"), dict):
        data["films"] = {}
    if not isinstance(data.get("people"), dict):
        data["people"] = {}
    if not isinstance(data.get("characters"), dict):
        data["characters"] = {}
    if not isinstance(data.get("translations"), dict):
        data["translations"] = {}
    return data


def save_films_cache(cache: dict) -> None:
    tmp = FILMS_CACHE.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(cache, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(FILMS_CACHE)


def _wiki_title_from_url(url: str | None) -> str | None:
    if not url:
        return None
    slug = urllib.parse.unquote(url.rsplit("/", 1)[-1]).replace("_", " ").strip()
    return slug or None


# ---------------------------------------------------------------------------
# Вики-ссылки и русские названия фильмов (Wikidata)
# ---------------------------------------------------------------------------
def _fetch_film_links(ids: list[str]) -> dict | None:
    values = " ".join(f'"{film_id}"' for film_id in ids)
    query = f"""{SPARQL_PREFIXES}
SELECT ?imdb ?titleRu ?ruwiki ?enwiki WHERE {{
  VALUES ?imdb {{ {values} }}
  ?film wdt:P345 ?imdb .
  OPTIONAL {{ ?film rdfs:label ?titleRu . FILTER(LANG(?titleRu) = "ru") }}
  OPTIONAL {{
    ?ruwiki schema:about ?film ;
            schema:isPartOf <https://ru.wikipedia.org/> .
  }}
  OPTIONAL {{
    ?enwiki schema:about ?film ;
            schema:isPartOf <https://en.wikipedia.org/> .
  }}
}}"""
    rows = T._sparql(query)
    if rows is None:
        return None
    result: dict[str, dict] = {}
    for row in rows:
        imdb = row["imdb"]["value"]
        item = result.setdefault(
            imdb, {"title_ru": None, "ruwiki": None, "enwiki": None}
        )
        title_ru = (row.get("titleRu") or {}).get("value")
        ruwiki = _wiki_title_from_url((row.get("ruwiki") or {}).get("value"))
        enwiki = _wiki_title_from_url((row.get("enwiki") or {}).get("value"))
        if title_ru and not item["title_ru"]:
            item["title_ru"] = title_ru.strip()
        if ruwiki and not item["ruwiki"]:
            item["ruwiki"] = ruwiki
        if enwiki and not item["enwiki"]:
            item["enwiki"] = enwiki
    return result


def _fetch_in_batches(
    ids: list[str], fetch_one, batch_size: int = WIKIDATA_BATCH
):
    """Вызывает fetch_one для батчей, при сбое повторяет малыми батчами."""
    pending = list(ids)
    for start in range(0, len(pending), batch_size):
        batch = pending[start : start + batch_size]
        fetched = fetch_one(batch)
        if fetched is not None:
            yield fetched
        else:
            for small_start in range(0, len(batch), WIKIDATA_RETRY_BATCH):
                small = batch[small_start : small_start + WIKIDATA_RETRY_BATCH]
                fetched = fetch_one(small)
                if fetched is not None:
                    yield fetched
        time.sleep(0.3)


def fill_film_links(cache: dict, top_cache: dict, films: list[dict]) -> None:
    films_cache = cache["films"]
    top_films = top_cache.get("films", {})
    for film in films:
        film_id = film["id"]
        entry = films_cache.setdefault(film_id, {})
        top_entry = top_films.get(film_id, {})
        if not str(entry.get("title_ru") or "").strip():
            title_ru = str(top_entry.get("title_ru") or "").strip()
            if title_ru:
                entry["title_ru"] = title_ru
        if not str(entry.get("ruwiki") or "").strip():
            ruwiki = str(top_entry.get("ruwiki") or "").strip()
            if ruwiki:
                entry["ruwiki"] = ruwiki

    missing = [
        film["id"]
        for film in films
        if any(
            not str(films_cache.get(film["id"], {}).get(key) or "").strip()
            for key in ("title_ru", "ruwiki", "enwiki")
        )
    ]
    if not missing:
        log("Вики-ссылки и русские названия: всё уже в кэше")
    else:
        log(f"Вики-ссылки и русские названия: запрашиваю {len(missing)} фильмов...")
        done = 0
        updated = 0
        for fetched in _fetch_in_batches(missing, _fetch_film_links):
            for film_id, meta in fetched.items():
                entry = films_cache.setdefault(film_id, {})
                for key in ("title_ru", "ruwiki", "enwiki"):
                    value = str(meta.get(key) or "").strip()
                    if value and not str(entry.get(key) or "").strip():
                        entry[key] = value
                        updated += 1
            done += 1
            if done % 5 == 0:
                log(f"  обработано батчей: {done}, обновлено полей: {updated}")
                save_films_cache(cache)
        save_films_cache(cache)
        remaining = [
            film_id
            for film_id in missing
            if any(
                not str(films_cache.get(film_id, {}).get(key) or "").strip()
                for key in ("title_ru", "ruwiki", "enwiki")
            )
        ]
        log(
            "Вики-ссылки: неполные после Wikidata: "
            f"{len(remaining)}" + (f" ({remaining[:5]})" if remaining else "")
        )


# ---------------------------------------------------------------------------
# Русские названия: фолбэк с ruwiki и машинный перевод
# ---------------------------------------------------------------------------
def translate_texts(cache: dict, texts: list[str]) -> None:
    translations = cache.setdefault("translations", {})
    pending = []
    for text in dict.fromkeys(texts):
        if not text:
            continue
        existing = translations.get(text)
        if isinstance(existing, dict) and str(existing.get("ru") or "").strip():
            continue
        pending.append(text)
    if not pending:
        return
    log(f"Машинный перевод (Google Translate): {len(pending)} строк...")
    done = 0
    failed = []
    with concurrent.futures.ThreadPoolExecutor(
        max_workers=TRANSLATE_WORKERS
    ) as pool:
        futures = {pool.submit(T.machine_translate, text): text for text in pending}
        for future in concurrent.futures.as_completed(futures):
            text = futures[future]
            try:
                translated = future.result()
            except Exception:  # noqa: BLE001 - перевод необязателен
                translated = None
            if translated:
                translations[text] = {"ru": translated, "source": "machine"}
                done += 1
                if done % 50 == 0:
                    save_films_cache(cache)
                    log(f"  переведено {done}/{len(pending)}")
            else:
                failed.append(text)
    save_films_cache(cache)
    log(f"  переведено: {done}")
    if failed:
        log(f"  не удалось перевести: {len(failed)} (например: {failed[:5]})")


def fill_missing_titles(cache: dict, films: list[dict]) -> None:
    films_cache = cache["films"]
    need_translate: list[tuple[str, str]] = []
    for film in films:
        film_id = film["id"]
        entry = films_cache.setdefault(film_id, {})
        if str(entry.get("title_ru") or "").strip():
            continue
        ruwiki = str(entry.get("ruwiki") or "").strip()
        if ruwiki:
            cleaned = T.clean_ruwiki_title(ruwiki)
            if cleaned:
                entry["title_ru"] = cleaned
                continue
        need_translate.append((film_id, film["title_en"]))

    if need_translate:
        log(f"Русские названия: перевожу {len(need_translate)} названий...")
        translate_texts(cache, [title for _, title in need_translate])
        translations = cache.get("translations", {})
        unresolved = []
        for film_id, title_en in need_translate:
            translated = (translations.get(title_en) or {}).get("ru")
            if translated:
                cache["films"][film_id]["title_ru"] = str(translated).strip()
            else:
                unresolved.append(film_id)
        save_films_cache(cache)
        if unresolved:
            log(f"  без русского названия остались: {len(unresolved)} {unresolved[:5]}")
    else:
        log("Русские названия фильмов: все на месте")


# ---------------------------------------------------------------------------
# URL постеров (Wikipedia REST API)
# ---------------------------------------------------------------------------
def _clean_image_url(source: str | None) -> str | None:
    if not source:
        return None
    parts = urllib.parse.urlsplit(source)
    if parts.scheme != "https" or parts.netloc != "upload.wikimedia.org":
        return None
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))


def _wiki_summary_image(lang: str, title: str) -> str | None:
    if not title:
        return None
    url = (
        f"https://{lang}.wikipedia.org/api/rest_v1/page/summary/"
        + urllib.parse.quote(title.replace(" ", "_"), safe="")
    )
    for attempt in range(1, 5):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": B.UA, "Accept": "application/json"}
            )
            with urllib.request.urlopen(req, timeout=25) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            image = payload.get("originalimage") or payload.get("thumbnail") or {}
            return _clean_image_url(image.get("source"))
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            wait = 10 * attempt if exc.code == 429 else 2 * attempt
            if exc.code < 500 and exc.code != 429:
                return None
            time.sleep(wait)
        except Exception:  # noqa: BLE001 - сетевой сбой, пробуем ещё
            time.sleep(2 * attempt)
    return None


def fill_poster_urls(cache: dict, films: list[dict]) -> None:
    films_cache = cache["films"]
    missing = [
        film["id"]
        for film in films
        if not str(films_cache.get(film["id"], {}).get("poster_url") or "").strip()
    ]
    if not missing:
        log("URL постеров: всё уже в кэше")
        return
    log(f"URL постеров: ищу для {len(missing)} фильмов...")
    found = 0
    failed: list[str] = []
    for index, film_id in enumerate(missing, start=1):
        entry = films_cache.setdefault(film_id, {})
        url = _wiki_summary_image("en", str(entry.get("enwiki") or ""))
        if not url:
            url = _wiki_summary_image("ru", str(entry.get("ruwiki") or ""))
        if url:
            entry["poster_url"] = url
            found += 1
        else:
            failed.append(film_id)
        if index % 25 == 0:
            save_films_cache(cache)
            log(f"  просмотрено {index}/{len(missing)}, найдено {found}")
        time.sleep(0.05)
    save_films_cache(cache)
    log(f"URL постеров: найдено {found}, не найдено {len(failed)}")
    if failed:
        log(f"  без URL постера: {failed[:10]}")


# ---------------------------------------------------------------------------
# Русские имена актёров
# ---------------------------------------------------------------------------
def _fetch_people_ru(ids: list[str]) -> dict | None:
    values = " ".join(f'"{person_id}"' for person_id in ids)
    query = f"""{SPARQL_PREFIXES}
SELECT ?imdb ?label WHERE {{
  VALUES ?imdb {{ {values} }}
  ?person wdt:P345 ?imdb .
  ?person rdfs:label ?label . FILTER(LANG(?label) = "ru")
}}"""
    rows = T._sparql(query)
    if rows is None:
        return None
    result: dict[str, str] = {}
    for row in rows:
        imdb = row["imdb"]["value"]
        label = str((row.get("label") or {}).get("value") or "").strip()
        if label and imdb not in result:
            result[imdb] = label
    return result


def fill_people(cache: dict, top_cache: dict, films: list[dict]) -> None:
    people = cache["people"]
    actor_names: dict[str, str] = {}
    for film in films:
        for role in film["roles"]:
            actor_names.setdefault(role["actor_id"], role["actor"])

    # Заполняем только пустые ячейки: старые значения сохраняются как есть.
    def seed_from_file(path: Path, extract) -> None:
        if not path.exists():
            return
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return
        for actor_id, value in extract(data).items():
            if not str(people.get(actor_id) or "").strip() and value:
                people[actor_id] = value

    def from_actors(data: dict) -> dict[str, str]:
        return {
            str(item.get("id", "")): str(item.get("name_ru") or "").strip()
            for item in data.get("actors", [])
            if isinstance(item, dict)
        }

    def from_wikidata(data: dict) -> dict[str, str]:
        result = {}
        for actor_id, item in data.items():
            if isinstance(item, dict):
                labels = item.get("labels") or {}
                result[actor_id] = str(labels.get("ru") or "").strip()
        return result

    seed_from_file(ACTORS_PATH, from_actors)
    seed_from_file(WIKIDATA_CACHE, from_wikidata)
    save_films_cache(cache)

    missing = [
        actor_id
        for actor_id in actor_names
        if not str(people.get(actor_id) or "").strip()
    ]
    if missing:
        log(f"Имена актёров: запрашиваю в Wikidata для {len(missing)}...")
        found = 0
        for fetched in _fetch_in_batches(missing, _fetch_people_ru):
            for actor_id, label in fetched.items():
                if actor_id in actor_names and not str(
                    people.get(actor_id) or ""
                ).strip():
                    people[actor_id] = label
                    found += 1
            save_films_cache(cache)
        log(f"Имена актёров: найдено в Wikidata {found}")

    missing = [
        actor_id
        for actor_id in actor_names
        if not str(people.get(actor_id) or "").strip()
    ]
    if missing:
        log(f"Имена актёров: перевожу {len(missing)} имён...")
        translate_texts(cache, sorted({actor_names[i] for i in missing}))
        translations = cache.get("translations", {})
        for actor_id in missing:
            translated = (translations.get(actor_names[actor_id]) or {}).get("ru")
            if translated:
                people[actor_id] = str(translated).strip()
        save_films_cache(cache)

    missing = [
        actor_id
        for actor_id in actor_names
        if not str(people.get(actor_id) or "").strip()
    ]
    for actor_id in missing:
        people[actor_id] = actor_names[actor_id]
    if missing:
        log(f"Имена актёров: без перевода, оставлено англ.: {len(missing)}")
    else:
        log(f"Имена актёров: заполнены все ({len(actor_names)})")
    save_films_cache(cache)


# ---------------------------------------------------------------------------
# Русские имена персонажей (кэш; в films.json не экспортируется)
# ---------------------------------------------------------------------------
def fill_characters(cache: dict, top_cache: dict, films: list[dict]) -> None:
    top_films = top_cache.setdefault("films", {})
    missing_films = [film["id"] for film in films if film["id"] not in top_films]
    if missing_films:
        log(f"Персонажи: добираю данные Wikidata для {len(missing_films)} фильмов...")
        T.fetch_wikidata_missing(top_cache, missing_films)
    top_films = top_cache.setdefault("films", {})
    overrides = top_cache.setdefault("overrides", {})
    translations = top_cache.setdefault("translations", {})
    resolved: dict[str, str] = cache["characters"]

    pending: list[tuple[str, str, str]] = []  # key, character_en, actor_id
    for film in films:
        film_id = film["id"]
        film_entry = top_films.get(film_id, {})
        film_roles = film_entry.get("roles", {}) if isinstance(film_entry, dict) else {}
        for role in film["roles"]:
            actor_id = role["actor_id"]
            character_en = role["character"]
            key = f"{film_id}|{actor_id}"
            if str(resolved.get(key) or "").strip():
                continue
            if not character_en:
                continue
            override = overrides.get(key)
            if override:
                resolved[key] = str(override)
                continue
            translation = translations.get(character_en)
            if (
                isinstance(translation, dict)
                and translation.get("source") == "manual"
                and translation.get("ru")
            ):
                resolved[key] = str(translation["ru"])
                continue
            variants = film_roles.get(actor_id, [])
            character_ru = T.pick_wikidata_character(variants, character_en)
            if character_ru:
                resolved[key] = T.normalize_character_ru(character_en, character_ru)
                continue
            if (
                isinstance(translation, dict)
                and translation.get("source") == "machine"
                and translation.get("ru")
            ):
                resolved[key] = T.normalize_character_ru(
                    character_en, translation["ru"]
                )
                continue
            pending.append((key, character_en, actor_id))

    if pending:
        names = sorted({character_en for _, character_en, _ in pending})
        T.machine_translate_missing(top_cache, names)
        translations = top_cache.setdefault("translations", {})
        for key, character_en, _actor_id in pending:
            if str(resolved.get(key) or "").strip():
                continue
            translation = translations.get(character_en)
            if isinstance(translation, dict) and translation.get("ru"):
                resolved[key] = T.normalize_character_ru(
                    character_en, translation["ru"]
                )
    save_films_cache(cache)

    total = sum(len(film["roles"]) for film in films)
    empty = [
        f"{film['id']}|{role['actor_id']}"
        for film in films
        for role in film["roles"]
        if not str(resolved.get(f"{film['id']}|{role['actor_id']}") or "").strip()
    ]
    log(f"Персонажи: русские имена {total - len(empty)}/{total}")
    if empty:
        log(f"  без русского имени: {len(empty)} (например: {empty[:5]})")


# ---------------------------------------------------------------------------
# Скачивание постеров
# ---------------------------------------------------------------------------
def _existing_poster(film_id: str) -> Path | None:
    for path in sorted(POSTERS.glob(f"{film_id}.*")):
        if path.suffix.lower() not in (".jpg", ".jpeg", ".png", ".webp"):
            continue
        if path.stat().st_size > 5000:
            return path
    return None


IMAGE_TYPES = {
    "image/jpeg": ".jpg",
    "image/jpg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
}


def download_poster(film_id: str, url: str) -> tuple[bool, str]:
    existing = _existing_poster(film_id)
    if existing is not None:
        return True, str(existing.relative_to(ROOT).as_posix())
    for attempt in range(1, 5):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": B.UA, "Accept": "image/*"}
            )
            with urllib.request.urlopen(req, timeout=45) as resp:
                ctype = resp.headers.get("Content-Type", "").split(";")[0].strip().lower()
                data = resp.read()
            if ctype not in IMAGE_TYPES or len(data) < 1000:
                raise ValueError(f"не изображение: {ctype}, {len(data)} байт")
            path = POSTERS / f"{film_id}{IMAGE_TYPES[ctype]}"
            path.write_bytes(data)
            return True, str(path.relative_to(ROOT).as_posix())
        except urllib.error.HTTPError as exc:
            wait = 10 * attempt if exc.code == 429 else 2 * attempt
            if attempt < 4:
                time.sleep(wait)
        except Exception as exc:  # noqa: BLE001 - ретрай, затем в отчёт
            log(f"  Постер {film_id}: попытка {attempt} не удалась: {exc}")
            if attempt < 4:
                time.sleep(2 * attempt)
    return False, ""


def download_posters(cache: dict, films: list[dict]) -> None:
    films_cache = cache["films"]
    tasks: list[tuple[str, str]] = []
    no_url: list[str] = []
    for film in films:
        film_id = film["id"]
        if _existing_poster(film_id) is not None:
            continue
        url = str(films_cache.get(film_id, {}).get("poster_url") or "").strip()
        if not url:
            no_url.append(film_id)
            continue
        tasks.append((film_id, url))

    log(f"Постеры: скачать {len(tasks)}, уже есть/не нужно {len(films) - len(tasks) - len(no_url)}, без URL {len(no_url)}")
    failed: list[str] = []
    done = 0
    if tasks:
        with concurrent.futures.ThreadPoolExecutor(
            max_workers=POSTER_WORKERS
        ) as pool:
            futures = {
                pool.submit(download_poster, film_id, url): film_id
                for film_id, url in tasks
            }
            for future in concurrent.futures.as_completed(futures):
                film_id = futures[future]
                try:
                    ok, _path = future.result()
                except Exception as exc:  # noqa: BLE001
                    ok = False
                    log(f"  Постер {film_id}: ошибка: {exc}")
                done += 1
                if not ok:
                    failed.append(film_id)
                if done % 50 == 0:
                    log(f"  постеров обработано {done}/{len(tasks)}, ошибок {len(failed)}")
    log(f"Постеры: готово {done - len(failed)}/{len(tasks)}, ошибок {len(failed)}")
    if failed:
        log(f"  не скачаны: {failed[:15]}")
    if no_url:
        log(f"  нет URL постера: {no_url[:15]}")


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def main() -> None:
    started = time.time()
    POSTERS.mkdir(exist_ok=True)
    cache = load_films_cache()
    top_cache = T.load_cache()

    films = pick_films(TOP_N)
    ids = [film["id"] for film in films]
    log(f"Отобрано фильмов: {len(films)}, уникальных ID: {len(set(ids))}")
    short_roles = [
        film["id"]
        for film in films
        if len(film["roles"]) != 5
        or len({role["actor_id"] for role in film["roles"]}) != len(film["roles"])
    ]
    if short_roles:
        log(f"ВНИМАНИЕ: фильмов без 5 разных актёров: {len(short_roles)} {short_roles[:10]}")

    fill_film_links(cache, top_cache, films)
    fill_missing_titles(cache, films)
    fill_poster_urls(cache, films)
    fill_people(cache, top_cache, films)
    fill_characters(cache, top_cache, films)
    download_posters(cache, films)
    save_films_cache(cache)

    empty_titles = [
        film_id
        for film_id in ids
        if not str(cache["films"].get(film_id, {}).get("title_ru") or "").strip()
    ]
    missing_posters = [film_id for film_id in ids if _existing_poster(film_id) is None]
    log(
        "Итог: "
        f"фильмов {len(films)}, без русского названия {len(empty_titles)}, "
        f"без постера {len(missing_posters)}, "
        f"актёров в people {len(cache['people'])}, "
        f"персонажей в characters {len(cache['characters'])}, "
        f"время {round(time.time() - started, 1)} с"
    )
    if empty_titles:
        log(f"  без названия: {empty_titles[:10]}")
    if missing_posters:
        log(f"  без постера: {missing_posters[:15]}")


if __name__ == "__main__":
    main()

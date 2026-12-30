# -*- coding: utf-8 -*-
"""
Сборщик базы актёров.

Этапы:
  1. Рейтинг актёров по IMDb-датасетам (DuckDB): сумма голосов фильмов.
  2. Обогащение через Wikidata: русское имя, пол, гражданство, страна рождения, фото.
  3. Скачивание портретов с Wikimedia Commons.
  4. Топ-3 фильма актёра и персонажи (IMDb + Wikidata + перевод на русский).
  5. Экспорт actors.json и actors_preview.html.

Запуск:  py scripts/build_actors.py
Переменные: TOP_N (по умолчанию 1000), CANDIDATES (по умолчанию 1000).
"""
import html
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
PHOTOS = ROOT / "photos"
TOP_N = int(os.environ.get("TOP_N", "1000"))
CANDIDATES = int(os.environ.get("CANDIDATES", "1000"))

UA = "MovieGamePilot/0.1 (personal research; contact: local-user)"
WIKIDATA_SPARQL = "https://query.wikidata.org/sparql"
WIKIDATA_API = "https://www.wikidata.org/w/api.php"
WIKIDATA_CACHE = DATA / "wikidata_cache.json"

# Строго бинарный пол: только male / female. Остальные значения P21 не угадываем.
GENDER_QIDS = {
    "Q6581097": "male",    # male
    "Q6581072": "female",  # female
}
GENDER_RU = {"male": "мужской", "female": "женский"}

BASICS_COLS = {
    "tconst": "VARCHAR",
    "titleType": "VARCHAR",
    "primaryTitle": "VARCHAR",
    "originalTitle": "VARCHAR",
    "isAdult": "VARCHAR",
    "startYear": "VARCHAR",
    "endYear": "VARCHAR",
    "runtimeMinutes": "VARCHAR",
    "genres": "VARCHAR",
}
RATINGS_COLS = {"tconst": "VARCHAR", "averageRating": "DOUBLE", "numVotes": "BIGINT"}
PRINCIPALS_COLS = {
    "tconst": "VARCHAR",
    "ordering": "INTEGER",
    "nconst": "VARCHAR",
    "category": "VARCHAR",
    "job": "VARCHAR",
    "characters": "VARCHAR",
}
NAMES_COLS = {
    "nconst": "VARCHAR",
    "primaryName": "VARCHAR",
    "birthYear": "VARCHAR",
    "deathYear": "VARCHAR",
    "primaryProfession": "VARCHAR",
    "knownForTitles": "VARCHAR",
}


def log(msg: str) -> None:
    print(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


def sql_path(path: Path) -> str:
    return str(path).replace("\\", "/").replace("'", "''")


def read_tsv(filename: str, columns: dict) -> str:
    cols = ", ".join(f"'{k}': '{v}'" for k, v in columns.items())
    return (
        f"read_csv('{sql_path(DATA / filename)}', delim='\\t', header=true, "
        f"quote='', escape='', nullstr='\\N', columns={{{cols}}})"
    )


# ---------------------------------------------------------------------------
# 1. IMDb ranking
# ---------------------------------------------------------------------------
def build_imdb_ranking() -> tuple[list[dict], dict]:
    (DATA / "tmp").mkdir(parents=True, exist_ok=True)
    con = duckdb.connect(str(DATA / "actors.duckdb"))
    con.execute(f"SET temp_directory='{sql_path(DATA / 'tmp')}'")

    log("Строю таблицу фильмов (title.basics + title.ratings)...")
    con.execute(
        f"""
        CREATE OR REPLACE TABLE movies AS
        SELECT b.tconst,
               b.primaryTitle AS title,
               TRY_CAST(b.startYear AS INTEGER) AS year,
               b.genres,
               TRY_CAST(r.numVotes AS BIGINT) AS votes,
               r.averageRating AS rating
        FROM {read_tsv('title.basics.tsv.gz', BASICS_COLS)} b
        JOIN {read_tsv('title.ratings.tsv.gz', RATINGS_COLS)} r USING (tconst)
        WHERE b.titleType = 'movie'
          AND b.isAdult = '0'
          AND TRY_CAST(r.numVotes AS BIGINT) >= 500
        """
    )
    movies_count = con.execute("SELECT COUNT(*) FROM movies").fetchone()[0]
    log(f"Фильмов с 500+ голосами: {movies_count:,}")

    log("Читаю title.principals и собираю фильмографию (~758 МБ gzip)...")
    con.execute(
        f"""
        CREATE OR REPLACE TABLE credits AS
        SELECT DISTINCT p.nconst, p.tconst, p.category, m.votes
        FROM {read_tsv('title.principals.tsv.gz', PRINCIPALS_COLS)} p
        JOIN movies m USING (tconst)
        WHERE p.category IN ('actor', 'actress')
        """
    )
    credits_count = con.execute("SELECT COUNT(*) FROM credits").fetchone()[0]
    log(f"Актёрских кредитов в фильмах: {credits_count:,}")

    log(f"Считаю популярность и беру топ-{CANDIDATES}...")
    con.execute(
        f"""
        CREATE OR REPLACE TABLE scores AS
        SELECT nconst,
               SUM(votes) AS score
        FROM credits
        GROUP BY nconst
        ORDER BY score DESC, nconst
        LIMIT {CANDIDATES}
        """
    )

    log("Подтягиваю имена из name.basics...")
    con.execute(
        f"""
        CREATE OR REPLACE TABLE names AS
        SELECT n.nconst, n.primaryName, n.primaryProfession
        FROM {read_tsv('name.basics.tsv.gz', NAMES_COLS)} n
        WHERE n.nconst IN (SELECT nconst FROM scores)
        """
    )

    rows = con.execute(
        """
        SELECT s.nconst, n.primaryName, s.score
        FROM scores s
        JOIN names n USING (nconst)
        ORDER BY s.score DESC, s.nconst
        """
    ).fetchall()

    candidates = []
    for rank, (nconst, name, score) in enumerate(rows, 1):
        candidates.append(
            {
                "rank": rank,
                "id": nconst,
                "name": name,
                "score": score,
            }
        )

    # В рабочей базе оставляем только актёров; фильмы нужны лишь для подсчёта.
    con.execute("DROP TABLE IF EXISTS credits")
    con.execute("DROP TABLE IF EXISTS movies")
    con.close()
    log(f"Кандидатов готово: {len(candidates)}")
    return candidates, {"movies": movies_count, "credits": credits_count}


# ---------------------------------------------------------------------------
# 2. Wikidata enrichment
# ---------------------------------------------------------------------------
def sparql_query(imdb_ids: list[str], attempts: int = 3) -> list[dict]:
    values = " ".join(f'"{i}"' for i in imdb_ids)
    query = f"""
PREFIX wdt: <http://www.wikidata.org/prop/direct/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
SELECT ?item ?imdb ?itemLabel ?image ?gender ?citizenship ?citizenshipLabel
       ?birthCountry ?birthCountryLabel WHERE {{
  VALUES ?imdb {{ {values} }}
  ?item wdt:P345 ?imdb.
  OPTIONAL {{ ?item rdfs:label ?itemLabel. FILTER(lang(?itemLabel) IN ("ru", "en")) }}
  OPTIONAL {{ ?item wdt:P18 ?image. }}
  OPTIONAL {{ ?item wdt:P21 ?gender. }}
  OPTIONAL {{
    ?item wdt:P27 ?citizenship.
    ?citizenship rdfs:label ?citizenshipLabel.
    FILTER(lang(?citizenshipLabel) IN ("ru", "en"))
  }}
  OPTIONAL {{
    ?item wdt:P19 ?birthPlace.
    ?birthPlace wdt:P17 ?birthCountry.
    ?birthCountry rdfs:label ?birthCountryLabel.
    FILTER(lang(?birthCountryLabel) IN ("ru", "en"))
  }}
}}"""
    data = urllib.parse.urlencode({"query": query, "format": "json"}).encode("utf-8")
    last_error = None
    for attempt in range(1, attempts + 1):
        try:
            req = urllib.request.Request(
                WIKIDATA_SPARQL,
                data=data,
                headers={
                    "User-Agent": UA,
                    "Accept": "application/sparql-results+json",
                    "Content-Type": "application/x-www-form-urlencoded",
                },
            )
            with urllib.request.urlopen(req, timeout=120) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            return payload["results"]["bindings"]
        except urllib.error.HTTPError as exc:
            last_error = exc
            wait = 10 * attempt if exc.code == 429 else 2 * attempt
            log(f"  Wikidata SPARQL: ошибка (попытка {attempt}/{attempts}): {exc}")
            if attempt < attempts:
                time.sleep(wait)
        except Exception as exc:  # noqa: BLE001 - network retries
            last_error = exc
            log(f"  Wikidata SPARQL: ошибка (попытка {attempt}/{attempts}): {exc}")
            if attempt < attempts:
                time.sleep(2 * attempt)
    log(f"  Wikidata SPARQL: батч пропущен: {last_error}")
    return []


def wikidata_api(params: dict, attempts: int = 3) -> dict:
    params = {**params, "format": "json"}
    url = WIKIDATA_API + "?" + urllib.parse.urlencode(params)
    for attempt in range(1, attempts + 1):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": UA, "Accept": "application/json"}
            )
            with urllib.request.urlopen(req, timeout=90) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if exc.code == 429 and attempt < attempts:
                wait = 5 * attempt
                log(f"  Wikidata API: 429, пауза {wait} сек...")
                time.sleep(wait)
                continue
            raise
    raise RuntimeError("Wikidata API: исчерпаны попытки")


def chunks(items, size: int):
    for i in range(0, len(items), size):
        yield items[i : i + size]


def claim_values(entity: dict, prop: str) -> list:
    values = []
    for claim in entity.get("claims", {}).get(prop, []):
        if claim.get("rank") == "deprecated":
            continue
        snak = claim.get("mainsnak", {})
        if snak.get("snaktype") != "value":
            continue
        values.append(snak.get("datavalue", {}).get("value"))
    return values


def gender_from_entity(entity: dict) -> str | None:
    """P21 -> male/female; preferred rank важнее normal, deprecated игнорируем."""
    found: list[tuple[bool, str]] = []
    for claim in entity.get("claims", {}).get("P21", []):
        if claim.get("rank") == "deprecated":
            continue
        snak = claim.get("mainsnak", {})
        if snak.get("snaktype") != "value":
            continue
        value = snak.get("datavalue", {}).get("value")
        qid = value.get("id") if isinstance(value, dict) else None
        if qid in GENDER_QIDS:
            found.append((claim.get("rank") == "preferred", GENDER_QIDS[qid]))
    for preferred, gender in found:
        if preferred:
            return gender
    return found[0][1] if found else None


def entity_labels(entity: dict) -> dict:
    result = {}
    for lang in ("ru", "en"):
        label = entity.get("labels", {}).get(lang)
        if label:
            result[lang] = label["value"]
    return result


def commons_file_url(filename: str) -> str:
    return (
        "https://commons.wikimedia.org/wiki/Special:FilePath/"
        + urllib.parse.quote(filename.replace(" ", "_"), safe="")
    )


def fetch_wikidata_api(imdb_ids: list[str]) -> dict:
    """Резервный путь: official API (CirrusSearch + wbgetentities)."""
    log(f"  Wikidata API: ищу {len(imdb_ids)} актёров...")
    qids: list[str] = []
    for index, imdb in enumerate(imdb_ids, 1):
        try:
            data = wikidata_api(
                {
                    "action": "query",
                    "list": "search",
                    "srsearch": f"haswbstatement:P345={imdb}",
                    "srlimit": "1",
                }
            )
        except Exception as exc:  # noqa: BLE001 - continue with other actors
            log(f"  {imdb}: ошибка поиска: {exc}")
            time.sleep(1)
            continue
        hits = data.get("query", {}).get("search", [])
        if hits:
            add_unique(qids, hits[0]["title"])
        else:
            log(f"  {imdb}: не найден в Wikidata")
        if index % 10 == 0:
            log(f"  Поиск QID: {index}/{len(imdb_ids)}, найдено {len(qids)}")
        time.sleep(1.0)
    if not qids:
        return {}

    entities: dict[str, dict] = {}
    for batch in chunks(qids, 50):
        try:
            data = wikidata_api(
                {
                    "action": "wbgetentities",
                    "ids": "|".join(batch),
                    "props": "labels|claims",
                    "languages": "ru|en",
                }
            )
        except Exception as exc:  # noqa: BLE001
            log(f"  Wikidata API: ошибка wbgetentities: {exc}")
            time.sleep(1)
            continue
        entities.update(data.get("entities", {}))
        time.sleep(0.2)

    actor_by_imdb: dict[str, tuple[str, dict]] = {}
    for qid, ent in entities.items():
        for imdb in claim_values(ent, "P345"):
            if isinstance(imdb, str) and imdb.startswith("nm"):
                actor_by_imdb[imdb] = (qid, ent)
                break

    birthplace_qids: set[str] = set()
    country_qids: set[str] = set()
    for _, ent in actor_by_imdb.values():
        for value in claim_values(ent, "P27"):
            if isinstance(value, dict) and value.get("id"):
                country_qids.add(value["id"])
        for value in claim_values(ent, "P19"):
            if isinstance(value, dict) and value.get("id"):
                birthplace_qids.add(value["id"])

    extra: dict[str, dict] = {}

    def fetch_extra(ids: set[str]) -> None:
        pending = [i for i in sorted(ids) if i not in extra and i not in entities]
        for batch in chunks(pending, 50):
            try:
                data = wikidata_api(
                    {
                        "action": "wbgetentities",
                        "ids": "|".join(batch),
                        "props": "labels|claims",
                        "languages": "ru|en",
                    }
                )
            except Exception as exc:  # noqa: BLE001
                log(f"  Wikidata API: ошибка доп. сущностей: {exc}")
                time.sleep(1)
                continue
            extra.update(data.get("entities", {}))
            time.sleep(0.2)

    fetch_extra(birthplace_qids)
    for bq in birthplace_qids:
        bp = extra.get(bq) or entities.get(bq)
        if not bp:
            continue
        for value in claim_values(bp, "P17"):
            if isinstance(value, dict) and value.get("id"):
                country_qids.add(value["id"])
    fetch_extra(country_qids)

    result: dict[str, dict] = {}
    for imdb, (qid, ent) in actor_by_imdb.items():
        rec = {
            "wikidata_id": qid,
            "labels": entity_labels(ent),
            "images": [],
            "gender": gender_from_entity(ent),
            "citizenship": {},
            "birth_countries": {},
        }
        for filename in claim_values(ent, "P18"):
            if isinstance(filename, str):
                add_unique(rec["images"], commons_file_url(filename))
        for value in claim_values(ent, "P27"):
            cq = value.get("id") if isinstance(value, dict) else None
            if cq:
                rec["citizenship"][cq] = entity_labels(extra.get(cq, {}))
        for value in claim_values(ent, "P19"):
            bq = value.get("id") if isinstance(value, dict) else None
            bp = extra.get(bq, {}) if bq else {}
            for country in claim_values(bp, "P17"):
                cq = country.get("id") if isinstance(country, dict) else None
                if cq:
                    rec["birth_countries"][cq] = entity_labels(extra.get(cq, {}))
        result[imdb] = rec

    log(f"  Wikidata API: данные найдены для {len(result)}")
    return result


def load_wikidata_cache() -> dict:
    if WIKIDATA_CACHE.exists():
        try:
            return json.loads(WIKIDATA_CACHE.read_text(encoding="utf-8"))
        except Exception as exc:  # noqa: BLE001
            log(f"  Кэш Wikidata повреждён, начинаю заново: {exc}")
    return {}


def save_wikidata_cache(cache: dict) -> None:
    WIKIDATA_CACHE.parent.mkdir(parents=True, exist_ok=True)
    tmp = WIKIDATA_CACHE.with_name(WIKIDATA_CACHE.name + ".tmp")
    tmp.write_text(json.dumps(cache, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(WIKIDATA_CACHE)


def add_unique(items: list, value) -> None:
    if value and value not in items:
        items.append(value)


# Исторические государства, которые не нужно дублировать, если есть современное.
SUPERSEDED_COUNTRIES = {
    "Q713750": "Q183",  # ФРГ -> Германия
    "Q15180": "Q159",  # СССР -> Россия
}


def resolve_labels(mapping: dict) -> list[str]:
    """mapping: QID -> {lang: label}; берём русскую подпись, иначе английскую."""
    result = []
    for qid, labels in mapping.items():
        superseded_by = SUPERSEDED_COUNTRIES.get(qid)
        if superseded_by and superseded_by in mapping:
            continue
        value = labels.get("ru") or labels.get("en")
        add_unique(result, value)
    return result


def parse_qlever_bindings(bindings: list[dict]) -> dict:
    by_id: dict[str, dict] = {}
    for b in bindings:
        imdb = b.get("imdb", {}).get("value")
        if not imdb:
            continue
        rec = by_id.setdefault(
            imdb,
            {
                "wikidata_id": None,
                "labels": {},
                "images": [],
                "gender": None,
                "citizenship": {},
                "birth_countries": {},
            },
        )
        item = b.get("item", {}).get("value")
        if item:
            rec["wikidata_id"] = item.rsplit("/", 1)[-1]
        if "itemLabel" in b:
            lang = b["itemLabel"].get("xml:lang", "")
            if lang in ("ru", "en"):
                rec["labels"][lang] = b["itemLabel"]["value"]
        if "image" in b:
            add_unique(rec["images"], b["image"]["value"])
        if "gender" in b:
            qid = b["gender"]["value"].rsplit("/", 1)[-1]
            if qid in GENDER_QIDS:
                rec["gender"] = GENDER_QIDS[qid]
        if "citizenship" in b and "citizenshipLabel" in b:
            qid = b["citizenship"]["value"].rsplit("/", 1)[-1]
            lang = b["citizenshipLabel"].get("xml:lang", "")
            if lang in ("ru", "en"):
                rec["citizenship"].setdefault(qid, {})[lang] = b["citizenshipLabel"][
                    "value"
                ]
        if "birthCountry" in b and "birthCountryLabel" in b:
            qid = b["birthCountry"]["value"].rsplit("/", 1)[-1]
            lang = b["birthCountryLabel"].get("xml:lang", "")
            if lang in ("ru", "en"):
                rec["birth_countries"].setdefault(qid, {})[lang] = b[
                    "birthCountryLabel"
                ]["value"]
    return by_id


def backfill_gender_cache(cache: dict) -> bool:
    """Дозаполняет P21 для записей, собранных до появления поля gender."""
    pending: dict[str, list[str]] = {}
    for imdb, rec in cache.items():
        if "gender" in rec:
            continue
        qid = rec.get("wikidata_id")
        if qid:
            pending.setdefault(qid, []).append(imdb)

    changed = False
    if pending:
        log(f"  Пол: дозапрашиваю P21 для {len(pending)} записей...")
        for batch in chunks(sorted(pending), 50):
            try:
                data = wikidata_api(
                    {
                        "action": "wbgetentities",
                        "ids": "|".join(batch),
                        "props": "claims",
                    }
                )
            except Exception as exc:  # noqa: BLE001 - повторим при следующем запуске
                log(f"  Пол: ошибка запроса P21: {exc}")
                continue
            entities = data.get("entities", {})
            for qid in batch:
                ent = entities.get(qid)
                if not ent:
                    continue
                gender = gender_from_entity(ent)
                for imdb in pending.get(qid, []):
                    cache[imdb]["gender"] = gender
                    changed = True
            time.sleep(0.2)

    # Записи без QID: пол определить нельзя, но фиксируем пустое значение.
    for rec in cache.values():
        if "gender" not in rec and not rec.get("wikidata_id"):
            rec["gender"] = None
            changed = True
    return changed


def enrich_with_wikidata(candidates: list[dict]) -> dict:
    cache = load_wikidata_cache()
    if backfill_gender_cache(cache):
        save_wikidata_cache(cache)
    missing = [c["id"] for c in candidates if c["id"] not in cache]
    log(
        f"Обогащаю {len(candidates)} актёров через Wikidata "
        f"(в кэше уже {len(candidates) - len(missing)})..."
    )

    # Для большой пачки SPARQL быстрее и не упирается в лимит Wikidata API.
    if missing and len(missing) > 100:
        log(f"  Новых {len(missing)}; сначала Wikidata SPARQL...")
        for start in range(0, len(missing), 50):
            batch = missing[start : start + 50]
            log(f"  SPARQL: батч {start + 1}–{start + len(batch)}")
            cache.update(parse_qlever_bindings(sparql_query(batch)))
            save_wikidata_cache(cache)
            time.sleep(1.0)
        missing = [i for i in missing if i not in cache]

    if missing:
        log(f"  Запрашиваю {len(missing)} через Wikidata API...")
        cache.update(fetch_wikidata_api(missing))
        save_wikidata_cache(cache)
        missing = [i for i in missing if i not in cache]

    if missing:
        log(f"  Осталось {len(missing)}; пробую Wikidata SPARQL...")
        for start in range(0, len(missing), 50):
            batch = missing[start : start + 50]
            log(f"  SPARQL: батч {start + 1}–{start + len(batch)}")
            cache.update(parse_qlever_bindings(sparql_query(batch)))
            save_wikidata_cache(cache)
            time.sleep(1.0)
        missing = [i for i in missing if i not in cache]

    found = sum(1 for c in candidates if c["id"] in cache)
    log(f"  Wikidata: данные есть для {found} из {len(candidates)}; кэш: {len(cache)}")
    if missing:
        log(f"  Не найдены: {', '.join(missing)}")
    return {c["id"]: cache[c["id"]] for c in candidates if c["id"] in cache}


def pick_image(images: list[str]) -> str | None:
    def priority(url: str) -> int:
        low = url.lower()
        if low.endswith((".jpg", ".jpeg")):
            return 0
        if low.endswith(".png"):
            return 1
        if low.endswith((".webp", ".tif", ".tiff")):
            return 2
        return 3

    return sorted(images, key=priority)[0] if images else None


# ---------------------------------------------------------------------------
# 3. Photos
# ---------------------------------------------------------------------------
def commons_thumb_url(image_url: str, width: int = 500) -> str:
    url = image_url.replace("http://", "https://", 1)
    sep = "&" if "?" in url else "?"
    return f"{url}{sep}width={width}"


def download_photo(nconst: str, image_url: str) -> Path | None:
    existing = sorted(PHOTOS.glob(f"{nconst}.*"))
    if existing and existing[0].stat().st_size > 5000:
        return existing[0]

    url = commons_thumb_url(image_url)
    for attempt in range(1, 5):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": UA, "Accept": "image/*"}
            )
            with urllib.request.urlopen(req, timeout=45) as resp:
                ctype = resp.headers.get("Content-Type", "").split(";")[0].strip()
                data = resp.read()
            if not ctype.startswith("image/") or len(data) < 1000:
                raise ValueError(f"не изображение: {ctype}, {len(data)} байт")
            ext = {
                "image/jpeg": ".jpg",
                "image/png": ".png",
                "image/webp": ".webp",
            }.get(ctype, ".jpg")
            path = PHOTOS / f"{nconst}{ext}"
            path.write_bytes(data)
            time.sleep(0.5)
            return path
        except urllib.error.HTTPError as exc:
            wait = 10 * attempt if exc.code == 429 else 2 * attempt
            log(f"  Фото {nconst}: попытка {attempt} не удалась: {exc}; пауза {wait} сек")
            if attempt < 4:
                time.sleep(wait)
        except Exception as exc:  # noqa: BLE001 - continue on bad image
            log(f"  Фото {nconst}: попытка {attempt} не удалась: {exc}")
            if attempt < 4:
                time.sleep(2 * attempt)
    return None


# ---------------------------------------------------------------------------
# 4. Export
# ---------------------------------------------------------------------------
FLAG_COLUMN = "В игре"
TRUE_MARKS = {"+", "да", "yes", "1", "true"}
FALSE_MARKS = {"-", "−", "–", "—", "нет", "no", "0", "false"}


def flag_value(value) -> bool | None:
    if value is None:
        return None
    text = str(value).strip().lower()
    if not text:
        return None
    if text in TRUE_MARKS:
        return True
    if text in FALSE_MARKS:
        return False
    return None


def read_flag_marks() -> dict[str, bool | None]:
    """Читает столбец «В игре» из actors.xlsx: ID IMDb -> True/False/None."""
    path = ROOT / "actors.xlsx"
    if not path.exists():
        return {}

    import openpyxl

    wb = openpyxl.load_workbook(path, read_only=True, data_only=True)
    ws = wb.active
    headers = [cell.value for cell in ws[1]]
    try:
        id_idx = headers.index("ID IMDb")
        flag_idx = headers.index(FLAG_COLUMN)
    except ValueError:
        wb.close()
        log(f"В actors.xlsx нет столбцов «ID IMDb» / «{FLAG_COLUMN}»")
        return {}

    marks = {}
    for row in ws.iter_rows(min_row=2, values_only=True):
        actor_id = row[id_idx]
        if actor_id:
            marks[str(actor_id).strip()] = flag_value(row[flag_idx])
    wb.close()
    return marks


def load_existing_flags() -> dict[str, bool | None]:
    path = ROOT / "actors.json"
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return {}
    return {
        actor["id"]: actor.get("in_game")
        for actor in data.get("actors", [])
        if actor.get("id")
    }


def apply_flags(
    actors: list[dict],
    marks: dict[str, bool | None],
    fallback: dict[str, bool | None] | None = None,
) -> None:
    fallback = fallback or {}
    for actor in actors:
        if actor["id"] in marks:
            actor["in_game"] = marks[actor["id"]]
        elif actor["id"] in fallback:
            actor["in_game"] = fallback[actor["id"]]
        else:
            actor.setdefault("in_game", None)


def export(actors: list[dict], meta: dict) -> None:
    apply_flags(actors, read_flag_marks(), load_existing_flags())
    out = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "source": "IMDb datasets + Wikidata + Wikimedia Commons",
        "metric": "сумма голосов IMDb фильмов, где актёр указан в главном составе",
        "count": len(actors),
        "stats": meta,
    }
    if any(actor.get("top_films") for actor in actors):
        out["top_films_updated_at"] = datetime.now(timezone.utc).isoformat()
    out["actors"] = actors
    (ROOT / "actors.json").write_text(
        json.dumps(out, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    log("Записан actors.json")

    build_preview(actors, meta)
    log("Записан actors_preview.html")


def build_preview(actors: list[dict], meta: dict) -> None:
    with_photo = sum(1 for a in actors if a.get("photo"))
    male = sum(1 for a in actors if a.get("gender") == "male")
    female = sum(1 for a in actors if a.get("gender") == "female")
    countries = {}
    for a in actors:
        for c in a.get("citizenship") or []:
            countries[c] = countries.get(c, 0) + 1
    top_countries = sorted(countries.items(), key=lambda kv: -kv[1])[:6]

    cards = []
    for a in actors:
        name = html.escape(a["name"])
        name_ru = html.escape(a.get("name_ru") or "")
        if a.get("photo"):
            photo_html = (
                f'<img src="{html.escape(a["photo"])}" alt="{name}" loading="lazy">'
            )
        else:
            initials = "".join(p[0] for p in a["name"].split()[:2]).upper()
            photo_html = f'<div class="no-photo">{html.escape(initials)}</div>'
        citizenship = " · ".join(a.get("citizenship") or []) or "—"
        birth_country = a.get("birth_country") or "—"
        score = f"{a['score']:,}".replace(",", " ")
        film_items = []
        for film in (a.get("top_films") or [])[:3]:
            title_ru = html.escape(str(film.get("title_ru") or film.get("title_en") or ""))
            title_en = str(film.get("title_en") or "")
            year_value = film.get("year")
            year_html = (
                f' <span class="film-year">({html.escape(str(year_value))})</span>'
                if year_value
                else ""
            )
            character_en = str(film.get("character") or "")
            character_ru = str(film.get("character_ru") or character_en)
            role_html = html.escape(character_ru) if character_ru else "—"
            if character_en and character_en != character_ru:
                role_html += (
                    f' <span class="film-role-en">{html.escape(character_en)}</span>'
                )
            title_attr = html.escape(title_en, quote=True)
            film_items.append(
                f'<li><div class="film-title" title="{title_attr}">'
                f"{title_ru}{year_html}</div>"
                f'<div class="film-role">{role_html}</div></li>'
            )
        films_html = ""
        if film_items:
            films_html = (
                '<div class="films"><div class="films-title">Популярные фильмы</div>'
                f'<ol>{"".join(film_items)}</ol></div>'
            )
        cards.append(
            f"""
      <article class="card" data-search="{html.escape((a['name'] + ' ' + (a.get('name_ru') or '')).lower())}">
        <div class="photo">
          {photo_html}
          <span class="rank">#{a['rank']}</span>
        </div>
        <div class="body">
          <h2>{name}</h2>
          <div class="ru">{name_ru or '&nbsp;'}</div>
          <div class="row"><span class="label">Гражданство</span><span>{html.escape(citizenship)}</span></div>
          <div class="row"><span class="label">Страна рождения</span><span>{html.escape(birth_country)}</span></div>
          <div class="row"><span class="label">Пол</span><span>{html.escape(a.get("gender_ru") or "—")}</span></div>
          {films_html}
          <div class="score">★ {score} <span>голосов IMDb</span></div>
        </div>
      </article>"""
        )

    html_doc = f"""<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Топ-{len(actors)} актёров — база</title>
<style>
  :root {{
    --bg: #0f1115; --card: #171a21; --card2: #1d212a;
    --text: #e8eaf0; --muted: #8b93a7; --accent: #f5c518; --line: #262b36;
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0; background: var(--bg); color: var(--text);
    font-family: "Segoe UI", system-ui, -apple-system, sans-serif;
  }}
  header {{
    padding: 40px 32px 24px; max-width: 1500px; margin: 0 auto;
  }}
  h1 {{ margin: 0 0 8px; font-size: 34px; letter-spacing: -0.5px; }}
  .subtitle {{ color: var(--muted); font-size: 15px; line-height: 1.6; max-width: 900px; }}
  .stats {{ display: flex; gap: 28px; margin-top: 22px; flex-wrap: wrap; }}
  .stat b {{ display: block; font-size: 24px; color: var(--accent); }}
  .stat span {{ color: var(--muted); font-size: 13px; }}
  .countries {{ margin-top: 16px; color: var(--muted); font-size: 14px; }}
  .countries span {{ color: #c9cfdd; }}
  .toolbar {{ max-width: 1500px; margin: 0 auto; padding: 0 32px 20px; }}
  input[type="search"] {{
    width: 100%; max-width: 420px; padding: 12px 16px; border-radius: 10px;
    border: 1px solid var(--line); background: var(--card); color: var(--text);
    font-size: 15px; outline: none;
  }}
  input[type="search"]:focus {{ border-color: var(--accent); }}
  .grid {{
    max-width: 1500px; margin: 0 auto; padding: 0 32px 60px;
    display: grid; gap: 18px;
    grid-template-columns: repeat(auto-fill, minmax(240px, 1fr));
  }}
  .card {{
    background: var(--card); border: 1px solid var(--line); border-radius: 14px;
    overflow: hidden; transition: transform .15s, border-color .15s;
  }}
  .card:hover {{ transform: translateY(-3px); border-color: #3a4152; }}
  .photo {{ position: relative; aspect-ratio: 3 / 4; background: var(--card2); }}
  .photo img {{ width: 100%; height: 100%; object-fit: cover; display: block; }}
  .no-photo {{
    width: 100%; height: 100%; display: grid; place-items: center;
    font-size: 46px; font-weight: 700; color: #394154; background: var(--card2);
  }}
  .rank {{
    position: absolute; top: 10px; left: 10px; background: rgba(15,17,21,.82);
    color: var(--accent); font-weight: 700; font-size: 13px;
    padding: 4px 9px; border-radius: 7px; backdrop-filter: blur(4px);
  }}
  .body {{ padding: 14px 15px 16px; }}
  .body h2 {{ margin: 0; font-size: 17px; line-height: 1.25; }}
  .ru {{ color: var(--muted); font-size: 13px; margin-top: 3px; min-height: 18px; }}
  .row {{
    display: flex; justify-content: space-between; gap: 10px;
    font-size: 12.5px; margin-top: 8px; color: #c9cfdd;
  }}
  .row .label {{ color: var(--muted); white-space: nowrap; }}
  .films {{
    margin-top: 12px; padding-top: 10px; border-top: 1px solid var(--line);
  }}
  .films-title {{
    color: var(--muted); font-size: 11px; letter-spacing: .06em;
    text-transform: uppercase; margin-bottom: 6px;
  }}
  .films ol {{
    margin: 0; padding-left: 18px; color: #c9cfdd; font-size: 12.5px;
  }}
  .films li {{ margin-bottom: 7px; }}
  .films li:last-child {{ margin-bottom: 0; }}
  .film-title {{ color: var(--text); line-height: 1.3; }}
  .film-year {{ color: var(--muted); }}
  .film-role {{
    color: #aeb7c9; font-size: 12px; margin-top: 1px; line-height: 1.3;
  }}
  .film-role-en {{ color: var(--muted); }}
  .score {{
    margin-top: 12px; padding-top: 10px; border-top: 1px solid var(--line);
    color: var(--accent); font-weight: 600; font-size: 14px;
  }}
  .score span {{ color: var(--muted); font-weight: 400; font-size: 11px; }}
  footer {{ color: #5c6478; text-align: center; font-size: 12px; padding: 0 32px 40px; }}
</style>
</head>
<body>
<header>
  <h1>Топ-{len(actors)} актёров <span style="color:var(--accent)">·</span> база</h1>
  <div class="subtitle">
    Отбор по сумме голосов IMDb за фильмы, где актёр указан в главном составе.
    Имена, гражданство, пол и страна рождения — IMDb и Wikidata, портреты — Wikimedia Commons.
  </div>
  <div class="stats">
    <div class="stat"><b>{len(actors)}</b><span>актёров в базе</span></div>
    <div class="stat"><b>{with_photo}</b><span>с фотографиями</span></div>
    <div class="stat"><b>{male} / {female}</b><span>мужчин / женщин</span></div>
    <div class="stat"><b>{len(countries)}</b><span>стран гражданства</span></div>
  </div>
  <div class="countries"><span>Частые страны:</span> {html.escape(' · '.join(f'{c} ({n})' for c, n in top_countries))}</div>
</header>
<div class="toolbar">
  <input type="search" id="search" placeholder="Поиск по имени...">
</div>
<main class="grid" id="grid">
{''.join(cards)}
</main>
<footer>
  Данные: IMDb datasets (weekly), Wikidata, Wikimedia Commons. Фото могут быть защищены авторским правом — использовать с атрибуцией.
</footer>
<script>
  const input = document.getElementById('search');
  const cards = [...document.querySelectorAll('.card')];
  input.addEventListener('input', () => {{
    const q = input.value.trim().toLowerCase();
    for (const card of cards) {{
      card.style.display = !q || card.dataset.search.includes(q) ? '' : 'none';
    }}
  }});
</script>
</body>
</html>"""
    (ROOT / "actors_preview.html").write_text(html_doc, encoding="utf-8")


# ---------------------------------------------------------------------------
def main() -> None:
    started = time.time()
    PHOTOS.mkdir(parents=True, exist_ok=True)

    candidates, imdb_stats = build_imdb_ranking()
    wikidata = enrich_with_wikidata(candidates)

    log("Собираю карточки и качаю фото...")
    actors = []
    missing_photo = []
    missing_country = []

    for cand in candidates:
        if len(actors) >= TOP_N:
            break
        wd = wikidata.get(cand["id"], {})
        labels = wd.get("labels", {})
        citizenship = resolve_labels(wd.get("citizenship", {}))
        birth_countries = resolve_labels(wd.get("birth_countries", {}))
        birth_country = birth_countries[0] if birth_countries else None
        gender = wd.get("gender")
        photo_url = pick_image(wd.get("images", []))
        photo_path = download_photo(cand["id"], photo_url) if photo_url else None
        if not photo_path:
            missing_photo.append(cand["name"])
        if not citizenship and not birth_country:
            missing_country.append(cand["name"])

        actor = {
            "rank": cand["rank"],
            "id": cand["id"],
            "name": cand["name"],
            "name_ru": labels.get("ru"),
            "photo": str(photo_path.relative_to(ROOT)).replace("\\", "/")
            if photo_path
            else None,
            "gender": gender,
            "gender_ru": GENDER_RU.get(gender),
            "citizenship": citizenship,
            "birth_country": birth_country,
            "score": cand["score"],
            "imdb_url": f"https://www.imdb.com/name/{cand['id']}/",
            "wikidata_id": wd.get("wikidata_id"),
        }
        actors.append(actor)
        log(f"  {cand['rank']:>2}. {cand['name']} — {', '.join(citizenship) or 'страна?'}")

    meta = {
        **imdb_stats,
        "candidates": len(candidates),
        "with_photo": sum(1 for a in actors if a["photo"]),
        "with_gender": sum(1 for a in actors if a["gender"]),
        "with_citizenship": sum(1 for a in actors if a["citizenship"]),
        "with_birth_country": sum(1 for a in actors if a["birth_country"]),
        "missing_photo": missing_photo,
        "missing_gender": [a["name"] for a in actors if not a["gender"]],
        "missing_country": missing_country,
        "elapsed_sec": round(time.time() - started, 1),
    }

    import build_actor_top_films as F

    F.enrich_actors(actors)
    export(actors, meta)

    log("Готово.")
    log(f"  актёров: {len(actors)}")
    log(f"  с фото: {meta['with_photo']}")
    log(f"  с полом: {meta['with_gender']}")
    log(f"  без фото: {', '.join(missing_photo) if missing_photo else 'нет'}")
    log(f"  без пола: {', '.join(meta['missing_gender']) if meta['missing_gender'] else 'нет'}")
    log(f"  без страны: {', '.join(missing_country) if missing_country else 'нет'}")
    log(f"  время: {meta['elapsed_sec']} сек")


if __name__ == "__main__":
    main()

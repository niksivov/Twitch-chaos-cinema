# -*- coding: utf-8 -*-
"""
Расширение базы актёров актёрами из ролей «В игре».

Что делает:
  1. Берёт из films.json все роли с in_game=true в фильмах с in_game=true.
  2. Находит актёров из этих ролей, которых ещё нет в actors.json, и
     сопоставляет их с IMDb ID (nconst) по локальным IMDb-датасетам.
  3. Считает IMDb score (та же метрика, что и для топ-1000) и ранги 1001+.
  4. Обогащает данные через Wikidata (кэш + SPARQL + API-fallback).
  5. Скачивает фото с Wikimedia Commons (P18; плюс ручной список свободных
     файлов, найденных в Commons). Фото без свободного источника не ставятся.
  6. Считает top_films через build_actor_top_films (кэш + переводы).
  7. Дописывает карточки в actors.json: с фото — in_game=true, без фото —
     in_game=false. Существующие 1000 записей не изменяются.

Запуск:  py scripts/add_film_cast.py
После него:  py scripts/export_actors_excel.py  (обновит actors.xlsx)
"""
import copy
import io
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

import duckdb
from PIL import Image, ImageOps

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B
import build_actor_top_films as F

ACTORS_PATH = B.ROOT / "actors.json"
FILMS_PATH = B.ROOT / "films.json"
PHOTOS = B.PHOTOS

ACTOR_KEYS = [
    "rank",
    "id",
    "name",
    "name_ru",
    "photo",
    "gender",
    "gender_ru",
    "citizenship",
    "birth_country",
    "score",
    "imdb_url",
    "wikidata_id",
    "top_films",
    "in_game",
]

# Свободные фото, найденные в Commons вручную (P18 у этих актёров нет).
DIRECT_COMMONS_FILES = {
    "Melora Walters": "Melora Walters Tribeca 2026.jpg",
    "Milly Shapiro": "Milly Shapiro (cropped).jpg",
}

PHOTO_WIDTH = 500
PHOTO_DELAY = 1.5
PHOTO_ATTEMPTS = 6


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def save_json_atomic(path: Path, data: dict) -> None:
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(path)


# ---------------------------------------------------------------------------
# 1. Целевые актёры и nconst
# ---------------------------------------------------------------------------
def collect_new_cast(actors: list[dict]) -> dict[str, str]:
    """Возвращает {name: nconst} для отсутствующих в базе актёров из ролей «+»."""
    films = load_json(FILMS_PATH).get("films", [])
    existing_names = {str(a.get("name", "")) for a in actors}
    in_game_films = {f["id"]: f for f in films if f.get("in_game") is True}

    role_pairs: list[tuple[str, str]] = []
    all_names: set[str] = set()
    for film in in_game_films.values():
        for role in film.get("roles", []):
            if role.get("in_game") is not True:
                continue
            name = str(role.get("actor", "")).strip()
            if not name:
                continue
            role_pairs.append((film["id"], name))
            all_names.add(name)

    missing_names = sorted(all_names - existing_names)
    B.log(
        f"Роли «+» в фильмах «В игре»: {len(role_pairs)}; "
        f"уникальных актёров: {len(all_names)}; уже в базе: "
        f"{len(all_names) - len(missing_names)}; новых: {len(missing_names)}"
    )
    if not missing_names:
        return {}

    wanted = set(missing_names)
    con = duckdb.connect(":memory:")
    try:
        con.execute("SET threads=4")
        con.execute("CREATE TEMP TABLE target_films (tconst VARCHAR)")
        con.executemany(
            "INSERT INTO target_films VALUES (?)",
            [(film_id,) for film_id in in_game_films],
        )
        rows = con.execute(
            f"""
            SELECT p.tconst, p.nconst, n.primaryName
            FROM {B.read_tsv('title.principals.tsv.gz', B.PRINCIPALS_COLS)} p
            JOIN target_films tf ON tf.tconst = p.tconst
            JOIN {B.read_tsv('name.basics.tsv.gz', B.NAMES_COLS)} n
              ON n.nconst = p.nconst
            WHERE p.category IN ('actor', 'actress')
            """
        ).fetchall()
    finally:
        con.close()

    by_film_name: dict[tuple[str, str], set[str]] = {}
    for tconst, nconst, name in rows:
        if name in wanted:
            by_film_name.setdefault((tconst, name), set()).add(nconst)

    result: dict[str, str] = {}
    problems: list[str] = []
    for film_id, name in role_pairs:
        if name not in wanted:
            continue
        candidates = by_film_name.get((film_id, name), set())
        if len(candidates) != 1:
            problems.append(f"{film_id} / {name}: nconst={sorted(candidates)}")
            continue
        nconst = next(iter(candidates))
        previous = result.get(name)
        if previous is not None and previous != nconst:
            problems.append(f"{name}: несколько nconst {previous}, {nconst}")
            continue
        result[name] = nconst

    unresolved = [name for name in missing_names if name not in result]
    if problems or unresolved:
        for line in problems[:30]:
            B.log(f"  ПРОБЛЕМА: {line}")
        raise SystemExit(
            "Не удалось однозначно сопоставить с IMDb ID: "
            f"{len(unresolved)} актёров"
        )

    unique_ids = set(result.values())
    if len(unique_ids) != len(result):
        raise SystemExit("У разных актёров совпали IMDb ID")
    existing_ids = {str(a.get("id", "")) for a in actors}
    overlap = unique_ids & existing_ids
    if overlap:
        raise SystemExit(f"ID уже есть в actors.json: {sorted(overlap)[:10]}")
    return result


# ---------------------------------------------------------------------------
# 2. IMDb score
# ---------------------------------------------------------------------------
def compute_scores(nconsts: list[str]) -> dict[str, int]:
    B.log(f"Считаю IMDb score для {len(nconsts)} новых актёров...")
    con = duckdb.connect(":memory:")
    try:
        con.execute("SET threads=4")
        con.execute("CREATE TEMP TABLE target_actors (nconst VARCHAR)")
        con.executemany(
            "INSERT INTO target_actors VALUES (?)", [(item,) for item in nconsts]
        )
        con.execute(
            f"""
            CREATE TEMP TABLE credits AS
            SELECT DISTINCT p.nconst, p.tconst
            FROM {B.read_tsv('title.principals.tsv.gz', B.PRINCIPALS_COLS)} p
            JOIN target_actors t ON t.nconst = p.nconst
            WHERE p.category IN ('actor', 'actress')
            """
        )
        rows = con.execute(
            f"""
            SELECT c.nconst, SUM(TRY_CAST(r.numVotes AS BIGINT)) AS score
            FROM credits c
            JOIN {B.read_tsv('title.basics.tsv.gz', B.BASICS_COLS)} b
              ON b.tconst = c.tconst
             AND b.titleType = 'movie'
             AND b.isAdult = '0'
            JOIN {B.read_tsv('title.ratings.tsv.gz', B.RATINGS_COLS)} r
              ON r.tconst = c.tconst
             AND TRY_CAST(r.numVotes AS BIGINT) >= 500
            GROUP BY c.nconst
            """
        ).fetchall()
    finally:
        con.close()

    scores = {nconst: int(score) for nconst, score in rows}
    missing = [item for item in nconsts if item not in scores]
    if missing:
        raise SystemExit(f"Не посчитан score у {len(missing)}: {missing[:10]}")
    return scores


# ---------------------------------------------------------------------------
# 3. Wikidata
# ---------------------------------------------------------------------------
def enrich_wikidata(nconsts: list[str]) -> dict:
    cache = B.load_wikidata_cache()
    missing = [item for item in nconsts if item not in cache]
    B.log(f"Wikidata: нужно {len(nconsts)}, в кэше уже {len(nconsts) - len(missing)}")
    for start in range(0, len(missing), 40):
        batch = missing[start : start + 40]
        bindings = B.sparql_query(batch, attempts=4)
        parsed = B.parse_qlever_bindings(bindings)
        cache.update(parsed)
        B.save_wikidata_cache(cache)
        found_total = sum(1 for item in nconsts if item in cache)
        B.log(
            f"  SPARQL: {start + len(batch)}/{len(missing)}, "
            f"всего найдено {found_total}/{len(nconsts)}"
        )
        time.sleep(1.0)

    still = [item for item in nconsts if item not in cache]
    if still:
        B.log(f"  Wikidata API fallback для {len(still)}...")
        cache.update(B.fetch_wikidata_api(still))
        B.save_wikidata_cache(cache)

    found = [item for item in nconsts if item in cache]
    not_found = [item for item in nconsts if item not in cache]
    B.log(f"Wikidata: данные есть для {len(found)} из {len(nconsts)}; без Wikidata: {len(not_found)}")
    return cache


# ---------------------------------------------------------------------------
# 4. Фото
# ---------------------------------------------------------------------------
def _http_get_image_once(url: str) -> bytes:
    req = urllib.request.Request(
        url, headers={"User-Agent": B.UA, "Accept": "image/*"}
    )
    with urllib.request.urlopen(req, timeout=45) as resp:
        ctype = resp.headers.get("Content-Type", "").split(";")[0].strip()
        data = resp.read()
    if not ctype.startswith("image/"):
        raise ValueError(f"не изображение: {ctype}, {len(data)} байт")
    if len(data) < 1000:
        raise ValueError(f"слишком маленький ответ: {len(data)} байт")
    return data


def _existing_photo(nconst: str) -> Path | None:
    for ext in (".jpg", ".jpeg", ".png", ".webp"):
        path = PHOTOS / f"{nconst}{ext}"
        if path.exists() and path.stat().st_size > 5000:
            return path
    return None


def _process_photo_bytes(nconst: str, raw: bytes) -> Path:
    image = Image.open(io.BytesIO(raw))
    image.load()
    image = ImageOps.exif_transpose(image)
    if image.width < 80 or image.height < 80:
        raise ValueError(f"слишком маленькое изображение {image.width}x{image.height}")
    if image.mode in ("RGBA", "LA") or (
        image.mode == "P" and "transparency" in image.info
    ):
        rgba = image.convert("RGBA")
        background = Image.new("RGB", rgba.size, (255, 255, 255))
        background.paste(rgba, mask=rgba.split()[-1])
        image = background
    else:
        image = image.convert("RGB")
    if image.width > PHOTO_WIDTH:
        height = max(1, round(image.height * PHOTO_WIDTH / image.width))
        image = image.resize((PHOTO_WIDTH, height), Image.Resampling.LANCZOS)
    out = io.BytesIO()
    image.save(out, format="JPEG", quality=88, optimize=True)
    data = out.getvalue()
    if len(data) < 2000:
        raise ValueError(f"итоговый JPEG слишком маленький: {len(data)} байт")
    target = PHOTOS / f"{nconst}.jpg"
    tmp = PHOTOS / f".{nconst}.jpg.tmp"
    tmp.write_bytes(data)
    os.replace(tmp, target)
    return target


def download_one_photo(nconst: str, image_url: str) -> tuple[str, Path | None, str]:
    existing = _existing_photo(nconst)
    if existing is not None:
        return nconst, existing, ""
    url = B.commons_thumb_url(image_url, PHOTO_WIDTH)
    if "width=" in url and "width=500" not in url:
        url = re.sub(r"width=\d+", f"width={PHOTO_WIDTH}", url)
    last_error = ""
    suspicious_requirement = 0.0
    for attempt in range(1, PHOTO_ATTEMPTS + 1):
        time.sleep(PHOTO_DELAY * (1.0 + suspicious_requirement))
        try:
            raw = _http_get_image_once(url)
            return nconst, _process_photo_bytes(nconst, raw), ""
        except urllib.error.HTTPError as exc:
            last_error = f"{type(exc).__name__}: {exc}"
            if exc.code == 429:
                retry_after = exc.headers.get("Retry-After") if exc.headers else None
                wait = (
                    int(retry_after)
                    if retry_after and retry_after.isdigit()
                    else 45 * attempt
                )
                wait = min(max(wait, 20), 180)
                B.log(f"  Фото {nconst}: 429, пауза {wait} с (попытка {attempt}/{PHOTO_ATTEMPTS})")
                time.sleep(wait)
                suspicious_requirement = 1.0
            elif attempt < PHOTO_ATTEMPTS:
                time.sleep(2 * attempt)
        except Exception as exc:  # noqa: BLE001 - retry and continue
            last_error = f"{type(exc).__name__}: {exc}"
            if attempt < PHOTO_ATTEMPTS:
                time.sleep(2 * attempt)
    return nconst, None, last_error or "неизвестная ошибка"


def download_photos(
    tasks: list[tuple[str, str, str]],
) -> tuple[dict[str, str], dict[str, str]]:
    """tasks: [(nconst, name, image_url)]. Возвращает (photo_paths, errors)."""
    photos: dict[str, str] = {}
    errors: dict[str, str] = {}
    if not tasks:
        return photos, errors
    pending = [t for t in tasks if _existing_photo(t[0]) is None]
    B.log(
        f"Скачиваю фото: всего {len(tasks)}, уже на диске {len(tasks) - len(pending)}, "
        f"к загрузке {len(pending)} (последовательно, пауза {PHOTO_DELAY} с)..."
    )
    done = len(tasks) - len(pending)
    for nconst, name, url in tasks:
        if _existing_photo(nconst) is not None:
            photos[nconst] = str(
                _existing_photo(nconst).relative_to(B.ROOT)
            ).replace("\\", "/")
    for nconst, name, url in pending:
        _, path, error = download_one_photo(nconst, url)
        done += 1
        if path is not None:
            photos[nconst] = str(path.relative_to(B.ROOT)).replace("\\", "/")
        else:
            errors[nconst] = error
            B.log(f"  Фото не скачано: {name} ({nconst}): {error}")
        if done % 25 == 0 or done == len(tasks):
            B.log(
                f"  Фото: {done}/{len(tasks)}, успешно {len(photos)}, ошибок {len(errors)}"
            )
    return photos, errors


# ---------------------------------------------------------------------------
# 5. Сборка и сохранение
# ---------------------------------------------------------------------------
def build_new_actor(
    nconst: str,
    name: str,
    rank: int,
    score: int,
    wd: dict,
    photo: str | None,
) -> dict:
    labels = wd.get("labels", {}) or {}
    citizenship = B.resolve_labels(wd.get("citizenship", {}) or {})
    birth_countries = B.resolve_labels(wd.get("birth_countries", {}) or {})
    gender = wd.get("gender")
    actor = {
        "rank": rank,
        "id": nconst,
        "name": name,
        "name_ru": labels.get("ru"),
        "photo": photo,
        "gender": gender,
        "gender_ru": B.GENDER_RU.get(gender),
        "citizenship": citizenship,
        "birth_country": birth_countries[0] if birth_countries else None,
        "score": score,
        "imdb_url": f"https://www.imdb.com/name/{nconst}/",
        "wikidata_id": wd.get("wikidata_id"),
        "top_films": [],
        "in_game": photo is not None,
    }
    return {key: actor.get(key) for key in ACTOR_KEYS}


def main() -> None:
    started = time.time()
    PHOTOS.mkdir(parents=True, exist_ok=True)
    data = load_json(ACTORS_PATH)
    all_existing = data.get("actors", [])
    # База топ-1000 — записи с rank 1..1000. Всё, что добавлено этим
    # скриптом (rank 1001+), при повторном запуске пересобирается заново:
    # так можно докачать фото и исправить флаги, не трогая исходные 1000.
    base_actors = [
        a for a in all_existing if 1 <= int(a.get("rank") or 0) <= 1000
    ]
    if len(base_actors) != 1000:
        raise SystemExit(
            f"В actors.json ожидались 1000 исходных записей (rank 1..1000), "
            f"найдено {len(base_actors)}"
        )
    if len(all_existing) != len(base_actors):
        B.log(
            f"Повторный запуск: в actors.json уже {len(all_existing)} записей; "
            "новые записи (rank 1001+) будут пересобраны."
        )

    new_cast = collect_new_cast(base_actors)
    if not new_cast:
        B.log("Новых актёров нет — actors.json не изменён.")
        return

    nconsts = sorted(set(new_cast.values()))
    name_by_id = {nconst: name for name, nconst in new_cast.items()}

    scores = compute_scores(nconsts)
    min_existing_score = min(int(a.get("score", 0)) for a in base_actors)
    max_new_score = max(scores.values())
    B.log(
        f"Score новых: max {max_new_score:,} (rank 1000: {min_existing_score:,}); "
        f"выше порога: {sum(1 for s in scores.values() if s > min_existing_score)}"
    )
    if max_new_score > min_existing_score:
        raise SystemExit("Новый актёр оказался бы выше топ-1000 — ранги 1001+ некорректны")

    wd_cache = enrich_wikidata(nconsts)

    # Задачи на фото: P18 из Wikidata.
    photo_tasks: list[tuple[str, str, str]] = []
    direct_ids: set[str] = set()
    for nconst in nconsts:
        wd = wd_cache.get(nconst, {}) or {}
        image_url = B.pick_image(wd.get("images", []) or [])
        if image_url:
            photo_tasks.append((nconst, name_by_id[nconst], image_url))
        if name_by_id[nconst] in DIRECT_COMMONS_FILES:
            direct_ids.add(nconst)

    photo_paths, photo_errors = download_photos(photo_tasks)

    # Ручной список свободных файлов Commons для тех, у кого нет P18/фото.
    direct_tasks: list[tuple[str, str, str]] = []
    for nconst in sorted(direct_ids):
        if nconst in photo_paths:
            continue
        name = name_by_id[nconst]
        file_name = DIRECT_COMMONS_FILES[name]
        direct_tasks.append((nconst, name, B.commons_file_url(file_name)))
    if direct_tasks:
        direct_paths, direct_errors = download_photos(direct_tasks)
        photo_paths.update(direct_paths)
        photo_errors.update(direct_errors)

    ranked_ids = sorted(
        nconsts, key=lambda item: (-scores[item], item)
    )
    new_actors: list[dict] = []
    for offset, nconst in enumerate(ranked_ids):
        wd = wd_cache.get(nconst, {}) or {}
        new_actors.append(
            build_new_actor(
                nconst=nconst,
                name=name_by_id[nconst],
                rank=1001 + offset,
                score=scores[nconst],
                wd=wd,
                photo=photo_paths.get(nconst),
            )
        )

    B.log(f"Считаю top_films для {len(new_actors)} новых актёров...")
    F.enrich_actors(new_actors)
    for actor in new_actors:
        actor["top_films"] = actor.get("top_films", [])
        if not actor["top_films"]:
            B.log(f"  Внимание: нет top_films у {actor['name']}")
    new_actors = [{key: actor.get(key) for key in ACTOR_KEYS} for actor in new_actors]

    all_actors = copy.deepcopy(base_actors) + new_actors
    meta = dict(data.get("stats", {}))
    meta["candidates"] = len(all_actors)
    meta["with_photo"] = sum(1 for a in all_actors if a.get("photo"))
    meta["with_gender"] = sum(1 for a in all_actors if a.get("gender"))
    meta["with_citizenship"] = sum(1 for a in all_actors if a.get("citizenship"))
    meta["with_birth_country"] = sum(1 for a in all_actors if a.get("birth_country"))
    meta["missing_photo"] = [
        a["name"] for a in all_actors if not a.get("photo")
    ]
    meta["missing_gender"] = [a["name"] for a in all_actors if not a.get("gender")]
    meta["missing_country"] = [
        a["name"]
        for a in all_actors
        if not a.get("citizenship") and not a.get("birth_country")
    ]

    now = datetime.now(timezone.utc).isoformat()
    out = {
        "generated_at": now,
        "source": data.get("source", "IMDb datasets + Wikidata + Wikimedia Commons"),
        "metric": data.get("metric", ""),
        "count": len(all_actors),
        "stats": meta,
        "top_films_updated_at": now,
        "actors": all_actors,
    }
    save_json_atomic(ACTORS_PATH, out)
    B.build_preview(all_actors, meta)

    new_plus = sum(1 for a in new_actors if a.get("in_game") is True)
    new_minus = len(new_actors) - new_plus
    no_photo = [a["name"] for a in new_actors if not a.get("photo")]
    no_wd = [a["name"] for a in new_actors if not a.get("wikidata_id")]
    no_ru = [a["name"] for a in new_actors if not a.get("name_ru")]
    B.log("Готово.")
    B.log(f"  Добавлено: {len(new_actors)}; с фото и «+»: {new_plus}; без фото и «−»: {new_minus}")
    B.log(f"  Всего в базе: {len(all_actors)}; «+»: {sum(1 for a in all_actors if a.get('in_game') is True)}; «−»: {sum(1 for a in all_actors if a.get('in_game') is False)}")
    B.log(f"  Всего с фото: {meta['with_photo']}; без фото: {len(meta['missing_photo'])}")
    B.log(f"  Без фото (новые, {len(no_photo)}): {', '.join(no_photo)}")
    B.log(f"  Без Wikidata (новые, {len(no_wd)}): {', '.join(no_wd)}")
    B.log(f"  Без name_ru (новые, {len(no_ru)}): {', '.join(no_ru)}")
    B.log(f"  Время: {round(time.time() - started, 1)} с")


if __name__ == "__main__":
    main()

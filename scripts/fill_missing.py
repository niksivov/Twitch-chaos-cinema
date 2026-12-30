# -*- coding: utf-8 -*-
"""Дозаполнение карточек, которых не хватило из-за лимитов Wikidata."""
import json
import time

import build_actors as B

with open(B.ROOT / "actors.json", encoding="utf-8") as f:
    data = json.load(f)

actors = data["actors"]
missing = [a for a in actors if not a.get("citizenship") or not a.get("photo")]
B.log(f"Не хватает данных: {len(missing)} — {', '.join(a['name'] for a in missing)}")

cache = B.load_wikidata_cache()
if B.backfill_gender_cache(cache):
    B.save_wikidata_cache(cache)
need_ids = [a["id"] for a in missing if a["id"] not in cache]
if need_ids:
    B.log(f"Запрашиваю {len(need_ids)} через Wikidata API...")
    cache.update(B.fetch_wikidata_api(need_ids))
    B.save_wikidata_cache(cache)

still = [a for a in missing if a["id"] not in cache]
if still:
    B.log(f"QLever-фолбэк для {len(still)}...")
    for start in range(0, len(still), 50):
        batch = [a["id"] for a in still[start : start + 50]]
        cache.update(B.parse_qlever_bindings(B.sparql_query(batch)))
        B.save_wikidata_cache(cache)
        time.sleep(0.5)

updated = 0
for a in actors:
    wd = cache.get(a["id"])
    if not wd:
        continue
    labels = wd.get("labels", {})
    citizenship = B.resolve_labels(wd.get("citizenship", {}))
    birth_countries = B.resolve_labels(wd.get("birth_countries", {}))
    if labels.get("ru"):
        a["name_ru"] = labels["ru"]
    if "gender" in wd:
        a["gender"] = wd["gender"]
        a["gender_ru"] = B.GENDER_RU.get(wd["gender"])
    if citizenship:
        a["citizenship"] = citizenship
    if birth_countries:
        a["birth_country"] = birth_countries[0]
    a["wikidata_id"] = wd.get("wikidata_id") or a.get("wikidata_id")
    image = B.pick_image(wd.get("images", []))
    if image and not a.get("photo"):
        path = B.download_photo(a["id"], image)
        if path:
            a["photo"] = str(path.relative_to(B.ROOT)).replace("\\", "/")
    updated += 1

data["stats"]["with_photo"] = sum(1 for a in actors if a.get("photo"))
data["stats"]["with_gender"] = sum(1 for a in actors if a.get("gender"))
data["stats"]["missing_gender"] = [
    a["name"] for a in actors if not a.get("gender")
]
data["stats"]["with_citizenship"] = sum(1 for a in actors if a.get("citizenship"))
data["stats"]["with_birth_country"] = sum(1 for a in actors if a.get("birth_country"))
data["stats"]["missing_photo"] = [a["name"] for a in actors if not a.get("photo")]
data["stats"]["missing_country"] = [
    a["name"] for a in actors if not a.get("citizenship") and not a.get("birth_country")
]
B.export(actors, data["stats"])

B.log(f"Обновлено карточек: {updated}")
B.log(f"С фото: {data['stats']['with_photo']}/{len(actors)}")
B.log(f"С полом: {data['stats']['with_gender']}/{len(actors)}")
B.log(f"Без пола: {', '.join(data['stats']['missing_gender']) or 'нет'}")
B.log(f"Без страны: {', '.join(data['stats']['missing_country']) or 'нет'}")

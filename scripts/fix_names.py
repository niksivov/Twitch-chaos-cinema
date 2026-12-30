# -*- coding: utf-8 -*-
"""Восстанавливаем естественные русские имена; ruwiki — только если он чище."""
import json
import re

import build_actors as B

with open(B.ROOT / "actors.json", encoding="utf-8") as f:
    data = json.load(f)

actors = data["actors"]
cache = B.load_wikidata_cache()


def uninvert(title: str) -> str:
    m = re.match(r"^([^,]+),\s*(.+)$", title)
    if m:
        return f"{m.group(2).strip()} {m.group(1).strip()}"
    return title.strip()


changed = 0
for actor in actors:
    wd = cache.get(actor["id"], {})
    wd_label = (wd.get("labels") or {}).get("ru")
    ruwiki_title = wd.get("ruwiki_title")
    candidate = uninvert(ruwiki_title) if ruwiki_title else None

    name = wd_label or candidate or actor.get("name_ru") or actor["name"]
    if wd_label and candidate:
        wd_words = len(wd_label.split())
        rw_words = len(candidate.split())
        # ruwiki выигрывает, только если в Wikidata явно полное/юридическое имя.
        if (
            wd_words >= 4
            and rw_words < wd_words
            and "младший" not in wd_label
            and "старший" not in wd_label
        ):
            name = candidate

    if name != actor.get("name_ru"):
        B.log(f"{actor['name']}: «{actor.get('name_ru')}» -> «{name}»")
        actor["name_ru"] = name
        changed += 1

B.export(actors, data["stats"])
B.log(f"Имён исправлено: {changed}")

# -*- coding: utf-8 -*-
import json
import os

with open("actors.json", encoding="utf-8") as f:
    data = json.load(f)

actors = data["actors"]
print("count:", len(actors))
print("no ru name:", [a["name"] for a in actors if not a.get("name_ru")])
print(
    "no photo file:",
    [a["name"] for a in actors if not a.get("photo") or not os.path.exists(a["photo"])],
)
print("no gender:", [a["name"] for a in actors if not a.get("gender")])
print("no citizenship:", [a["name"] for a in actors if not a.get("citizenship")])
print("no birth country:", [a["name"] for a in actors if not a.get("birth_country")])
print()
for a in actors:
    print(
        f"{a['rank']:2}. {a['name']:24} | {a.get('name_ru') or '-':30} | "
        f"{a.get('gender_ru') or '-':8} | "
        f"{', '.join(a.get('citizenship') or []) or '-':32} | "
        f"{a.get('birth_country') or '-'}"
    )

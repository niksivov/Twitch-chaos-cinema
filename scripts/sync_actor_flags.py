# -*- coding: utf-8 -*-
"""Переносит плюсы/минусы из столбца «В игре» в actors.json.

Запуск:  py scripts/sync_actor_flags.py
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_actors as B


def main() -> None:
    path = B.ROOT / "actors.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    actors = data.get("actors", [])
    marks = B.read_flag_marks()
    if not marks:
        print("Столбец «В игре» не найден или пуст — actors.json не изменён.")
        return

    fallback = {a["id"]: a.get("in_game") for a in actors if a.get("id")}
    B.apply_flags(actors, marks, fallback)
    path.write_text(
        json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    plus = sum(1 for a in actors if a.get("in_game") is True)
    minus = sum(1 for a in actors if a.get("in_game") is False)
    empty = sum(1 for a in actors if a.get("in_game") is None)
    print(f"Синхронизировано: +{plus}, −{minus}, пусто {empty}")

    missing = [a["id"] for a in actors if a["id"] not in marks]
    if missing:
        print("Нет в Excel: " + ", ".join(missing))


if __name__ == "__main__":
    main()

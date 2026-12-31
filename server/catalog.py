"""Game catalogs (actors / films) for the authoritative server.

The server reuses the same actors.json / films.json as the Godot client.
Only data needed by the rules is kept in memory: the actor pool (in-game
actors with an existing photo) and the list of active film ids.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Optional

PROJECT_ROOT = Path(__file__).resolve().parent.parent


class Catalog:
    def __init__(self, actors: list, active_film_ids: list):
        self.actor_pool: list[dict] = [dict(actor) for actor in actors]
        self.actor_ids = {
            str(actor.get("id")) for actor in self.actor_pool if actor.get("id")
        }
        self.active_film_ids: list[str] = [str(film_id) for film_id in active_film_ids]
        self.film_id_set = set(self.active_film_ids)
        self.films_by_id: dict[str, dict] = {}

    @classmethod
    def load(cls, root: Optional[Path] = None) -> "Catalog":
        root = Path(root) if root is not None else PROJECT_ROOT
        actors_path = root / "actors.json"
        films_path = root / "films.json"
        with open(actors_path, "r", encoding="utf-8") as handle:
            actors_data = json.load(handle)
        with open(films_path, "r", encoding="utf-8") as handle:
            films_data = json.load(handle)

        photos_dir = root / "photos"
        can_check_photos = photos_dir.is_dir()
        pool: list[dict] = []
        for actor in actors_data.get("actors", []):
            if not isinstance(actor, dict):
                continue
            if actor.get("in_game") is not True:
                continue
            photo = actor.get("photo")
            if not isinstance(photo, str) or not photo:
                continue
            if can_check_photos and not (root / photo).is_file():
                continue
            pool.append(actor)

        active_film_ids: list[str] = []
        films_by_id: dict[str, dict] = {}
        for film in films_data.get("films", []):
            if not isinstance(film, dict):
                continue
            film_id = str(film.get("id", ""))
            if not film_id:
                continue
            if film.get("in_game") is True:
                active_film_ids.append(film_id)
                films_by_id[film_id] = film
        catalog = cls(pool, active_film_ids)
        catalog.films_by_id = films_by_id
        return catalog

    @classmethod
    def from_files(cls, actors_path, films_path, check_photo=None) -> "Catalog":
        """Load from explicit files (used by tests)."""
        with open(actors_path, "r", encoding="utf-8") as handle:
            actors_data = json.load(handle)
        with open(films_path, "r", encoding="utf-8") as handle:
            films_data = json.load(handle)
        pool = []
        for actor in actors_data.get("actors", []):
            if not isinstance(actor, dict) or actor.get("in_game") is not True:
                continue
            photo = actor.get("photo")
            if not isinstance(photo, str) or not photo:
                continue
            if check_photo is not None and not check_photo(actor):
                continue
            pool.append(actor)
        ids = [
            str(film.get("id"))
            for film in films_data.get("films", [])
            if isinstance(film, dict) and film.get("in_game") is True and film.get("id")
        ]
        return cls(pool, ids)

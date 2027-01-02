"""Authoritative game rules for the My Movie web backend.

This is a direct port of the GDScript state layer used by the desktop build
(scripts/game_state.gd, match_clock.gd, voting_state.gd and
film_selection_state.gd). The session document produced here has the same
shape as ``session.json`` on desktop, so the Godot client renders remote
snapshots with its existing code.

Every room owns the whole state of one game. All mutations go through the
methods below and are driven either by validated player commands or by the
server-side tick loop (``Room.tick``), which performs the automatic actions
that desktop clients used to do locally (draft timeouts, film auto-fill,
vote publishing, round transitions, ...).
"""
from __future__ import annotations

import copy
import json
import math
import random
import secrets
from typing import Any, Callable, Optional

from .catalog import Catalog

CODE_LENGTH = 4
CODE_CHARS = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
PARTICIPANT_ID_LENGTH = 12
MAX_PLAYERS = 16
MAX_GUESTS = 16
MATCH_ROUNDS = 3
ROUND_CONFIGS = {
    1: {"deck_size": 7, "manual_picks": 7, "random_picks": 0, "films": 2, "points": 1000},
    2: {"deck_size": 7, "manual_picks": 7, "random_picks": 0, "films": 2, "points": 2000},
    3: {"deck_size": 4, "manual_picks": 2, "random_picks": 2, "films": 1, "points": 3000},
}
ROUND_TRANSITION_DELAY = 5.0
ROUND_RUNTIME_KEYS = [
    "film_rounds",
    "films_assigned_at",
    "film_rules_pause",
    "draft_state",
    "film_progress",
    "voting",
    "film_choice",
]
AVATARS = ["avatar%d.png" % index for index in range(1, 32)]

ROLE_HOST = "host"
ROLE_PLAYER = "player"
ROLE_GUEST = "guest"
ROLE_PLAYER_ROLES = (ROLE_HOST, ROLE_PLAYER)
ROLE_ALL = (ROLE_HOST, ROLE_PLAYER, ROLE_GUEST)

LANGUAGE_RU = "ru"
LANGUAGE_EN = "en"

DRAFT_SECONDS = 15.0
GAME_SECONDS = 60.0
RULES_PAUSE = 5.0
FEMALE_ONLY_STEP = 6
CHOICE_COUNT = 3
SLOT_COUNT = 3

VOTE_SECONDS = 15.0
RESULTS_SECONDS = 4.0

TURN_SECONDS = 15.0
CHOICE_MARGIN = 2

VOTING_PHASE_VOTING = "voting"
VOTING_PHASE_RESULTS = "results"
VOTING_PHASE_FINISHED = "finished"
PHASE_CHOOSING = "choosing"
PHASE_FINISHED = "finished"


# ---------------------------------------------------------------------------
# Small helpers (mirror GDScript coercions)
# ---------------------------------------------------------------------------

def normalize_code(code: Any) -> str:
    return str(code or "").strip().upper()


def is_valid_code(code: str) -> bool:
    return len(code) == CODE_LENGTH and all(ch in CODE_CHARS for ch in code)


def normalize_language(value: Any) -> str:
    return LANGUAGE_EN if str(value or "").strip().lower() == LANGUAGE_EN else LANGUAGE_RU


def as_dict(value: Any) -> dict:
    return value if isinstance(value, dict) else {}


def as_list(value: Any) -> list:
    return value if isinstance(value, list) else []


def as_int(value: Any, default: int = 0) -> int:
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, (int, float)):
        return int(value)
    try:
        return int(str(value).strip())
    except (TypeError, ValueError):
        return default


def as_float(value: Any, default: float = 0.0) -> float:
    if isinstance(value, bool):
        return float(value)
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(str(value).strip())
    except (TypeError, ValueError):
        return default


def string_array(value: Any) -> list[str]:
    """GDScript _string_array: keep non-null, non-empty values as strings."""
    result: list[str] = []
    if not isinstance(value, list):
        return result
    for item in value:
        if item is None:
            continue
        text = str(item)
        if text:
            result.append(text)
    return result


def clamp(value: int, low: int, high: int) -> int:
    return max(low, min(high, value))


def round_config(round_number: int) -> dict:
    resolved = clamp(round_number, 1, MATCH_ROUNDS)
    return ROUND_CONFIGS[resolved]


def round_film_count(round_number: int) -> int:
    return int(round_config(round_number)["films"])


def round_points(round_number: int) -> int:
    return int(round_config(round_number)["points"])


def round_deck_size(round_number: int) -> int:
    return int(round_config(round_number)["deck_size"])


def round_manual_picks(round_number: int) -> int:
    return int(round_config(round_number)["manual_picks"])


def round_random_picks(round_number: int) -> int:
    return int(round_config(round_number)["random_picks"])


def current_round_from(data: dict) -> int:
    if not data:
        return 1
    return clamp(as_int(data.get("current_round", 1), 1), 1, MATCH_ROUNDS)


# ---------------------------------------------------------------------------
# Room
# ---------------------------------------------------------------------------

class Room:
    def __init__(
        self,
        code: str,
        owner_name: str,
        language: str,
        now: float,
        catalog: Catalog,
        rng: Optional[random.Random] = None,
    ):
        self.code = normalize_code(code)
        self.catalog = catalog
        self.rng = rng or random.Random()
        self.rev = 0
        self.created_at = now
        self.last_activity = now
        owner_name = owner_name.strip()
        owner_language = normalize_language(language)
        owner_id = self._generate_participant_id()
        self.data: dict = {
            "code": self.code,
            "owner_name": owner_name,
            "language": owner_language,
            "created_at": now,
            "started": False,
            "participants": [
                {
                    "id": owner_id,
                    "name": owner_name,
                    "role": ROLE_HOST,
                    "avatar": self._random_avatar(),
                    "drafted": False,
                    "films_done": 0,
                }
            ],
        }
        # Sidecar stores (desktop keeps them in separate files next to session.json).
        # lineups: (round_number, player_id) -> {"round", "film", "player", "actors"}
        self.lineups: dict[tuple[int, str], dict] = {}
        # votes: voting item index -> {voter_id: 0 | 1}
        self.votes: dict[int, dict[str, int]] = {}
        # Secret participant tokens (never sent to other clients).
        self.tokens: dict[str, str] = {}
        self.tokens_by_participant: dict[str, str] = {}
        # Participants whose last socket disconnected. The draft uses this to
        # finish their remaining picks at the next deadline instead of making
        # everyone wait through every single step.
        self._offline_participants: set[str] = set()

    def set_participant_online(self, participant_id: str, online: bool) -> None:
        if not participant_id:
            return
        if online:
            self._offline_participants.discard(participant_id)
        else:
            self._offline_participants.add(participant_id)

    def _is_participant_offline(self, participant_id: str) -> bool:
        return participant_id in self._offline_participants

    # -- identity / token ---------------------------------------------------

    def _generate_code_part(self, length: int) -> str:
        return "".join(self.rng.choice(CODE_CHARS) for _ in range(length))

    def _generate_participant_id(self) -> str:
        return self._generate_code_part(PARTICIPANT_ID_LENGTH)

    def issue_token(self, participant_id: str) -> str:
        token = secrets.token_urlsafe(24)
        old = self.tokens_by_participant.get(participant_id)
        if old:
            self.tokens.pop(old, None)
        self.tokens[token] = participant_id
        self.tokens_by_participant[participant_id] = token
        return token

    def participant_by_token(self, token: str) -> Optional[str]:
        participant_id = self.tokens.get(str(token or ""))
        if participant_id and self._find_participant(self.data, participant_id):
            return participant_id
        return None

    def get_token(self, participant_id: str) -> Optional[str]:
        return self.tokens_by_participant.get(participant_id)

    # -- basic queries ------------------------------------------------------

    def _find_participant(self, data: dict, participant_id: str) -> dict:
        if not participant_id:
            return {}
        for item in as_list(data.get("participants")):
            if isinstance(item, dict) and str(item.get("id", "")) == participant_id:
                return item
        return {}

    def _participant(self, participant_id: str) -> dict:
        return self._find_participant(self.data, participant_id)

    def role_of(self, participant_id: str) -> str:
        participant = self._participant(participant_id)
        return str(participant.get("role", "")) if participant else ""

    def is_player_role(self, participant_id: str) -> bool:
        return self.role_of(participant_id) in ROLE_PLAYER_ROLES

    def _current_round(self) -> int:
        return current_round_from(self.data)

    def players_count(self) -> int:
        data = self.data
        count = 0
        has_host = False
        for item in as_list(data.get("participants")):
            if not isinstance(item, dict):
                continue
            role = str(item.get("role", ""))
            if role == ROLE_HOST:
                has_host = True
                count += 1
            elif role == ROLE_PLAYER:
                count += 1
        if not has_host and str(data.get("owner_name", "")).strip():
            count += 1
        return count

    def guests_count(self) -> int:
        count = 0
        for item in as_list(self.data.get("participants")):
            if isinstance(item, dict) and str(item.get("role", "")) == ROLE_GUEST:
                count += 1
        return count

    def participants_sanitized(self, data: Optional[dict] = None) -> list[dict]:
        """Mirror of GameState.get_participants() (id/name/role/drafted/films_done)."""
        data = data if data is not None else self.data
        result: list[dict] = []
        used_avatars: dict[str, bool] = {}
        for item in as_list(data.get("participants")):
            if not isinstance(item, dict):
                continue
            name = str(item.get("name", "")).strip()
            role = str(item.get("role", ""))
            if not name or role not in ROLE_ALL:
                continue
            avatar = ""
            if role != ROLE_GUEST:
                avatar = str(item.get("avatar", ""))
                if not avatar or used_avatars.get(avatar):
                    avatar = self._fallback_avatar(name, used_avatars)
                used_avatars[avatar] = True
            result.append(
                {
                    "id": str(item.get("id", "")),
                    "name": name,
                    "role": role,
                    "avatar": avatar,
                    "drafted": item.get("drafted") is True,
                    "films_done": as_int(item.get("films_done", 0)),
                }
            )
        if not result:
            owner_name = str(data.get("owner_name", "")).strip()
            if owner_name:
                result.append(
                    {
                        "id": "",
                        "name": owner_name,
                        "role": ROLE_HOST,
                        "avatar": self._fallback_avatar(owner_name),
                        "drafted": False,
                        "films_done": 0,
                    }
                )
        return result

    def my_votes(self, participant_id: str) -> dict[str, int]:
        result: dict[str, int] = {}
        for index, votes in self.votes.items():
            if participant_id in votes:
                result[str(index)] = int(votes[participant_id])
        return result

    # -- avatars ------------------------------------------------------------

    def _random_avatar(self) -> str:
        return self.rng.choice(AVATARS)

    def _used_player_avatars(self, participants: list) -> dict[str, bool]:
        used: dict[str, bool] = {}
        for item in participants:
            if not isinstance(item, dict):
                continue
            if str(item.get("role", "")) == ROLE_GUEST:
                continue
            avatar = str(item.get("avatar", ""))
            if avatar:
                used[avatar] = True
        return used

    def _pick_unique_avatar(self, used: dict[str, bool]) -> str:
        available = [avatar for avatar in AVATARS if avatar not in used]
        if not available:
            return self._random_avatar()
        return self.rng.choice(available)

    def _fallback_avatar(self, key: str, used: Optional[dict[str, bool]] = None) -> str:
        used = used or {}
        total = len(AVATARS)
        # Godot's String.hash is djb2-like; only used for unnamed legacy data.
        hash_value = 5381
        for ch in key:
            hash_value = ((hash_value * 33) + ord(ch)) & 0xFFFFFFFF
        start = hash_value % total
        for offset in range(total):
            avatar = AVATARS[(start + offset) % total]
            if not used.get(avatar):
                return avatar
        return AVATARS[start]

    # -- joining / leaving --------------------------------------------------

    def join(self, name: str, role: str, now: float) -> Optional[str]:
        """Add a participant. Returns the new participant id or None."""
        name = str(name or "").strip()
        if not name:
            return None
        if role not in (ROLE_PLAYER, ROLE_GUEST):
            return None
        if role == ROLE_PLAYER:
            if self.data.get("started") is True:
                return None
            if self.players_count() >= MAX_PLAYERS:
                return None
        elif self.guests_count() >= MAX_GUESTS:
            return None

        participant_id = self._generate_participant_id()
        while self._find_participant(self.data, participant_id):
            participant_id = self._generate_participant_id()
        participants = as_list(self.data.get("participants"))
        if not isinstance(self.data.get("participants"), list):
            participants = []
        avatar = ""
        if role != ROLE_GUEST:
            avatar = self._pick_unique_avatar(self._used_player_avatars(participants))
        participants.append(
            {
                "id": participant_id,
                "name": name,
                "role": role,
                "avatar": avatar,
                "drafted": False,
                "films_done": 0,
            }
        )
        self.data["participants"] = participants
        self.last_activity = now
        return participant_id

    def is_full(self, role: str) -> bool:
        if role == ROLE_GUEST:
            return self.guests_count() >= MAX_GUESTS
        return self.players_count() >= MAX_PLAYERS

    # ------------------------------------------------------------------
    # GameState port
    # ------------------------------------------------------------------

    def mark_rules_shown(self, participant_id: str, stage: str, now: float) -> bool:
        if not participant_id or not stage or not self._participant(participant_id):
            return False
        shown = as_dict(self.data.get("rules_shown"))
        if not isinstance(self.data.get("rules_shown"), dict):
            self.data["rules_shown"] = shown
        player_shown = shown.get(participant_id)
        if not isinstance(player_shown, dict):
            player_shown = {}
        if player_shown.get(stage) is True:
            return True
        player_shown[stage] = True
        shown[participant_id] = player_shown
        self.data["rules_shown"] = shown
        return True

    def start_game(self, actor_pid: str, now: float) -> bool:
        if self.role_of(actor_pid) != ROLE_HOST:
            return False
        data = self.data
        participants = data.get("participants")
        if not isinstance(participants, list):
            return False
        players_count = sum(
            1
            for item in participants
            if isinstance(item, dict)
            and str(item.get("role", "")) in ROLE_PLAYER_ROLES
        )
        if players_count < 2:
            return False
        if players_count % 2 == 1:
            if not self._demote_last_player(participants):
                return False
            data["participants"] = participants
        data["started"] = True
        data["started_at"] = now
        data.pop("current_round", None)
        data.pop("round_history", None)
        for key in ROUND_RUNTIME_KEYS:
            data.pop(key, None)
        self._clear_sidecars()
        self._ensure_draft_states(now)
        return True

    def _demote_last_player(self, participants: list) -> bool:
        for index in range(len(participants) - 1, -1, -1):
            item = participants[index]
            if not isinstance(item, dict):
                continue
            if str(item.get("role", "")) != ROLE_PLAYER:
                continue
            item["role"] = ROLE_GUEST
            item["avatar"] = ""
            item["drafted"] = False
            item["films_done"] = 0
            item.pop("deck", None)
            return True
        return False

    def _collect_drafted_players(self) -> list[str]:
        players: list[str] = []
        for participant in self.participants_sanitized():
            if str(participant.get("role", "")) not in ROLE_PLAYER_ROLES:
                continue
            if participant.get("drafted") is not True:
                return []
            participant_id = str(participant.get("id", ""))
            if not participant_id:
                return []
            players.append(participant_id)
        return players

    def _has_film_rounds(self, data: Optional[dict] = None) -> bool:
        data = data if data is not None else self.data
        rounds = data.get("film_rounds")
        if not isinstance(rounds, list):
            return False
        return len(rounds) >= round_film_count(current_round_from(data))

    def create_film_rounds(self, now: float) -> bool:
        data = self.data
        current_round = current_round_from(data)
        if current_round == 2:
            return False
        expected_rounds = round_film_count(current_round)
        existing = data.get("film_rounds")
        if isinstance(existing, list) and len(existing) >= expected_rounds:
            return True
        players = self._collect_drafted_players()
        if len(players) < 2 or len(players) % 2 != 0:
            return False
        film_ids = list(self.catalog.active_film_ids)
        if not film_ids:
            return False
        self.rng.shuffle(players)
        if current_round >= 3:
            data["film_rounds"] = self._build_round_three_film_rounds(data, players, film_ids)
        else:
            data["film_rounds"] = self._build_film_rounds(players, film_ids)
        data["films_assigned_at"] = now
        data["film_rules_pause"] = RULES_PAUSE
        return True

    def create_film_rounds_from_choice(self, now: float) -> bool:
        data = self.data
        if current_round_from(data) != 2:
            return False
        existing = data.get("film_rounds")
        if isinstance(existing, list) and len(existing) >= 2:
            return True
        choice_value = data.get("film_choice")
        if not isinstance(choice_value, dict):
            return False
        choice = choice_value
        if str(choice.get("phase", "")) != PHASE_FINISHED:
            return False
        remaining = choice.get("remaining")
        if not isinstance(remaining, list) or len(remaining) != 2:
            return False
        first_film = str(remaining[0] or "")
        second_film = str(remaining[1] or "")
        if not first_film or not second_film or first_film == second_film:
            return False
        players = self._collect_drafted_players()
        if len(players) < 2 or len(players) % 2 != 0:
            return False
        self.rng.shuffle(players)
        pairings = self._build_pairings(players)
        if len(pairings) < 2:
            return False
        chosen_films = [first_film, second_film]
        rounds: list[dict] = []
        for round_index in range(2):
            pairs_value = pairings[round_index]
            if not isinstance(pairs_value, list):
                return False
            pairs_data: list[dict] = []
            for pair_value in pairs_value:
                if not isinstance(pair_value, list):
                    continue
                pairs_data.append(
                    {
                        "players": [str(p) for p in pair_value],
                        "film": str(chosen_films[round_index]),
                    }
                )
            if not pairs_data:
                return False
            rounds.append({"pairs": pairs_data})
        data["film_rounds"] = rounds
        data["films_assigned_at"] = now
        data["film_rules_pause"] = RULES_PAUSE
        return True

    def _collect_player_history_films(self, data: dict, player_id: str) -> dict[str, bool]:
        banned: dict[str, bool] = {}
        if not player_id:
            return banned
        history = data.get("round_history")
        if not isinstance(history, dict):
            return banned
        for entry in history.values():
            if not isinstance(entry, dict):
                continue
            rounds = entry.get("film_rounds")
            if not isinstance(rounds, list):
                continue
            for round_data in rounds:
                if not isinstance(round_data, dict):
                    continue
                pairs = round_data.get("pairs")
                if not isinstance(pairs, list):
                    continue
                for pair in pairs:
                    if not isinstance(pair, dict):
                        continue
                    pair_players = pair.get("players")
                    if not isinstance(pair_players, list) or player_id not in pair_players:
                        continue
                    film_id = str(pair.get("film", ""))
                    if film_id:
                        banned[film_id] = True
        return banned

    def _build_round_three_film_rounds(
        self, data: dict, players: list[str], film_ids: list[str]
    ) -> list[dict]:
        pairs_data: list[dict] = []
        used_films: dict[str, bool] = {}
        index = 0
        while index + 1 < len(players):
            pair_players = [players[index], players[index + 1]]
            banned: dict[str, bool] = {}
            for player_id in pair_players:
                banned.update(self._collect_player_history_films(data, player_id))
            candidates = [
                film_id for film_id in film_ids if film_id not in banned and film_id not in used_films
            ]
            if not candidates:
                candidates = [film_id for film_id in film_ids if film_id not in banned]
            if not candidates:
                candidates = [film_id for film_id in film_ids if film_id not in used_films]
            if not candidates:
                candidates = list(film_ids)
            if not candidates:
                index += 2
                continue
            chosen = self.rng.choice(candidates)
            used_films[chosen] = True
            pairs_data.append({"players": pair_players, "film": chosen})
            index += 2
        if not pairs_data:
            return []
        return [{"pairs": pairs_data}]

    def _build_film_rounds(self, players: list[str], film_ids: list[str]) -> list[dict]:
        pairings = self._build_pairings(players)
        rounds: list[dict] = []
        player_films: dict[str, str] = {}
        for round_index in range(len(pairings)):
            pairs_data: list[dict] = []
            used_films: dict[str, bool] = {}
            pairs = pairings[round_index]
            for pair_players in pairs:
                film_id = self._choose_film(
                    film_ids, pair_players, player_films, used_films, round_index
                )
                pairs_data.append(
                    {"players": [str(p) for p in pair_players], "film": film_id}
                )
                used_films[film_id] = True
                for player_id in pair_players:
                    player_films[str(player_id)] = film_id
            rounds.append({"pairs": pairs_data})
        return rounds

    def _build_pairings(self, players: list[str]) -> list[list[list[str]]]:
        rounds: list[list[list[str]]] = []
        count = len(players)
        if count == 0:
            return rounds
        if count == 1:
            rounds.append([[players[0]]])
            rounds.append([[players[0]]])
            return rounds
        if count == 2:
            rounds.append([[players[0], players[1]]])
            rounds.append([[players[0], players[1]]])
            return rounds
        arrangement: list[str] = list(players)
        if count % 2 == 1:
            arrangement.append("__bye__")
        for _round_index in range(2):
            round_pairs: list[list[str]] = []
            pair_count = len(arrangement) // 2
            for i in range(pair_count):
                first = arrangement[i]
                second = arrangement[len(arrangement) - 1 - i]
                pair: list[str] = []
                if str(first) != "__bye__":
                    pair.append(str(first))
                if str(second) != "__bye__":
                    pair.append(str(second))
                round_pairs.append(pair)
            rounds.append(round_pairs)
            arrangement = self._rotate_arrangement(arrangement)
        return rounds

    def _rotate_arrangement(self, arrangement: list) -> list:
        rotated = [arrangement[0], arrangement[-1]]
        rotated.extend(arrangement[1:-1])
        return rotated

    def _choose_film(
        self,
        film_ids: list[str],
        pair_players: list,
        player_films: dict[str, str],
        used_films: dict[str, bool],
        round_index: int,
    ) -> str:
        banned: dict[str, bool] = {}
        if round_index > 0:
            for player_id in pair_players:
                key = str(player_id)
                if key in player_films:
                    banned[player_films[key]] = True
        candidates = [
            film_id for film_id in film_ids if film_id not in banned and film_id not in used_films
        ]
        if not candidates:
            candidates = [film_id for film_id in film_ids if film_id not in banned]
        if not candidates:
            candidates = list(film_ids)
        return self.rng.choice(candidates)

    def get_round_player_deck(self, round_number: int, player_id: str) -> list[str]:
        if round_number < 1 or not player_id:
            return []
        data = self.data
        if round_number == current_round_from(data):
            participants_value: Any = data.get("participants", [])
        else:
            history = data.get("round_history")
            if not isinstance(history, dict):
                return []
            entry = history.get(str(round_number))
            if not isinstance(entry, dict):
                return []
            participants_value = entry.get("participants", [])
        for item in as_list(participants_value):
            if not isinstance(item, dict):
                continue
            if str(item.get("id", "")) != player_id:
                continue
            return string_array(item.get("deck", []))
        return []

    def start_next_round(self, now: float) -> bool:
        data = self.data
        if data.get("started") is not True:
            return False
        current_round = current_round_from(data)
        if current_round >= MATCH_ROUNDS:
            return False
        voting = data.get("voting")
        if not isinstance(voting, dict) or str(voting.get("phase", "")) != VOTING_PHASE_FINISHED:
            return False
        archive: dict[str, Any] = {}
        for key in ROUND_RUNTIME_KEYS:
            if key not in data:
                continue
            value = data[key]
            if isinstance(value, (dict, list)):
                archive[key] = copy.deepcopy(value)
            else:
                archive[key] = value
        participants_value = data.get("participants", [])
        if isinstance(participants_value, list):
            archive["participants"] = copy.deepcopy(participants_value)
        archive["finished_at"] = now
        history = data.get("round_history")
        history = history if isinstance(history, dict) else {}
        history[str(current_round)] = archive
        data["round_history"] = history
        data["current_round"] = current_round + 1
        for key in ROUND_RUNTIME_KEYS:
            data.pop(key, None)
        if isinstance(participants_value, list):
            for item in participants_value:
                if not isinstance(item, dict):
                    continue
                item["drafted"] = False
                item["films_done"] = 0
                item.pop("deck", None)
            data["participants"] = participants_value
        self._clear_sidecars()
        self._ensure_draft_states(now)
        return True

    def get_film_rounds(self) -> list:
        rounds = self.data.get("film_rounds", [])
        return copy.deepcopy(rounds) if isinstance(rounds, list) else []

    def all_players_finished_films(self) -> bool:
        required = round_film_count(self._current_round())
        players_count = 0
        for participant in self.participants_sanitized():
            if str(participant.get("role", "")) not in ROLE_PLAYER_ROLES:
                continue
            players_count += 1
            if int(participant.get("films_done", 0)) < required:
                return False
        return players_count > 0

    def _film_rounds(self, data: dict) -> list:
        value = data.get("film_rounds", [])
        return value if isinstance(value, list) else []

    def _draft_states(self, data: dict) -> dict:
        value = data.get("draft_state")
        return value if isinstance(value, dict) else {}

    def _film_progress(self, data: dict) -> dict:
        value = data.get("film_progress")
        return value if isinstance(value, dict) else {}

    # -- sidecars: lineups --------------------------------------------------

    def get_lineup(self, round_number: int, player_id: str) -> list[str]:
        result: list[str] = []
        if not player_id:
            return result
        max_films = round_film_count(self._current_round())
        if round_number < 1 or round_number > max_films:
            return result
        entry = self.lineups.get((round_number, player_id))
        if not entry:
            return result
        for value in as_list(entry.get("actors", [])):
            actor_id = str(value)
            if actor_id:
                result.append(actor_id)
        return result

    def _write_lineup(
        self, round_number: int, player_id: str, film_id: str, actor_ids: list[str]
    ) -> bool:
        if len(actor_ids) != SLOT_COUNT:
            return False
        self.lineups[(round_number, player_id)] = {
            "round": round_number,
            "film": film_id,
            "player": player_id,
            "actors": list(actor_ids),
        }
        return True

    def _clear_sidecars(self) -> None:
        self.lineups.clear()
        self.votes.clear()

    # ------------------------------------------------------------------
    # MatchClock port (drafts, film clock, auto-fill, auto-actions)
    # ------------------------------------------------------------------

    def _actor_pool(self) -> list[dict]:
        return self.catalog.actor_pool

    def _pool_ids(self) -> list[str]:
        return [str(actor.get("id", "")) for actor in self._actor_pool() if actor.get("id")]

    def _can_draft(self, participant_id: str) -> bool:
        return bool(participant_id) and self.is_player_role(participant_id)

    def _ensure_draft_states(self, now: float) -> bool:
        """Create server-owned draft states for every player.

        Called when a game or a new round starts so no player's client has to
        send a command before the shared draft clock starts. Existing states
        are never touched, keeping the initial deadline identical for everyone.
        """
        data = self.data
        if data.get("started") is not True:
            return False
        if len(self._actor_pool()) < round_deck_size(self._current_round()):
            return False
        states = self._draft_states(data)
        deadline = now + RULES_PAUSE + DRAFT_SECONDS
        created = False
        for item in as_list(data.get("participants")):
            if not isinstance(item, dict):
                continue
            role = str(item.get("role", ""))
            if role not in ROLE_PLAYER_ROLES:
                continue
            participant_id = str(item.get("id", ""))
            if not participant_id:
                continue
            stored = states.get(participant_id)
            if isinstance(stored, dict) and stored:
                continue
            states[participant_id] = {
                "deck": [],
                "choices": self._make_choices([], participant_id),
                "deadline": deadline,
                "done": False,
                "acted": False,
            }
            created = True
        if created:
            data["draft_state"] = states
        return created

    def begin_draft(self, participant_id: str, now: float) -> bool:
        # Kept for compatibility with older clients. The draft state (and its
        # deadline) is already created by start_game / start_next_round.
        if not self._can_draft(participant_id):
            return False
        data = self.data
        if data.get("started") is not True:
            return False
        states = self._draft_states(data)
        stored = states.get(participant_id)
        if not (isinstance(stored, dict) and stored):
            self._ensure_draft_states(now)
            states = self._draft_states(data)
            stored = states.get(participant_id)
        return isinstance(stored, dict) and bool(stored)

    def pick_draft_actor(self, participant_id: str, actor_id: str, now: float) -> bool:
        if not self._can_draft(participant_id) or not actor_id:
            return False
        data = self.data
        if data.get("started") is not True:
            return False
        states = self._draft_states(data)
        stored = states.get(participant_id)
        if not isinstance(stored, dict) or not stored:
            return False
        state = stored
        if state.get("done") is True:
            return False
        deadline = as_float(state.get("deadline", 0.0))
        if deadline > 0.0 and now >= deadline:
            return False
        choices = string_array(state.get("choices", []))
        if actor_id not in choices:
            return False
        self._pick_into_state(data, participant_id, state, actor_id, now)
        state["acted"] = True
        states[participant_id] = state
        data["draft_state"] = states
        return True

    def _pick_into_state(
        self, data: dict, player_id: str, state: dict, actor_id: str, now: float
    ) -> None:
        round_number = current_round_from(data)
        deck_size = round_deck_size(round_number)
        manual_picks = round_manual_picks(round_number)
        random_picks = round_random_picks(round_number)
        deck = string_array(state.get("deck", []))
        if len(deck) >= deck_size:
            state["done"] = True
            state["choices"] = []
            state["deadline"] = 0.0
            state["deck"] = deck
            self._mark_drafted(data, player_id, deck)
            return
        if actor_id and len(deck) < manual_picks and actor_id not in deck:
            deck.append(actor_id)
        if len(deck) >= manual_picks and random_picks > 0:
            missing = min(random_picks, deck_size - len(deck))
            if missing > 0:
                deck.extend(
                    self._pick_random_actors(deck, player_id, missing, round_number)
                )
        state["deck"] = deck
        if len(deck) >= deck_size:
            state["done"] = True
            state["choices"] = []
            state["deadline"] = 0.0
            self._mark_drafted(data, player_id, deck)
            return
        state["done"] = False
        state["choices"] = self._make_choices(deck, player_id)
        state["deadline"] = now + DRAFT_SECONDS

    def _mark_drafted(self, data: dict, player_id: str, deck: list[str]) -> None:
        participants = data.get("participants")
        if not isinstance(participants, list):
            return
        for item in participants:
            if not isinstance(item, dict):
                continue
            if str(item.get("id", "")) != player_id:
                continue
            item["drafted"] = True
            item["deck"] = list(deck)
            return

    def _make_choices(self, deck: list, player_id: str = "") -> list[str]:
        result: list[str] = []
        round_number = self._current_round()
        manual_picks = round_manual_picks(round_number)
        excluded: dict[str, bool] = {str(actor_id): True for actor_id in deck}
        if player_id:
            for actor_id in self._excluded_for_player(player_id, round_number):
                excluded[actor_id] = True
        available = [
            actor
            for actor in self._actor_pool()
            if str(actor.get("id", "")) and not excluded.get(str(actor.get("id", "")))
        ]
        if manual_picks >= FEMALE_ONLY_STEP and len(deck) == FEMALE_ONLY_STEP - 1:
            female_available = [
                actor for actor in available if str(actor.get("gender", "")) == "female"
            ]
            if female_available:
                available = female_available
        if not available:
            return result
        self.rng.shuffle(available)
        for index in range(min(CHOICE_COUNT, len(available))):
            result.append(str(available[index].get("id", "")))
        return result

    def _excluded_for_player(self, player_id: str, round_number: int) -> dict[str, bool]:
        excluded: dict[str, bool] = {}
        if not player_id:
            return excluded
        for previous_round in range(1, round_number):
            for actor_id in self.get_round_player_deck(previous_round, player_id):
                excluded[actor_id] = True
        return excluded

    def _pick_random_actors(
        self, deck: list[str], player_id: str, count: int, round_number: int
    ) -> list[str]:
        result: list[str] = []
        if count <= 0:
            return result
        excluded = self._excluded_for_player(player_id, round_number)
        for actor_id in deck:
            excluded[str(actor_id)] = True
        pool = self._actor_pool()
        candidates: list[str] = []
        fallback: list[str] = []
        for actor in pool:
            actor_id = str(actor.get("id", ""))
            if not actor_id or excluded.get(actor_id):
                continue
            candidates.append(actor_id)
        for actor in pool:
            actor_id = str(actor.get("id", ""))
            if not actor_id or actor_id in deck:
                continue
            if actor_id in candidates:
                continue
            fallback.append(actor_id)
        self.rng.shuffle(candidates)
        self.rng.shuffle(fallback)
        for actor_id in candidates:
            if len(result) >= count:
                break
            result.append(actor_id)
        for actor_id in fallback:
            if len(result) >= count:
                break
            if actor_id not in result:
                result.append(actor_id)
        return result

    def _film_deadline(self, data: dict) -> float:
        assigned_at = as_float(data.get("films_assigned_at", 0.0))
        if assigned_at <= 0.0:
            return 0.0
        return assigned_at + GAME_SECONDS + as_float(data.get("film_rules_pause", 0.0))

    def is_film_time_up(self, now: float) -> bool:
        data = self.data
        if not data or not self._has_film_rounds(data):
            return False
        deadline = self._film_deadline(data)
        if deadline <= 0.0:
            return False
        return now >= deadline

    def film_time_left(self, now: float) -> float:
        data = self.data
        if not data or not self._has_film_rounds(data):
            return 0.0
        deadline = self._film_deadline(data)
        if deadline <= 0.0:
            return 0.0
        return max(deadline - now, 0.0)

    def save_film_progress(
        self, participant_id: str, round_number: int, slot_ids: list, now: float
    ) -> bool:
        if not participant_id or not self._participant(participant_id):
            return False
        if round_number < 1 or round_number > round_film_count(self._current_round()):
            return False
        if not isinstance(slot_ids, list) or len(slot_ids) != SLOT_COUNT:
            return False
        if self.data.get("started") is not True:
            return False
        if self.is_film_time_up(now):
            return False
        clean = ["" if value is None else str(value) for value in slot_ids]
        data = self.data
        progress = self._film_progress(data)
        stored_player = progress.get(participant_id)
        player_progress = stored_player if isinstance(stored_player, dict) else {}
        player_progress[str(round_number)] = clean
        progress[participant_id] = player_progress
        data["film_progress"] = progress
        return True

    def save_film_lineup(
        self, participant_id: str, round_number: int, film_id: str, actor_ids: list, now: float
    ) -> bool:
        if self.role_of(participant_id) == ROLE_GUEST:
            return False
        if not participant_id or not film_id:
            return False
        max_films = round_film_count(self._current_round())
        if round_number < 1 or round_number > max_films:
            return False
        if not isinstance(actor_ids, list) or len(actor_ids) != SLOT_COUNT:
            return False
        clean: list[str] = []
        for actor_id in actor_ids:
            text = "" if actor_id is None else str(actor_id)
            if not text:
                return False
            clean.append(text)
        self.lineups[(round_number, participant_id)] = {
            "round": round_number,
            "film": film_id,
            "player": participant_id,
            "actors": clean,
        }
        return True

    def mark_film_done(self, participant_id: str, round_number: int, now: float) -> bool:
        if self.role_of(participant_id) == ROLE_GUEST or not participant_id:
            return False
        data = self.data
        max_films = round_film_count(current_round_from(data))
        if round_number < 1 or round_number > max_films:
            return False
        participants = data.get("participants")
        if not isinstance(participants, list):
            return False
        found = False
        for item in participants:
            if not isinstance(item, dict):
                continue
            if str(item.get("id", "")) == participant_id:
                current = as_int(item.get("films_done", 0))
                item["films_done"] = max(current, round_number)
                found = True
                break
        if not found:
            return False
        data["participants"] = participants
        return True

    def _fill_slots(
        self, existing: list[str], deck: list[str], fallback: list[str]
    ) -> list[str]:
        result = ["", "", ""]
        used: dict[str, bool] = {}
        for i in range(min(len(existing), SLOT_COUNT)):
            actor_id = existing[i]
            if not actor_id or used.get(actor_id):
                continue
            if actor_id not in deck:
                continue
            result[i] = actor_id
            used[actor_id] = True
        candidates: list[str] = []
        for actor_id in deck:
            if not used.get(actor_id) and actor_id not in candidates:
                candidates.append(actor_id)
        self.rng.shuffle(candidates)
        fallback_candidates: list[str] = []
        for actor_id in fallback:
            if (
                not used.get(actor_id)
                and actor_id not in candidates
                and actor_id not in fallback_candidates
            ):
                fallback_candidates.append(actor_id)
        self.rng.shuffle(fallback_candidates)
        candidates.extend(fallback_candidates)
        candidate_index = 0
        for i in range(SLOT_COUNT):
            if result[i]:
                continue
            while candidate_index < len(candidates):
                candidate = candidates[candidate_index]
                candidate_index += 1
                if used.get(candidate):
                    continue
                result[i] = candidate
                used[candidate] = True
                break
        return result

    def _film_for_player(self, rounds: list, round_number: int, player_id: str) -> str:
        index = round_number - 1
        if index < 0 or index >= len(rounds):
            return ""
        round_value = rounds[index]
        if not isinstance(round_value, dict):
            return ""
        for pair in as_list(round_value.get("pairs")):
            if not isinstance(pair, dict):
                continue
            players = pair.get("players")
            if isinstance(players, list) and player_id in players:
                return str(pair.get("film", ""))
        return ""

    def _deck_for_player(self, participant: dict, states: dict, player_id: str) -> list[str]:
        result = string_array(participant.get("deck", []))
        if result:
            return result
        stored = states.get(player_id)
        if not isinstance(stored, dict):
            return result
        return string_array(stored.get("deck", []))

    def _progress_slots(self, progress: dict, player_id: str, round_number: int) -> list[str]:
        result = ["", "", ""]
        stored_player = progress.get(player_id)
        if not isinstance(stored_player, dict):
            return result
        slots = string_array(stored_player.get(str(round_number), []))
        for i in range(min(len(slots), SLOT_COUNT)):
            result[i] = slots[i]
        return result

    def _complete_draft_state(
        self, data: dict, player_id: str, state: dict, now: float
    ) -> None:
        """Randomly finish every remaining pick of one player."""
        round_number = current_round_from(data)
        deck_size = round_deck_size(round_number)
        manual_picks = round_manual_picks(round_number)
        for _ in range(deck_size + 2):
            if state.get("done") is True:
                break
            deck = string_array(state.get("deck", []))
            if len(deck) >= deck_size:
                state["done"] = True
                state["choices"] = []
                state["deadline"] = 0.0
                state["deck"] = deck
                self._mark_drafted(data, player_id, deck)
                break
            if len(deck) >= manual_picks:
                self._pick_into_state(data, player_id, state, "", now)
                continue
            choices = string_array(state.get("choices", []))
            if not choices:
                choices = self._make_choices(deck, player_id)
                state["choices"] = choices
            if not choices:
                break
            picked = self.rng.choice(choices)
            self._pick_into_state(data, player_id, state, picked, now)

    def _tick_drafts(self, data: dict, now: float) -> bool:
        if self._has_film_rounds(data):
            return False
        round_number = current_round_from(data)
        deck_size = round_deck_size(round_number)
        manual_picks = round_manual_picks(round_number)
        states = self._draft_states(data)
        changed = False
        for key in list(states.keys()):
            stored = states[key]
            if not isinstance(stored, dict):
                continue
            state = stored
            if state.get("done") is True:
                continue
            deadline = as_float(state.get("deadline", 0.0))
            if deadline > 0.0 and now < deadline:
                continue
            player_id = str(key)
            deck = string_array(state.get("deck", []))
            # Variant A: a player who never made a draft pick or whose last
            # socket is gone is finished in one go at the first timeout.
            # Active players keep the normal 15s per step.
            if state.get("acted") is not True or self._is_participant_offline(player_id):
                self._complete_draft_state(data, player_id, state, now)
                states[key] = state
                changed = True
                continue
            choices = string_array(state.get("choices", []))
            if not choices:
                if len(deck) >= deck_size:
                    state["done"] = True
                    state["choices"] = []
                    state["deadline"] = 0.0
                    state["deck"] = deck
                    self._mark_drafted(data, player_id, deck)
                elif len(deck) >= manual_picks:
                    self._pick_into_state(data, player_id, state, "", now)
                else:
                    state["choices"] = self._make_choices(deck, player_id)
                    state["deadline"] = now + DRAFT_SECONDS
                states[key] = state
                changed = True
                continue
            picked = self.rng.choice(choices)
            self._pick_into_state(data, player_id, state, picked, now)
            states[key] = state
            changed = True
        if changed:
            data["draft_state"] = states
        return changed

    def _tick_films(self, data: dict, now: float) -> bool:
        if not self.is_film_time_up(now):
            return False
        rounds = self._film_rounds(data)
        film_count = round_film_count(current_round_from(data))
        if len(rounds) < film_count:
            return False
        participants = data.get("participants")
        if not isinstance(participants, list):
            return False
        states = self._draft_states(data)
        progress = self._film_progress(data)
        pool_ids = self._pool_ids()
        changed = False
        for item in participants:
            if not isinstance(item, dict):
                continue
            role = str(item.get("role", ""))
            if role not in ROLE_PLAYER_ROLES:
                continue
            player_id = str(item.get("id", ""))
            if not player_id:
                continue
            films_done = as_int(item.get("films_done", 0))
            if films_done >= film_count:
                continue
            deck = self._deck_for_player(item, states, player_id)
            if not deck:
                deck = pool_ids
            if not deck:
                continue
            for round_number in range(max(films_done + 1, 1), film_count + 1):
                film_id = self._film_for_player(rounds, round_number, player_id)
                if not film_id:
                    continue
                slots = self._progress_slots(progress, player_id, round_number)
                slots = self._fill_slots(slots, deck, pool_ids)
                if not self._write_lineup(round_number, player_id, film_id, slots):
                    continue
                item["films_done"] = round_number
                changed = True
        if changed:
            data["participants"] = participants
        return changed

    def _ensure_film_rounds(self, now: float) -> bool:
        if self._current_round() == 2:
            return False
        data = self.data
        if data.get("started") is not True or self._has_film_rounds(data):
            return False
        players_count = 0
        for item in as_list(data.get("participants")):
            if not isinstance(item, dict):
                continue
            role = str(item.get("role", ""))
            if role not in ROLE_PLAYER_ROLES:
                continue
            if item.get("drafted") is not True:
                return False
            players_count += 1
        if players_count < 2 or players_count % 2 != 0:
            return False
        return self.create_film_rounds(now)

    def restart_match(self, participant_id: str, now: float) -> bool:
        if not participant_id or not self._participant(participant_id):
            return False
        if self.role_of(participant_id) == ROLE_GUEST:
            return False
        data = self.data
        data["started"] = False
        for key in [
            "started_at",
            "film_rounds",
            "films_assigned_at",
            "voting",
            "draft_state",
            "film_progress",
            "rules_shown",
            "film_rules_pause",
            "current_round",
            "round_history",
            "film_choice",
        ]:
            data.pop(key, None)
        participants = data.get("participants")
        if isinstance(participants, list):
            for item in participants:
                if not isinstance(item, dict):
                    continue
                item["drafted"] = False
                item["films_done"] = 0
                item.pop("deck", None)
            data["participants"] = participants
        self._clear_sidecars()
        return True

    def _match_clock_tick(self, now: float) -> bool:
        data = self.data
        if not data or data.get("started") is not True:
            return False
        changed = False
        if self._tick_drafts(data, now):
            changed = True
        if not self._has_film_rounds(data):
            if self._ensure_film_rounds(now):
                changed = True
        if self._tick_films(data, now):
            changed = True
        return changed

    # ------------------------------------------------------------------
    # VotingState port
    # ------------------------------------------------------------------

    def _voting(self, data: Optional[dict] = None) -> dict:
        data = data if data is not None else self.data
        value = data.get("voting")
        return value if isinstance(value, dict) else {}

    def _get_participants_ids(self) -> list[str]:
        return [
            str(participant.get("id", ""))
            for participant in self.participants_sanitized()
            if str(participant.get("id", ""))
        ]

    def _voting_items(self, voting: dict) -> list:
        return as_list(voting.get("items", []))

    def _voting_item(self, index: int, voting: Optional[dict] = None) -> dict:
        voting = voting if voting is not None else self._voting()
        items = as_list(voting.get("items", []))
        if index < 0 or index >= len(items) or not isinstance(items[index], dict):
            return {}
        return items[index]

    def _voting_authors(self, item: dict) -> dict[str, bool]:
        authors: dict[str, bool] = {}
        for player in as_list(item.get("players", [])):
            authors[str(player)] = True
        return authors

    def get_voting_voter_ids(self, index: int) -> list[str]:
        item = self._voting_item(index)
        if not item:
            return []
        authors = self._voting_authors(item)
        result: list[str] = []
        for participant in self.participants_sanitized():
            key = str(participant.get("id", ""))
            if not key or authors.get(key):
                continue
            result.append(key)
        return result

    def _get_vote(self, index: int, voter_id: str) -> int:
        if not voter_id:
            return -1
        return self.votes.get(index, {}).get(voter_id, -1)

    def has_voted(self, index: int, participant_id: str) -> bool:
        if not participant_id:
            return False
        return participant_id in self.votes.get(index, {})

    def _all_votes_cast(self, index: int) -> bool:
        return all(self._get_vote(index, voter_id) >= 0 for voter_id in self.get_voting_voter_ids(index))

    def _vote_deadline(self, voting: dict) -> float:
        if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
            return 0.0
        deadline = as_float(voting.get("vote_deadline", 0.0))
        if deadline <= 0.0:
            deadline = as_float(voting.get("created_at", 0.0)) + VOTE_SECONDS
        return deadline

    def is_vote_time_up(self, now: float) -> bool:
        voting = self._voting()
        if str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
            return False
        deadline = self._vote_deadline(voting)
        if deadline <= 0.0:
            return True
        return now >= deadline

    def _build_voting_items(self) -> list[dict]:
        items: list[dict] = []
        rounds = self.get_film_rounds()
        match_round = self._current_round()
        for round_index, round_value in enumerate(rounds):
            if not isinstance(round_value, dict):
                continue
            for pair in as_list(round_value.get("pairs")):
                if not isinstance(pair, dict):
                    continue
                film_id = str(pair.get("film", ""))
                players = pair.get("players")
                if not film_id or not isinstance(players, list):
                    continue
                pair_players = [str(player) for player in players]
                entries: list[dict] = []
                for player_id in pair_players:
                    actors = self.get_lineup(round_index + 1, player_id)
                    if len(actors) != 3:
                        continue
                    entries.append({"player": player_id, "actors": actors})
                if len(entries) != 2:
                    continue
                items.append(
                    {
                        "film": film_id,
                        "round": round_index + 1,
                        "match_round": match_round,
                        "players": pair_players,
                        "entries": entries,
                    }
                )
        return items

    def create_voting(self, now: float) -> bool:
        data = self.data
        if not data:
            return False
        existing = data.get("voting")
        if isinstance(existing, dict) and existing:
            return True
        if not self.all_players_finished_films():
            return False
        items = self._build_voting_items()
        phase = VOTING_PHASE_VOTING if items else VOTING_PHASE_FINISHED
        # The first item includes the fixed rules-overlay allowance once.
        deadline = (
            now + RULES_PAUSE + VOTE_SECONDS if phase == VOTING_PHASE_VOTING else 0.0
        )
        data["voting"] = {
            "index": 0,
            "phase": phase,
            "match_round": self._current_round(),
            "items": items,
            "results": {},
            "created_at": now,
            "vote_deadline": deadline,
        }
        return True

    def _can_vote(self, participant_id: str, index: int, choice: int, now: float) -> bool:
        voting = self._voting()
        if (
            not participant_id
            or not self._participant(participant_id)
            or choice not in (0, 1)
            or not voting
            or str(voting.get("phase", "")) != VOTING_PHASE_VOTING
            or as_int(voting.get("index", 0)) != index
            or self.is_vote_time_up(now)
        ):
            return False
        item = self._voting_item(index, voting)
        if not item:
            return False
        return not self._voting_authors(item).get(participant_id, False)

    def save_vote(self, participant_id: str, index: int, choice: int, now: float) -> bool:
        if not self._can_vote(participant_id, index, choice, now):
            return False
        if self.has_voted(index, participant_id):
            return True
        self.votes.setdefault(index, {})[participant_id] = int(choice)
        return True

    def _count_votes(self, index: int) -> dict:
        counts = [0, 0]
        for voter_id in self.get_voting_voter_ids(index):
            choice = self._get_vote(index, voter_id)
            if choice in (0, 1):
                counts[choice] += 1
        winner = -1
        if counts[0] > counts[1]:
            winner = 0
        elif counts[1] > counts[0]:
            winner = 1
        return {"votes": counts, "winner": winner, "voters": counts[0] + counts[1]}

    def publish_voting_results(self, now: float) -> bool:
        data = self.data
        voting = self._voting(data)
        if not voting or str(voting.get("phase", "")) != VOTING_PHASE_VOTING:
            return False
        index = as_int(voting.get("index", 0))
        if not self._all_votes_cast(index) and not self.is_vote_time_up(now):
            return False
        results = voting.get("results")
        results = results if isinstance(results, dict) else {}
        results[str(index)] = self._count_votes(index)
        voting["results"] = results
        voting["phase"] = VOTING_PHASE_RESULTS
        voting["results_at"] = now
        data["voting"] = voting
        return True

    def advance_voting(self, now: float) -> bool:
        data = self.data
        voting = self._voting(data)
        if not voting or str(voting.get("phase", "")) != VOTING_PHASE_RESULTS:
            return False
        items = voting.get("items")
        if not isinstance(items, list):
            return False
        index = as_int(voting.get("index", 0))
        if index + 1 >= len(items):
            voting["phase"] = VOTING_PHASE_FINISHED
            voting["finished_at"] = now
        else:
            voting["index"] = index + 1
            voting["phase"] = VOTING_PHASE_VOTING
            voting["vote_deadline"] = now + VOTE_SECONDS
        data["voting"] = voting
        return True

    def _tick_voting(self, now: float) -> bool:
        data = self.data
        if data.get("started") is not True:
            return False
        voting = self._voting(data)
        if not voting:
            if self._has_film_rounds(data) and self.all_players_finished_films():
                return self.create_voting(now)
            return False
        phase = str(voting.get("phase", ""))
        if phase == VOTING_PHASE_VOTING:
            index = as_int(voting.get("index", 0))
            if self._all_votes_cast(index) or self.is_vote_time_up(now):
                return self.publish_voting_results(now)
            return False
        if phase == VOTING_PHASE_FINISHED:
            if self._current_round() >= MATCH_ROUNDS:
                return False
            finished_at = as_float(voting.get("finished_at", 0.0))
            if finished_at <= 0.0:
                return False
            if now < finished_at + ROUND_TRANSITION_DELAY:
                return False
            return self.start_next_round(now)
        if phase != VOTING_PHASE_RESULTS:
            return False
        results_at = as_float(voting.get("results_at", 0.0))
        if results_at <= 0.0:
            results_at = now
        if now >= results_at + RESULTS_SECONDS:
            return self.advance_voting(now)
        return False

    # ------------------------------------------------------------------
    # FilmSelectionState port (round 2 film choice)
    # ------------------------------------------------------------------

    def _selection(self, data: Optional[dict] = None) -> dict:
        data = data if data is not None else self.data
        value = data.get("film_choice")
        return value if isinstance(value, dict) else {}

    def _are_all_players_drafted(self) -> bool:
        players_count = 0
        for participant in self.participants_sanitized():
            if str(participant.get("role", "")) not in ROLE_PLAYER_ROLES:
                continue
            players_count += 1
            if participant.get("drafted") is not True:
                return False
        return players_count > 0

    def _round1_used_films(self, data: dict) -> dict[str, bool]:
        used: dict[str, bool] = {}
        history = data.get("round_history")
        if not isinstance(history, dict):
            return used
        entry = history.get("1")
        if not isinstance(entry, dict):
            return used
        for round_value in as_list(entry.get("film_rounds")):
            if not isinstance(round_value, dict):
                continue
            for pair in as_list(round_value.get("pairs")):
                if not isinstance(pair, dict):
                    continue
                film_id = str(pair.get("film", ""))
                if film_id:
                    used[film_id] = True
        return used

    def _build_turn_order(self, players: list, points: dict) -> list[str]:
        groups: dict[int, list[str]] = {}
        for player_value in players:
            player_id = str(player_value)
            player_points = as_int(points.get(player_id, 0))
            groups.setdefault(player_points, []).append(player_id)
        order: list[str] = []
        for points_value in sorted(groups.keys()):
            group = groups[points_value]
            self.rng.shuffle(group)
            order.extend(group)
        return order

    def create_selection(self, now: float) -> bool:
        data = self.data
        if not data or data.get("started") is not True:
            return False
        if self._current_round() != 2:
            return False
        existing = data.get("film_choice")
        if isinstance(existing, dict) and existing:
            return True
        if not self._are_all_players_drafted():
            return False
        players: list[str] = []
        for participant in self.participants_sanitized():
            if str(participant.get("role", "")) not in ROLE_PLAYER_ROLES:
                continue
            player_id = str(participant.get("id", ""))
            if player_id:
                players.append(player_id)
        if len(players) < 2:
            return False
        required = len(players) + CHOICE_MARGIN
        film_ids = list(self.catalog.active_film_ids)
        if len(film_ids) < required:
            return False
        used_round1 = self._round1_used_films(data)
        fresh = [film_id for film_id in film_ids if not used_round1.get(film_id)]
        used = [film_id for film_id in film_ids if used_round1.get(film_id)]
        self.rng.shuffle(fresh)
        self.rng.shuffle(used)
        films: list[str] = []
        for film_id in fresh:
            if len(films) >= required:
                break
            films.append(film_id)
        for film_id in used:
            if len(films) >= required:
                break
            films.append(film_id)
        if len(films) < required:
            return False
        self.rng.shuffle(films)
        round1_points = self._player_points_for_round(data, 1)
        order = self._build_turn_order(players, round1_points)
        data["film_choice"] = {
            "round": 2,
            "phase": PHASE_CHOOSING,
            "films": films,
            "remaining": list(films),
            "order": order,
            "turn_index": 0,
            "turn_deadline": now + RULES_PAUSE + TURN_SECONDS,
            "excluded": [],
            "created_at": now,
            "finished_at": 0.0,
        }
        return True

    def _choice_current_player_id(self, choice: Optional[dict] = None) -> str:
        choice = choice if choice is not None else self._selection()
        if not choice or str(choice.get("phase", "")) != PHASE_CHOOSING:
            return ""
        order = string_array(choice.get("order", []))
        turn_index = as_int(choice.get("turn_index", 0))
        if turn_index < 0 or turn_index >= len(order):
            return ""
        return order[turn_index]

    def is_turn_time_up(self, now: float) -> bool:
        choice = self._selection()
        if not choice or str(choice.get("phase", "")) != PHASE_CHOOSING:
            return False
        deadline = as_float(choice.get("turn_deadline", 0.0))
        if deadline <= 0.0:
            return False
        return now >= deadline

    def _apply_exclusion(
        self, data: dict, choice: dict, film_id: str, auto: bool, now: float
    ) -> bool:
        remaining = string_array(choice.get("remaining", []))
        removed = ""
        new_remaining: list[str] = []
        for current_id in remaining:
            if current_id == film_id and not removed:
                removed = current_id
                continue
            new_remaining.append(current_id)
        if not removed:
            return False
        order = string_array(choice.get("order", []))
        turn_index = as_int(choice.get("turn_index", 0))
        player_id = ""
        if 0 <= turn_index < len(order):
            player_id = order[turn_index]
        excluded = choice.get("excluded")
        excluded = excluded if isinstance(excluded, list) else []
        excluded.append({"player": player_id, "film": removed, "auto": auto, "at": now})
        next_turn = turn_index + 1
        choice["remaining"] = new_remaining
        choice["excluded"] = excluded
        choice["turn_index"] = next_turn
        finished = len(new_remaining) <= CHOICE_MARGIN or next_turn >= len(order)
        if finished:
            choice["phase"] = PHASE_FINISHED
            choice["finished_at"] = now
            choice["turn_deadline"] = 0.0
        else:
            choice["turn_deadline"] = now + TURN_SECONDS
        data["film_choice"] = choice
        return finished

    def exclude_film(self, participant_id: str, film_id: str, now: float) -> bool:
        if self.role_of(participant_id) == ROLE_GUEST:
            return False
        if not participant_id or not film_id:
            return False
        data = self.data
        if self._current_round() != 2:
            return False
        choice = self._selection(data)
        if not choice or str(choice.get("phase", "")) != PHASE_CHOOSING:
            return False
        if self._choice_current_player_id(choice) != participant_id:
            return False
        if self.is_turn_time_up(now):
            return False
        if film_id not in string_array(choice.get("remaining", [])):
            return False
        finished = self._apply_exclusion(data, choice, film_id, False, now)
        if finished:
            self.create_film_rounds_from_choice(now)
        events = as_list(choice.get("excluded", []))
        saved = bool(events) and isinstance(events[-1], dict) and str(events[-1].get("film", "")) == film_id
        return finished or saved

    def _exclude_random_host(self, now: float) -> bool:
        data = self.data
        if not self.is_turn_time_up(now):
            return False
        choice = self._selection(data)
        if not choice or str(choice.get("phase", "")) != PHASE_CHOOSING:
            return False
        remaining = string_array(choice.get("remaining", []))
        if not remaining:
            return False
        film_id = self.rng.choice(remaining)
        finished = self._apply_exclusion(data, choice, film_id, True, now)
        if finished:
            self.create_film_rounds_from_choice(now)
        return True

    def _tick_film_selection(self, now: float) -> bool:
        data = self.data
        if data.get("started") is not True:
            return False
        if self._current_round() != 2:
            return False
        if not data:
            return False
        if self._has_film_rounds(data):
            return False
        voting = data.get("voting")
        if isinstance(voting, dict) and voting:
            return False
        choice = data.get("film_choice")
        has_choice = isinstance(choice, dict) and bool(choice)
        if not has_choice:
            if self._are_all_players_drafted():
                return self.create_selection(now)
            return False
        assert isinstance(choice, dict)
        phase = str(choice.get("phase", ""))
        if phase == PHASE_CHOOSING:
            if self.is_turn_time_up(now):
                return self._exclude_random_host(now)
            return False
        if phase == PHASE_FINISHED:
            existing = data.get("film_rounds")
            if isinstance(existing, list) and len(existing) >= 2:
                return False
            return self.create_film_rounds_from_choice(now)
        return False

    # ------------------------------------------------------------------
    # Scoring (pure reads over session data; mirrors VotingState)
    # ------------------------------------------------------------------

    def _points_for_item(self, item: dict, result: dict, fallback_match_round: int = 1) -> list[int]:
        points = [0, 0]
        votes = as_list(result.get("votes", []))
        counts = [0, 0]
        for i in range(min(len(votes), 2)):
            counts[i] = as_int(votes[i], 0)
        total = counts[0] + counts[1]
        entries = as_list(item.get("entries", []))
        match_round = as_int(item.get("match_round", fallback_match_round), fallback_match_round)
        pool = round_points(match_round) or {
            1: 1000, 2: 2000, 3: 3000
        }.get(match_round, 1000)
        for entry_index in range(min(len(entries), 2)):
            entry = entries[entry_index]
            if not isinstance(entry, dict):
                continue
            film_points = int(float(pool) / 2.0)
            if total > 0:
                film_points = int(math.ceil(float(counts[entry_index]) * float(pool) / float(total)))
            points[entry_index] = film_points
        return points

    def _zero_points(self, data: Optional[dict] = None) -> dict[str, int]:
        points: dict[str, int] = {}
        data = data if data is not None else self.data
        for participant in self.participants_sanitized(data):
            if str(participant.get("role", "")) not in ROLE_PLAYER_ROLES:
                continue
            key = str(participant.get("id", ""))
            if key:
                points[key] = 0
        return points

    def _points_from_voting(self, voting: dict, fallback_match_round: int = 1) -> dict[str, int]:
        points = self._zero_points()
        if not voting:
            return points
        voting_round = as_int(voting.get("match_round", fallback_match_round), fallback_match_round)
        items = self._voting_items(voting)
        results = voting.get("results")
        results = results if isinstance(results, dict) else {}
        for index in range(len(items)):
            item = items[index]
            if not isinstance(item, dict):
                continue
            result = results.get(str(index))
            if not isinstance(result, dict):
                continue
            item_points = self._points_for_item(item, result, voting_round)
            entries = as_list(item.get("entries", []))
            for entry_index in range(min(len(entries), 2)):
                entry = entries[entry_index]
                if not isinstance(entry, dict):
                    continue
                player_id = str(entry.get("player", ""))
                if player_id in points:
                    points[player_id] += item_points[entry_index]
        return points

    def _player_points_for_round(self, data: dict, round_number: int) -> dict[str, int]:
        if round_number < 1 or round_number > MATCH_ROUNDS:
            return self._zero_points()
        current_round = current_round_from(data)
        if round_number == current_round:
            return self._points_from_voting(self._voting(data), round_number)
        if round_number > current_round:
            return self._zero_points()
        history = data.get("round_history")
        if not isinstance(history, dict):
            return self._zero_points()
        archive = history.get(str(round_number))
        if not isinstance(archive, dict) or not archive:
            return self._zero_points()
        voting = archive.get("voting")
        if not isinstance(voting, dict):
            return self._zero_points()
        return self._points_from_voting(voting, round_number)

    def player_points_total(self) -> dict[str, int]:
        total = self._zero_points()
        current_round = self._current_round()
        for round_number in range(1, current_round + 1):
            round_points_map = self._player_points_for_round(self.data, round_number)
            for player_id in list(total.keys()):
                total[player_id] += as_int(round_points_map.get(player_id, 0))
        return total

    # ------------------------------------------------------------------
    # Tick / command dispatch
    # ------------------------------------------------------------------

    def _fingerprint(self) -> str:
        return json.dumps(
            {"data": self.data, "votes": {str(k): v for k, v in self.votes.items()}, "lineups": {f"{r}:{p}": v for (r, p), v in self.lineups.items()}},
            sort_keys=True,
            ensure_ascii=False,
            separators=(",", ":"),
        )

    def tick(self, now: float) -> bool:
        """Run server-side automatic actions. Returns True if state changed."""
        before = self._fingerprint()
        self._match_clock_tick(now)
        self._tick_voting(now)
        self._tick_film_selection(now)
        if self._fingerprint() != before:
            self.rev += 1
            self.last_activity = now
            return True
        return False

    def apply_command(self, participant_id: str, cmd: str, args: dict, now: float) -> tuple[bool, Optional[str]]:
        """Validate and apply a player command. Returns (ok, error_code)."""
        if not participant_id or not self._participant(participant_id):
            return False, "not_in_room"
        args = args if isinstance(args, dict) else {}
        before = self._fingerprint()
        ok = False
        if cmd == "start_game":
            ok = self.start_game(participant_id, now)
        elif cmd == "mark_rules_shown":
            ok = self.mark_rules_shown(participant_id, str(args.get("stage", "")), now)
        elif cmd == "begin_draft":
            ok = self.begin_draft(participant_id, now)
        elif cmd == "pick_draft_actor":
            ok = self.pick_draft_actor(participant_id, str(args.get("actor_id", "") or ""), now)
        elif cmd == "save_film_progress":
            slot_ids = args.get("slot_ids")
            ok = isinstance(slot_ids, list) and self.save_film_progress(
                participant_id, as_int(args.get("round", 0)), slot_ids, now
            )
        elif cmd == "save_film_lineup":
            actor_ids = args.get("actor_ids")
            ok = isinstance(actor_ids, list) and self.save_film_lineup(
                participant_id,
                as_int(args.get("round", 0)),
                str(args.get("film_id", "") or ""),
                actor_ids,
                now,
            )
        elif cmd == "mark_film_done":
            ok = self.mark_film_done(participant_id, as_int(args.get("round", 0)), now)
        elif cmd == "save_vote":
            ok = self.save_vote(
                participant_id, as_int(args.get("index", -1), -1), as_int(args.get("choice", -1), -1), now
            )
        elif cmd in (
            "pause_vote_for_rules",
            "anchor_vote_after_rules",
            "pause_film_clock_for_rules",
            "anchor_film_clock_after_rules",
            "pause_turn_for_rules",
            "anchor_turn_after_rules",
        ):
            # Legacy clients sent these around their local rules overlay.
            # Accept as a no-op: shared deadlines are owned by the server and
            # fixed rules allowance is baked into each phase's initial deadline.
            ok = True
        elif cmd == "exclude_film":
            ok = self.exclude_film(participant_id, str(args.get("film_id", "") or ""), now)
        elif cmd == "restart_match":
            ok = self.restart_match(participant_id, now)
        else:
            return False, "unknown_command"
        if self._fingerprint() != before:
            self.rev += 1
            self.last_activity = now
        if not ok:
            return False, "rejected"
        return True, None

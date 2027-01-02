"""Tests for the authoritative game server (run: python -m unittest discover server/tests)."""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from server.app import GameServer  # noqa: E402
from server.catalog import Catalog  # noqa: E402
from server.game import (  # noqa: E402
    DRAFT_SECONDS,
    GAME_SECONDS,
    MAX_GUESTS,
    MAX_PLAYERS,
    RESULTS_SECONDS,
    ROUND_TRANSITION_DELAY,
    RULES_PAUSE,
    ROLE_GUEST,
    ROLE_HOST,
    ROLE_PLAYER,
    TURN_SECONDS,
    VOTE_SECONDS,
    normalize_code,
)

_CATALOG = None


def catalog() -> Catalog:
    global _CATALOG
    if _CATALOG is None:
        _CATALOG = Catalog.load()
    return _CATALOG


class FakeClock:
    def __init__(self, start: float = 1_900_000_000.0):
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class RoomHarness:
    """Small helper around GameServer with a fake clock."""

    def __init__(self, start: float = 1_900_000_000.0):
        self.clock = FakeClock(start)
        self.server = GameServer(catalog=catalog(), clock=self.clock)
        self.room = None
        self.host = None
        self.players: list[str] = []
        self.guest = None

    @property
    def now(self) -> float:
        return self.clock.now

    def create(self, name: str = "Host", language: str = "ru") -> tuple:
        result, error = self.server.create_room(name, language)
        assert result is not None, error
        self.room, self.host, _token = result
        self.players = [self.host]
        return result

    def join(self, name: str, role: str) -> str:
        result, error = self.server.join_room(self.room.code, name, role)
        assert result is not None, error
        _room, pid, _token = result
        if role == ROLE_GUEST:
            self.guest = pid
        else:
            self.players.append(pid)
        return pid

    def cmd(self, pid: str, cmd: str, **args) -> tuple[bool, object]:
        return self.room.apply_command(pid, cmd, args, self.now)

    def ok(self, pid: str, cmd: str, **args) -> None:
        ok, error = self.cmd(pid, cmd, **args)
        assert ok, f"{cmd} by {pid} failed: {error}"

    def tick(self) -> bool:
        return self.room.tick(self.now)

    # -- scenario helpers ---------------------------------------------------

    def setup_four_players(self) -> None:
        self.create("Alice")
        for name in ["Bob", "Carol", "Dave"]:
            self.join(name, ROLE_PLAYER)
        self.join("Eve", ROLE_GUEST)

    def start(self) -> None:
        self.ok(self.host, "start_game")
        assert self.room.data["started"] is True
        states = self.room.data.get("draft_state", {})
        for pid in self.players:
            if self.room.role_of(pid) not in (ROLE_HOST, ROLE_PLAYER):
                continue
            assert pid in states, "start_game must create draft state for every player"
            assert states[pid]["choices"], "server-owned draft must have choices"
        assert len(states) == sum(
            1
            for pid in self.players
            if self.room.role_of(pid) in (ROLE_HOST, ROLE_PLAYER)
        )

    def play_draft(self) -> None:
        for pid in self.players:
            self.ok(pid, "begin_draft")
            state = self.room.data["draft_state"][pid]
            assert state["choices"], "begin_draft must produce choices"
        guard = 0
        while True:
            guard += 1
            assert guard < 50, "draft did not finish"
            pending = [
                pid
                for pid in self.players
                if not self.room.data["draft_state"][pid].get("done")
            ]
            if not pending:
                break
            for pid in pending:
                state = self.room.data["draft_state"][pid]
                choices = state.get("choices", [])
                if not choices:
                    self.tick()
                    continue
                actor_id = choices[0]
                self.ok(pid, "pick_draft_actor", actor_id=actor_id)
        for pid in self.players:
            participant = self.room._participant(pid)
            assert participant["drafted"] is True
            expected_deck = 7 if self.room.data.get("current_round", 1) in (1, 2) else 4
            assert len(participant["deck"]) == expected_deck
        self.clock.advance(0.05)
        self.tick()

    def play_film_choice(self) -> None:
        choice = self.room.data["film_choice"]
        assert choice["phase"] == "choosing", choice
        guard = 0
        while self.room.data["film_choice"]["phase"] == "choosing":
            guard += 1
            assert guard < 20, "film choice did not finish"
            choice = self.room.data["film_choice"]
            pid = choice["order"][choice["turn_index"]]
            film_id = choice["remaining"][0]
            self.ok(pid, "exclude_film", film_id=film_id)
            self.clock.advance(0.05)
        assert len(self.room.data["film_rounds"]) == 2
        remaining = self.room.data["film_choice"]["remaining"]
        assert len(remaining) == 2
        films = {
            pair["film"]
            for round_value in self.room.data["film_rounds"]
            for pair in round_value["pairs"]
        }
        assert films == set(remaining)

    def play_films(self) -> None:
        round_number = self.room.data.get("current_round", 1)
        film_count = 2 if round_number in (1, 2) else 1
        for pid in self.players:
            deck = self.room._participant(pid)["deck"]
            for film_round in range(1, film_count + 1):
                slots = deck[:3]
                self.ok(pid, "save_film_progress", round=film_round, slot_ids=slots)
                film_id = self.room._film_for_player(
                    self.room.data["film_rounds"], film_round, pid
                )
                assert film_id
                self.ok(pid, "save_film_lineup", round=film_round, film_id=film_id, actor_ids=slots)
                self.ok(pid, "mark_film_done", round=film_round)
                self.clock.advance(0.05)
        self.tick()

    def finish_round_one_and_advance(self) -> None:
        self.play_draft()
        self.play_films()
        self.play_voting()
        self.clock.advance(ROUND_TRANSITION_DELAY + 0.1)
        self.tick()
        assert self.room.data.get("current_round", 1) == 2

    def play_voting(self) -> None:
        guard = 0
        while True:
            guard += 1
            assert guard < 200, "voting did not finish"
            voting = self.room.data.get("voting", {})
            if not voting:
                break
            phase = voting["phase"]
            if phase == "voting":
                index = voting["index"]
                voters = self.room.get_voting_voter_ids(index)
                assert voters, "there must be voters"
                for voter in voters:
                    ok, _ = self.cmd(voter, "save_vote", index=index, choice=voter_choice(voter, index))
                    assert ok, f"vote failed for {voter}"
                self.clock.advance(0.05)
                self.tick()
                result = self.room.data["voting"]["results"][str(index)]
                assert sum(result["votes"]) == len(voters)
                assert self.room.data["voting"]["phase"] == "results"
            elif phase == "results":
                self.clock.advance(RESULTS_SECONDS + 0.05)
                self.tick()
            elif phase == "finished":
                break
            else:
                raise AssertionError(phase)


def voter_choice(voter_id: str, index: int) -> int:
    # deterministic pseudo-random ballot
    return (sum(ord(ch) for ch in voter_id) + index) % 2


class FullMatchTest(unittest.TestCase):
    def test_full_three_round_match_with_spectator(self):
        h = RoomHarness()
        h.setup_four_players()
        self.assertEqual(h.room.players_count(), 4)
        self.assertEqual(h.room.guests_count(), 1)
        self.assertEqual(h.room.data["language"], "ru")
        h.start()

        round_totals = {}
        for round_number in (1, 2, 3):
            self.assertEqual(h.room.data.get("current_round", 1), round_number)
            h.play_draft()

            if round_number == 2:
                self.assertEqual(h.room.data["film_choice"]["phase"], "choosing")
                # round 1 used films should be avoided while fresh films last
                h.play_film_choice()
            else:
                self.assertTrue(h.room._has_film_rounds(h.room.data))
                self.assertEqual(len(h.room.data["film_rounds"]), 2 if round_number == 1 else 1)

            h.play_films()
            voting = h.room.data.get("voting")
            self.assertIsNotNone(voting, "voting must start after all players finished films")
            self.assertEqual(voting["phase"], "voting")
            self.assertEqual(voting["match_round"], round_number)
            expected_items = 4 if round_number in (1, 2) else 2
            self.assertEqual(len(voting["items"]), expected_items)
            h.play_voting()
            self.assertEqual(h.room.data["voting"]["phase"], "finished")
            round_totals[round_number] = h.room._player_points_for_round(
                h.room.data, round_number
            )

            # round transition delay
            h.clock.advance(ROUND_TRANSITION_DELAY - 0.5)
            h.tick()
            self.assertEqual(h.room.data["voting"]["phase"], "finished")
            h.clock.advance(0.6)
            h.tick()
            if round_number < 3:
                self.assertEqual(h.room.data.get("current_round", 1), round_number + 1)
                self.assertNotIn("voting", h.room.data)
                self.assertNotIn("film_rounds", h.room.data)
                self.assertEqual(h.room.lineups, {})
                self.assertEqual(h.room.votes, {})
                self.assertEqual(h.room.data["round_history"][str(round_number)]["voting"]["phase"], "finished")
                for participant in h.room.data["participants"]:
                    self.assertFalse(participant["drafted"])
                    self.assertEqual(participant["films_done"], 0)
            else:
                self.assertEqual(h.room.data.get("current_round", 1), 3)
                self.assertEqual(h.room.data["voting"]["phase"], "finished")

        history = h.room.data["round_history"]
        self.assertIn("1", history)
        self.assertIn("2", history)
        self.assertNotIn("3", history)
        total = h.room.player_points_total()
        self.assertEqual(set(total.keys()), set(h.players))
        # every pair awards its full pool unless a split rounding adds one point
        r1 = round_totals[1]
        r2 = round_totals[2]
        r3 = round_totals[3]
        # 4 players => 2 pairs in each of 2 film rounds = 4 items per round in
        # rounds 1 and 2; round 3 has 1 film round => 2 items. Each item awards
        # its whole pool, split with ceil (at most +1 per item).
        self.assertGreaterEqual(sum(r1.values()), 4 * 1000)
        self.assertLessEqual(sum(r1.values()), 4 * 1000 + 4)
        self.assertGreaterEqual(sum(r2.values()), 4 * 2000)
        self.assertLessEqual(sum(r2.values()), 4 * 2000 + 4)
        self.assertGreaterEqual(sum(r3.values()), 2 * 3000)
        self.assertLessEqual(sum(r3.values()), 2 * 3000 + 2)
        self.assertGreaterEqual(sum(total.values()), 4 * 1000 + 4 * 2000 + 2 * 3000)
        for pid in h.players:
            self.assertEqual(total[pid], r1[pid] + r2[pid] + r3[pid])

    def test_odd_player_count_demotes_last_player(self):
        h = RoomHarness()
        h.create("Host")
        h.join("P1", ROLE_PLAYER)
        last = h.join("P2", ROLE_PLAYER)
        h.start()
        self.assertEqual(h.room.role_of(last), ROLE_GUEST)
        self.assertEqual(h.room.players_count(), 2)
        self.assertEqual(h.room._participant(last)["avatar"], "")
        self.assertEqual(h.room._participant(last)["deck"] if "deck" in h.room._participant(last) else None, None)
        self.assertNotIn(last, h.room.data["draft_state"])
        self.assertEqual(set(h.room.data["draft_state"]), {h.host, h.players[1]})

    def test_restart_match(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        self.assertTrue(h.room._has_film_rounds(h.room.data))
        h.ok(h.players[1], "restart_match")
        self.assertFalse(h.room.data["started"])
        for key in ["started_at", "film_rounds", "films_assigned_at", "voting", "draft_state", "film_progress", "rules_shown", "film_rules_pause", "current_round", "round_history", "film_choice"]:
            self.assertNotIn(key, h.room.data)
        self.assertEqual(h.room.data["participants"][0]["drafted"], False)
        self.assertEqual(h.room.lineups, {})
        # guest cannot restart, then host starts again
        self.assertFalse(h.cmd(h.guest, "restart_match")[0])
        h.ok(h.host, "start_game")
        self.assertTrue(h.room.data["started"])
        self.assertEqual(set(h.room.data["draft_state"]), set(h.players))


class PermissionsTest(unittest.TestCase):
    def test_guest_and_non_host_restrictions(self):
        h = RoomHarness()
        h.setup_four_players()
        guest = h.guest
        self.assertEqual(h.room.role_of(guest), ROLE_GUEST)
        # non-host cannot start
        self.assertFalse(h.cmd(h.players[1], "start_game")[0])
        self.assertFalse(h.cmd(guest, "start_game")[0])
        h.ok(h.host, "start_game")
        # player cannot join after start, guest can (until limit)
        result, error = h.server.join_room(h.room.code, "Late", ROLE_PLAYER)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_started_can_spectate")
        late = h.join("LateGuest", ROLE_GUEST)
        # guest cannot draft
        self.assertFalse(h.cmd(guest, "begin_draft")[0])
        h.play_draft()
        self.assertFalse(h.cmd(guest, "pick_draft_actor", actor_id="x")[0])
        # guest cannot save lineup / progress of others / mark done
        h.play_films()
        self.assertFalse(h.cmd(guest, "save_film_lineup", round=1, film_id="x", actor_ids=["a", "b", "c"])[0])
        self.assertFalse(h.cmd(guest, "mark_film_done", round=1)[0])
        # guests can vote
        voting = h.room.data["voting"]
        voters = h.room.get_voting_voter_ids(0)
        item0 = voting["items"][0]
        self.assertEqual(len(item0["players"]), 2)
        self.assertIn(guest, voters)
        self.assertIn(late, voters)
        for pid in h.players:
            if pid in item0["players"]:
                self.assertNotIn(pid, voters)
            else:
                self.assertIn(pid, voters)
        # authors of item 0 cannot vote on item 0
        for author in item0["players"]:
            self.assertFalse(h.cmd(author, "save_vote", index=0, choice=0)[0])
        # bad index/choice rejected
        ok, _ = h.cmd(guest, "save_vote", index=0, choice=0)
        self.assertTrue(ok)
        # duplicate vote is idempotent and keeps the first choice
        ok, _ = h.cmd(guest, "save_vote", index=0, choice=1)
        self.assertTrue(ok)
        self.assertEqual(h.room.votes[0][guest], 0)
        self.assertFalse(h.cmd(guest, "save_vote", index=1, choice=0)[0])  # wrong index
        self.assertFalse(h.cmd(guest, "save_vote", index=0, choice=5)[0])
        self.assertFalse(h.cmd(guest, "unknown_command")[0])

    def test_join_errors(self):
        h = RoomHarness()
        h.create("Host")
        result, error = h.server.join_room("ZZZZ", "Bob", ROLE_PLAYER)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_game_not_found")
        result, error = h.server.join_room("", "Bob", ROLE_PLAYER)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_code_required")
        result, error = h.server.join_room(h.room.code, "   ", ROLE_PLAYER)
        self.assertEqual(error["key"], "reg_err_name_required")
        result, error = h.server.join_room(h.room.code, "Bob", "host")
        self.assertEqual(error["key"], "reg_err_join_failed")
        # fill all 16 player slots (host + 15)
        for index in range(MAX_PLAYERS - 1):
            h.join(f"P{index}", ROLE_PLAYER)
        result, error = h.server.join_room(h.room.code, "TooMany", ROLE_PLAYER)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_players_full_can_spectate")
        self.assertEqual(error["args"], [MAX_PLAYERS])
        # guests fill up
        for index in range(MAX_GUESTS):
            h.join(f"G{index}", ROLE_GUEST)
        result, error = h.server.join_room(h.room.code, "TooManyGuest", ROLE_GUEST)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_guests_full")
        self.assertEqual(error["args"], [MAX_GUESTS])
        result, error = h.server.join_room(h.room.code, "TooMany", ROLE_PLAYER)
        self.assertIsNone(result)
        self.assertEqual(error["key"], "reg_err_players_and_guests_full")
        self.assertEqual(error["args"], [MAX_PLAYERS, MAX_GUESTS])

    def test_tokens_and_resume(self):
        h = RoomHarness()
        room, host, token = h.create("Host")
        self.assertEqual(room.participant_by_token(token), host)
        result, error = h.server.resume(room.code, token)
        self.assertIsNotNone(result)
        self.assertEqual(result[1], host)
        self.assertIsNone(h.server.resume(room.code, "nope")[0])
        self.assertIsNone(h.server.resume("QQQQ", token)[0])
        self.assertEqual(h.server.resume(room.code, token)[0][2], token)


class TimingTest(unittest.TestCase):
    def test_start_creates_draft_for_all_and_timeout_autocompletes_absent_players(self):
        h = RoomHarness()
        h.create("Host")
        p1 = h.join("P1", ROLE_PLAYER)
        h.start()
        # No client command is needed: the server already owns both states.
        for pid in (h.host, p1):
            state = h.room.data["draft_state"][pid]
            self.assertEqual(len(state["choices"]), 3)
            self.assertFalse(state["done"])
            self.assertFalse(state["acted"])
            self.assertAlmostEqual(state["deadline"], h.now + RULES_PAUSE + DRAFT_SECONDS)
        # before the deadline: tick does nothing
        h.clock.advance(RULES_PAUSE + DRAFT_SECONDS - 1.0)
        h.tick()
        for pid in (h.host, p1):
            self.assertEqual(h.room.data["draft_state"][pid]["deck"], [])
        # Variant A: at the first timeout an absent player is completed in one go
        h.clock.advance(1.1)
        h.tick()
        for pid in (h.host, p1):
            state = h.room.data["draft_state"][pid]
            self.assertTrue(state["done"])
            self.assertEqual(state["deadline"], 0.0)
            self.assertEqual(len(state["deck"]), 7)
            self.assertEqual(len(set(state["deck"])), 7)
            self.assertTrue(h.room._participant(pid)["drafted"])
            self.assertEqual(h.room._participant(pid)["deck"], state["deck"])
        # film rounds are assigned in the same server tick
        self.assertEqual(len(h.room.data["film_rounds"]), 2)
        self.assertAlmostEqual(
            h.room.film_time_left(h.now), GAME_SECONDS + RULES_PAUSE
        )

    def test_active_draft_player_keeps_15s_per_step_while_absent_player_finishes(self):
        h = RoomHarness()
        h.create("Host")
        p1 = h.join("P1", ROLE_PLAYER)
        h.start()
        host_state = h.room.data["draft_state"][h.host]
        h.ok(h.host, "pick_draft_actor", actor_id=host_state["choices"][0])
        self.assertEqual(len(host_state["deck"]), 1)
        self.assertTrue(host_state["acted"])
        self.assertAlmostEqual(host_state["deadline"], h.now + DRAFT_SECONDS)
        # At the host's first timeout they made an action and stay online:
        # only one random pick is added and the normal next deadline starts.
        h.clock.advance(DRAFT_SECONDS + 0.1)
        h.tick()
        host_state = h.room.data["draft_state"][h.host]
        self.assertFalse(host_state["done"])
        self.assertEqual(len(host_state["deck"]), 2)
        self.assertEqual(len(host_state["choices"]), 3)
        self.assertAlmostEqual(host_state["deadline"], h.now + DRAFT_SECONDS)
        # p1 never acted, so at its initial deadline (with rules allowance)
        # the server finishes the entire deck at once.
        p1_state = h.room.data["draft_state"][p1]
        self.assertFalse(p1_state["done"])
        h.clock.advance(RULES_PAUSE)
        h.tick()
        p1_state = h.room.data["draft_state"][p1]
        self.assertTrue(p1_state["done"])
        self.assertEqual(len(p1_state["deck"]), 7)
        self.assertEqual(len(h.room.data["draft_state"][h.host]["deck"]), 2)
        # Picking after the deadline is rejected, while the draft still waits
        # for the active player's own per-step timer.
        h.clock.advance(DRAFT_SECONDS + 0.1)
        self.assertFalse(
            h.cmd(h.host, "pick_draft_actor", actor_id=host_state["choices"][0])[0]
        )
        h.tick()
        host_state = h.room.data["draft_state"][h.host]
        self.assertEqual(len(host_state["deck"]), 3)
        self.assertAlmostEqual(host_state["deadline"], h.now + DRAFT_SECONDS)
        # Finish the rest with one pick per 15s step.
        for _ in range(4):
            h.clock.advance(DRAFT_SECONDS + 0.1)
            h.tick()
        self.assertTrue(h.room.data["draft_state"][h.host]["done"])
        self.assertEqual(len(h.room.data["draft_state"][h.host]["deck"]), 7)
        self.assertEqual(len(h.room.data["film_rounds"]), 2)

    def test_disconnected_draft_player_autocompletes_at_next_timeout(self):
        h = RoomHarness()
        h.create("Host")
        p1 = h.join("P1", ROLE_PLAYER)
        h.start()
        host_state = h.room.data["draft_state"][h.host]
        h.ok(h.host, "pick_draft_actor", actor_id=host_state["choices"][0])
        self.assertEqual(len(host_state["deck"]), 1)
        h.room.set_participant_online(h.host, False)
        h.clock.advance(DRAFT_SECONDS + 0.1)
        h.tick()
        host_state = h.room.data["draft_state"][h.host]
        self.assertTrue(host_state["done"])
        self.assertEqual(len(host_state["deck"]), 7)
        self.assertEqual(len(host_state["choices"]), 0)
        # p1 is still inside the initial grace deadline.
        self.assertFalse(h.room.data["draft_state"][p1]["done"])
        h.clock.advance(RULES_PAUSE + 1.0)
        h.tick()
        self.assertTrue(h.room.data["draft_state"][p1]["done"])
        self.assertEqual(len(h.room.data["film_rounds"]), 2)

    def test_round_transition_starts_server_draft_for_all_players(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.finish_round_one_and_advance()
        self.assertEqual(h.room.data["current_round"], 2)
        states = h.room.data["draft_state"]
        self.assertEqual(set(states), set(h.players))
        for pid in h.players:
            state = states[pid]
            self.assertEqual(len(state["choices"]), 3)
            self.assertFalse(state["done"])
            self.assertFalse(state["acted"])
            self.assertAlmostEqual(state["deadline"], h.now + RULES_PAUSE + DRAFT_SECONDS)

    def test_film_timeout_autofills_lineups(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        self.assertTrue(h.room._has_film_rounds(h.room.data))
        self.assertAlmostEqual(h.room.film_time_left(h.now), GAME_SECONDS + RULES_PAUSE)
        h.clock.advance(GAME_SECONDS + RULES_PAUSE - 0.5)
        h.tick()
        for pid in h.players:
            self.assertEqual(h.room._participant(pid)["films_done"], 0)
        # progress is preserved in auto-filled lineup
        pid = h.host
        deck = h.room._participant(pid)["deck"]
        progress = [deck[2], "", deck[0]]
        h.ok(pid, "save_film_progress", round=1, slot_ids=progress)
        h.clock.advance(1.0)
        self.assertTrue(h.room.is_film_time_up(h.now))
        # progress can no longer be saved after deadline
        self.assertFalse(h.cmd(pid, "save_film_progress", round=1, slot_ids=progress)[0])
        h.tick()
        for pid2 in h.players:
            self.assertEqual(h.room._participant(pid2)["films_done"], 2)
        lineup = h.room.get_lineup(1, pid)
        # Mirrors GDScript _progress_slots/_string_array: empty slots are
        # dropped, so the non-empty picks keep their order and get compacted.
        self.assertEqual(lineup[0], progress[0])
        self.assertEqual(lineup[1], progress[2])
        self.assertTrue(lineup[2])
        self.assertEqual(len(set(lineup)), 3)
        for round_number in (1, 2):
            for pid2 in h.players:
                self.assertEqual(len(h.room.get_lineup(round_number, pid2)), 3)
        # voting is created in the same tick that auto-finishes the films
        self.assertEqual(h.room.data["voting"]["phase"], "voting")
        self.assertEqual(h.room.data["voting"]["created_at"], h.now)
        self.assertAlmostEqual(
            h.room.data["voting"]["vote_deadline"],
            h.now + RULES_PAUSE + VOTE_SECONDS,
        )

    def test_vote_timeout_and_round_timing(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        h.play_films()
        voting = h.room.data["voting"]
        index = 0
        voters = h.room.get_voting_voter_ids(index)
        self.assertAlmostEqual(
            voting["vote_deadline"], h.now + RULES_PAUSE + VOTE_SECONDS
        )
        # only one vote cast, then deadline passes
        h.ok(voters[0], "save_vote", index=index, choice=1)
        h.tick()
        self.assertEqual(h.room.data["voting"]["phase"], "voting")
        h.clock.advance(RULES_PAUSE + VOTE_SECONDS + 0.1)
        h.tick()
        voting = h.room.data["voting"]
        self.assertEqual(voting["phase"], "results")
        result = voting["results"]["0"]
        self.assertEqual(sum(result["votes"]), 1)
        self.assertEqual(result["votes"][1], 1)
        # results advance after RESULTS_SECONDS
        results_at = voting["results_at"]
        h.clock.advance(RESULTS_SECONDS - 0.5)
        h.tick()
        self.assertEqual(h.room.data["voting"]["index"], 0)
        h.clock.advance(0.6)
        h.tick()
        voting = h.room.data["voting"]
        self.assertEqual(voting["index"], 1)
        self.assertEqual(voting["phase"], "voting")
        # Subsequent items do not repeat the initial rules allowance.
        self.assertAlmostEqual(voting["vote_deadline"], h.now + VOTE_SECONDS)
        self.assertGreaterEqual(voting["vote_deadline"], results_at + RESULTS_SECONDS + VOTE_SECONDS - 1.0)

    def test_rules_commands_do_not_move_server_deadlines(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        h.play_films()
        # ---- film clock: fixed initial allowance and no client-side movement
        h2 = RoomHarness()
        h2.setup_four_players()
        h2.start()
        h2.play_draft()
        film_deadline = h2.room._film_deadline(h2.room.data)
        self.assertAlmostEqual(film_deadline, h2.now + GAME_SECONDS + RULES_PAUSE)
        self.assertAlmostEqual(h2.room.film_time_left(h2.now), GAME_SECONDS + RULES_PAUSE)
        h2.ok(h2.host, "pause_film_clock_for_rules")
        h2.ok(h2.host, "anchor_film_clock_after_rules")
        self.assertAlmostEqual(h2.room._film_deadline(h2.room.data), film_deadline)
        h2.clock.advance(10.0)
        h2.ok(h2.host, "pause_film_clock_for_rules")
        h2.ok(h2.host, "anchor_film_clock_after_rules")
        self.assertAlmostEqual(h2.room._film_deadline(h2.room.data), film_deadline)
        self.assertAlmostEqual(
            h2.room.film_time_left(h2.now), GAME_SECONDS + RULES_PAUSE - 10.0
        )
        # ---- vote clock
        vote_deadline = h.room._vote_deadline(h.room.data["voting"])
        self.assertAlmostEqual(vote_deadline, h.now + RULES_PAUSE + VOTE_SECONDS)
        h.clock.advance(10.0)
        h.ok(h.host, "pause_vote_for_rules")
        h.ok(h.host, "anchor_vote_after_rules")
        self.assertAlmostEqual(h.room._vote_deadline(h.room.data["voting"]), vote_deadline)
        # ---- film choice turn clock (round 2)
        h3 = RoomHarness()
        h3.setup_four_players()
        h3.start()
        h3.finish_round_one_and_advance()
        h3.play_draft()
        choice = h3.room.data["film_choice"]
        self.assertEqual(choice["phase"], "choosing")
        choice_deadline = choice["turn_deadline"]
        self.assertAlmostEqual(choice_deadline, h3.now + RULES_PAUSE + TURN_SECONDS)
        h3.clock.advance(10.0)
        h3.ok(h3.players[0], "pause_turn_for_rules")
        h3.ok(h3.players[0], "anchor_turn_after_rules")
        self.assertAlmostEqual(h3.room.data["film_choice"]["turn_deadline"], choice_deadline)

    def test_full_afk_match_advances_on_fixed_server_deadlines(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        start = h.now
        step = 0.25
        round_started = {1: start}
        seen_choice = False
        guard = 0
        while guard < 3000:
            voting = h.room.data.get("voting") or {}
            if (
                h.room._current_round() == 3
                and str(voting.get("phase", "")) == "finished"
            ):
                break
            h.clock.advance(step)
            h.tick()
            guard += 1
            current = h.room._current_round()
            if current not in round_started:
                round_started[current] = h.now
            choice = h.room.data.get("film_choice") or {}
            if str(choice.get("phase", "")) == "choosing":
                seen_choice = True
        self.assertTrue(seen_choice, "round 2 film choice must run without clients")
        self.assertEqual(h.room._current_round(), 3)
        self.assertEqual(h.room.data["voting"]["phase"], "finished")
        elapsed = h.now - start
        # Fixed schedule: 535s for three rounds with no player input at all.
        self.assertGreaterEqual(elapsed, 530.0)
        self.assertLessEqual(elapsed, 540.0)
        self.assertLessEqual(round_started[2] - round_started[1], 175.0)
        self.assertLessEqual(round_started[3] - round_started[2], 240.0)
        for pid in h.players:
            self.assertTrue(h.room._participant(pid)["drafted"])
            self.assertEqual(h.room._participant(pid)["films_done"], 1)
        points = h.room.player_points_total()
        for pid in h.players:
            self.assertEqual(points[pid], 4500)

    def test_film_choice_timeout_auto_excludes(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.finish_round_one_and_advance()
        h.play_draft()
        choice = h.room.data["film_choice"]
        self.assertEqual(choice["phase"], "choosing")
        order = choice["order"]
        self.assertEqual(sorted(order), sorted(h.players))
        self.assertEqual(len(choice["remaining"]), len(h.players) + 2)
        # the player whose turn it is can exclude; others cannot
        current = order[0]
        other = order[1]
        self.assertFalse(h.cmd(other, "exclude_film", film_id=choice["remaining"][0])[0])
        self.assertFalse(h.cmd(h.guest, "exclude_film", film_id=choice["remaining"][0])[0])
        self.assertFalse(h.cmd(current, "exclude_film", film_id="not-a-film")[0])
        target = choice["remaining"][0]
        h.ok(current, "exclude_film", film_id=target)
        choice = h.room.data["film_choice"]
        self.assertEqual(choice["turn_index"], 1)
        self.assertNotIn(target, choice["remaining"])
        self.assertEqual(choice["excluded"][-1]["player"], current)
        self.assertFalse(choice["excluded"][-1]["auto"])
        self.assertAlmostEqual(choice["turn_deadline"], h.now + TURN_SECONDS)
        # now let the timer expire for all remaining turns
        for _ in range(len(order) - 1):
            h.clock.advance(TURN_SECONDS + 0.1)
            h.tick()
        choice = h.room.data["film_choice"]
        self.assertEqual(choice["phase"], "finished")
        self.assertEqual(len(choice["remaining"]), 2)
        self.assertTrue(choice["excluded"][-1]["auto"])
        self.assertEqual(len(h.room.data["film_rounds"]), 2)
        # round 2 films == remaining two; no film choice remains after rounds assigned
        assigned = {pair["film"] for rnd in h.room.data["film_rounds"] for pair in rnd["pairs"]}
        self.assertEqual(assigned, set(choice["remaining"]))

    def test_film_choice_uses_round1_points_for_order_and_skips_used_films(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        h.play_films()
        h.play_voting()
        h.clock.advance(ROUND_TRANSITION_DELAY + 0.1)
        h.tick()
        self.assertEqual(h.room.data["current_round"], 2)
        h.play_draft()
        choice = h.room.data["film_choice"]
        points = h.room.player_points_total()
        # order must be sorted by round-1 points ascending (ties keep valid players)
        ordered_points = [points[pid] for pid in choice["order"]]
        self.assertEqual(ordered_points, sorted(ordered_points))
        used_round1 = {
            pair["film"]
            for rnd in h.room.data["round_history"]["1"]["film_rounds"]
            for pair in rnd["pairs"]
        }
        self.assertEqual(len(choice["remaining"]), 6)
        fresh_in_choice = [film for film in choice["remaining"] if film not in used_round1]
        self.assertEqual(len(fresh_in_choice), 6)  # 773 active films, plenty fresh


class CommandValidationTest(unittest.TestCase):
    def test_film_commands_validation(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        h.play_draft()
        pid = h.host
        deck = h.room._participant(pid)["deck"]
        self.assertFalse(h.cmd(pid, "save_film_progress", round=3, slot_ids=["a", "b", "c"])[0])
        self.assertFalse(h.cmd(pid, "save_film_progress", round=1, slot_ids=["a", "b"])[0])
        ok, _ = h.cmd(pid, "save_film_progress", round=1, slot_ids=["", "", ""])
        self.assertTrue(ok)
        film_id = h.room._film_for_player(h.room.data["film_rounds"], 1, pid)
        self.assertFalse(h.cmd(pid, "save_film_lineup", round=1, film_id=film_id, actor_ids=["a", "b"])[0])
        self.assertFalse(h.cmd(pid, "save_film_lineup", round=1, film_id=film_id, actor_ids=["a", "", "c"])[0])
        self.assertFalse(h.cmd(pid, "save_film_lineup", round=3, film_id=film_id, actor_ids=["a", "b", "c"])[0])
        self.assertFalse(h.cmd(pid, "mark_film_done", round=0)[0])
        self.assertFalse(h.cmd(pid, "mark_film_done", round=3)[0])
        ok, _ = h.cmd(pid, "save_film_lineup", round=1, film_id=film_id, actor_ids=deck[:3])
        self.assertTrue(ok)
        self.assertEqual(h.room.get_lineup(1, pid), deck[:3])
        # film_progress persists and is readable through the session snapshot
        self.assertEqual(h.room.data["film_progress"][pid]["1"], ["", "", ""])
        # rules shown is per-participant and idempotent
        h.ok(pid, "mark_rules_shown", stage="game")
        self.assertTrue(h.room.data["rules_shown"][pid]["game"])
        self.assertNotIn(h.players[1], h.room.data["rules_shown"])
        self.assertFalse(h.cmd(pid, "mark_rules_shown", stage="")[0])

    def test_draft_pick_validation(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        pid = h.host
        # The state already exists right after start_game; begin_draft is an
        # idempotent no-op that must not reset the shared deadline.
        state = h.room.data["draft_state"][pid]
        self.assertEqual(len(state["choices"]), 3)
        self.assertAlmostEqual(state["deadline"], h.now + RULES_PAUSE + DRAFT_SECONDS)
        self.assertFalse(h.cmd(pid, "pick_draft_actor", actor_id="not-a-choice")[0])
        deadline = state["deadline"]
        h.clock.advance(2.0)
        h.ok(pid, "begin_draft")
        self.assertEqual(h.room.data["draft_state"][pid]["deadline"], deadline)
        actor_id = state["choices"][0]
        h.ok(pid, "pick_draft_actor", actor_id=actor_id)
        new_state = h.room.data["draft_state"][pid]
        self.assertEqual(new_state["deck"], [actor_id])
        self.assertEqual(len(new_state["choices"]), 3)
        self.assertNotIn(actor_id, new_state["choices"])
        self.assertTrue(new_state["acted"])
        self.assertAlmostEqual(new_state["deadline"], h.now + DRAFT_SECONDS)

    def test_round_three_random_picks_fill_deck(self):
        h = RoomHarness()
        h.setup_four_players()
        h.start()
        # jump straight to round 3 with a minimal valid history
        h.room.data["current_round"] = 3
        h.room.data["round_history"] = {"1": {"film_rounds": []}, "2": {"film_rounds": []}}
        h.room.data.pop("draft_state", None)
        h.room._clear_sidecars()
        for pid in h.players:
            h.ok(pid, "begin_draft")
        # each player makes exactly two manual picks
        for _ in range(2):
            for pid in h.players:
                state = h.room.data["draft_state"][pid]
                self.assertFalse(state["done"])
                h.ok(pid, "pick_draft_actor", actor_id=state["choices"][0])
        for pid in h.players:
            participant = h.room._participant(pid)
            self.assertTrue(participant["drafted"])
            self.assertEqual(len(participant["deck"]), 4)
            self.assertEqual(len(set(participant["deck"])), 4)
            state = h.room.data["draft_state"][pid]
            self.assertTrue(state["done"])
            self.assertEqual(state["choices"], [])
            self.assertEqual(state["deadline"], 0.0)
        h.tick()
        self.assertEqual(len(h.room.data["film_rounds"]), 1)
        # round 3 uses one film per pair and no film repeats across pairs
        films = [pair["film"] for pair in h.room.data["film_rounds"][0]["pairs"]]
        self.assertEqual(len(films), 2)
        self.assertEqual(len(set(films)), 2)


def clock_advance(h: RoomHarness, seconds: float) -> None:
    h.clock.advance(seconds)


if __name__ == "__main__":
    unittest.main()

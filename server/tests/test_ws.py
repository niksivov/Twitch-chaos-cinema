"""WebSocket protocol tests.

The tests drive the real ``/ws`` endpoint in-process through a tiny fake
WebSocket (asyncio queues), so they need no HTTP test client or extra
dependencies. Run with: python -m unittest server.tests.test_ws
"""
from __future__ import annotations

import asyncio
import json
import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from starlette.websockets import WebSocketDisconnect  # noqa: E402

import server.app as app_module  # noqa: E402
from server.game import (  # noqa: E402
    DRAFT_SECONDS,
    GAME_SECONDS,
    RESULTS_SECONDS,
    ROLE_GUEST,
    ROLE_PLAYER,
    ROUND_TRANSITION_DELAY,
    RULES_PAUSE,
    TURN_SECONDS,
    VOTE_SECONDS,
)


class FakeClock:
    def __init__(self, start: float = 1_950_000_000.0):
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeWebSocket:
    """Server-facing side of one virtual socket."""

    def __init__(self):
        self.incoming: asyncio.Queue = asyncio.Queue()
        self.outgoing: asyncio.Queue = asyncio.Queue()
        self.accepted = False

    async def accept(self) -> None:
        self.accepted = True

    async def receive_text(self) -> str:
        item = await self.incoming.get()
        if isinstance(item, BaseException):
            raise item
        return item

    async def send_text(self, text: str) -> None:
        await self.outgoing.put(text)


class WSClient:
    """Client-facing side of one virtual socket (tracks its snapshots)."""

    def __init__(self, fake: FakeWebSocket, task: asyncio.Task):
        self.fake = fake
        self.task = task
        self.state: dict = {}
        self.my_votes: dict = {}
        self.last_rev = -1
        self.joined: dict = {}
        self.code = ""
        self.token = ""
        self.pid = ""
        self.role = ""
        self.server_time = 0.0

    # -- receiving ----------------------------------------------------------

    def _absorb(self, msg: dict) -> None:
        msg_type = msg.get("type")
        if msg_type == "joined":
            self.joined = msg
            self.code = msg["code"]
            self.token = msg["token"]
            self.pid = msg["participant_id"]
            self.role = msg["role"]
            self.state = msg["state"]
            self.my_votes = msg["my_votes"]
            self.last_rev = msg["rev"]
            self.server_time = msg["server_time"]
        elif msg_type == "state":
            rev = msg.get("rev", 0)
            if rev >= self.last_rev:
                self.state = msg["state"]
                self.my_votes = msg["my_votes"]
                self.last_rev = rev
                self.server_time = msg.get("server_time", self.server_time)
        elif msg_type == "pong":
            self.server_time = msg.get("server_time", self.server_time)

    async def recv_until(self, wanted: str, pred=None, timeout: float = 3.0) -> dict:
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise AssertionError(
                    f"timed out waiting for {wanted!r}; state keys={sorted(self.state)}"
                )
            raw = await asyncio.wait_for(self.fake.outgoing.get(), timeout=remaining)
            msg = json.loads(raw)
            self._absorb(msg)
            if msg.get("type") == wanted and (pred is None or pred(msg)):
                return msg

    # -- sending ------------------------------------------------------------

    async def send(self, payload: dict) -> None:
        await self.fake.incoming.put(json.dumps(payload))

    async def send_raw(self, text: str) -> None:
        await self.fake.incoming.put(text)

    async def close(self) -> None:
        if not self.task.done():
            await self.fake.incoming.put(WebSocketDisconnect(code=1000))
        try:
            await asyncio.wait_for(self.task, timeout=2.0)
        except Exception:
            pass

    async def create(self, name: str, lang: str = "ru") -> dict:
        await self.send({"type": "create", "name": name, "lang": lang})
        return await self.recv_until("joined")

    async def join(self, code: str, name: str, role: str = ROLE_PLAYER) -> dict:
        await self.send({"type": "join", "code": code, "name": name, "role": role})
        return await self.recv_until("joined")

    async def resume(self, code: str, token: str) -> dict:
        await self.send({"type": "resume", "code": code, "token": token})
        return await self.recv_until("joined")

    async def expect_error(self, timeout: float = 3.0) -> dict:
        return await self.recv_until("error", timeout=timeout)

    async def cmd(self, cmd_id: str, cmd: str, args: dict | None = None) -> dict:
        await self.send({"type": "cmd", "id": cmd_id, "cmd": cmd, "args": args or {}})
        return await self.recv_until("ack", lambda msg: msg.get("id") == cmd_id)

    async def ok(self, cmd_id: str, cmd: str, args: dict | None = None) -> dict:
        ack = await self.cmd(cmd_id, cmd, args)
        assert ack.get("ok") is True, f"{cmd} failed: {ack}"
        return ack

    async def sync(self) -> None:
        """Drain everything sent to this socket so far (ping/pong barrier)."""
        await self.send({"type": "ping"})
        await self.recv_until("pong")


class WSTestBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.clock = FakeClock()
        self.server = app_module.server
        self._orig_clock = self.server.clock
        self.server.clock = self.clock
        self.server.rooms.clear()
        self.server.room_connections.clear()
        self._clients: list[WSClient] = []
        self.server.start_ticks()
        await asyncio.sleep(0)

    async def asyncTearDown(self) -> None:
        for client in self._clients:
            await client.close()
        await self.server.stop_ticks()
        self.server.clock = self._orig_clock
        self.server.rooms.clear()
        self.server.room_connections.clear()

    async def connect(self) -> WSClient:
        fake = FakeWebSocket()
        task = asyncio.create_task(app_module.websocket_endpoint(fake))
        client = WSClient(fake, task)
        self._clients.append(client)
        await asyncio.sleep(0)
        self.assertTrue(fake.accepted, "endpoint must accept the socket")
        return client

    async def wait_state(self, client: WSClient, pred, timeout: float = 4.0) -> dict:
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            await client.sync()
            if pred(client.state):
                return client.state
            if loop.time() >= deadline:
                raise AssertionError(
                    f"state condition not reached; state keys={sorted(client.state)}"
                )
            await asyncio.sleep(0.03)

    async def wait_room(self, code: str, pred, timeout: float = 3.0):
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        room = self.server.rooms[code]
        while True:
            if pred(room):
                return room
            if loop.time() >= deadline:
                raise AssertionError("room condition not reached")
            await asyncio.sleep(0.02)


class ProtocolTest(WSTestBase):
    async def test_healthz(self) -> None:
        response = await app_module.healthz()
        data = json.loads(response.body)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(data["status"], "ok")
        self.assertEqual(data["rooms"], 0)
        self.assertEqual(data["server_time"], self.clock.now)

    async def test_create_join_resume_and_permissions(self) -> None:
        host = await self.connect()
        joined = await host.create("Alice", "en")
        self.assertEqual(joined["type"], "joined")
        self.assertEqual(joined["code"], app_module.normalize_code(joined["code"]))
        self.assertEqual(len(joined["code"]), 4)
        self.assertEqual(joined["role"], "host")
        self.assertEqual(joined["language"], "en")
        self.assertTrue(joined["token"])
        self.assertEqual(joined["state"]["participants"][0]["name"], "Alice")
        self.assertEqual(joined["my_votes"], {})
        self.assertEqual(joined["server_time"], self.clock.now)
        code = joined["code"]

        bob = await self.connect()
        bob_joined = await bob.join(code, "Bob", ROLE_PLAYER)
        self.assertEqual(bob_joined["role"], "player")
        self.assertEqual(bob_joined["state"]["language"], "en")
        self.assertEqual(len(bob_joined["state"]["participants"]), 2)
        host_state = await self.wait_state(host, lambda s: len(s["participants"]) == 2)
        self.assertEqual(host_state["participants"][1]["name"], "Bob")
        self.assertGreater(bob_joined["rev"], joined["rev"])

        guest = await self.connect()
        guest_joined = await guest.join(code.lower(), "Eve", ROLE_GUEST)
        self.assertEqual(guest_joined["role"], "guest")
        self.assertEqual(guest_joined["state"]["participants"][2]["avatar"], "")

        # error cases
        stranger = await self.connect()
        await stranger.send({"type": "join", "code": "ZZZZ", "name": "X", "role": ROLE_PLAYER})
        self.assertEqual((await stranger.expect_error())["key"], "reg_err_game_not_found")
        await stranger.send({"type": "join", "code": "", "name": "X", "role": ROLE_PLAYER})
        self.assertEqual((await stranger.expect_error())["key"], "reg_err_code_required")
        await stranger.send({"type": "join", "code": code, "name": "  ", "role": ROLE_PLAYER})
        self.assertEqual((await stranger.expect_error())["key"], "reg_err_name_required")
        await stranger.send({"type": "join", "code": code, "name": "X", "role": "host"})
        self.assertEqual((await stranger.expect_error())["key"], "reg_err_join_failed")

        # non-host cannot start the game
        ack = await bob.cmd("start1", "start_game")
        self.assertFalse(ack["ok"])
        self.assertEqual(ack["error"], "rejected")
        ack = await guest.cmd("start2", "start_game")
        self.assertFalse(ack["ok"])

        # host starts: everyone gets the new snapshot, host also gets the ack
        ack = await host.cmd("start3", "start_game")
        self.assertTrue(ack["ok"])
        self.assertTrue(host.state["started"])
        bob_state = await self.wait_state(bob, lambda s: s.get("started") is True)
        self.assertTrue(bob_state["started"])
        self.assertEqual(bob.last_rev, ack["rev"])

        # players cannot join after start, guests can still spectate
        await stranger.send({"type": "join", "code": code, "name": "Late", "role": ROLE_PLAYER})
        self.assertEqual((await stranger.expect_error())["key"], "reg_err_started_can_spectate")
        late = await stranger.join(code, "Late", ROLE_GUEST)
        self.assertEqual(late["role"], "guest")

        # unknown commands are rejected with an ack, not by dropping the socket
        ack = await host.cmd("badcmd", "does_not_exist")
        self.assertFalse(ack["ok"])
        self.assertEqual(ack["error"], "unknown_command")

        # garbage frames are ignored without killing the connection
        await host.send({"type": "nonsense"})
        await host.send_raw("not json at all")
        ack = await host.cmd("rules1", "mark_rules_shown", {"stage": "lobby"})
        self.assertTrue(ack["ok"])
        self.assertTrue(host.state["rules_shown"][host.pid]["lobby"])

        # resume with the token restores the same participant
        host_token = host.token
        host_pid = host.pid
        await host.close()
        resumed = await self.connect()
        joined_again = await resumed.resume(code, host_token)
        self.assertEqual(joined_again["participant_id"], host_pid)
        self.assertEqual(joined_again["role"], "host")
        self.assertEqual(joined_again["token"], host_token)
        self.assertTrue(joined_again["state"]["started"])

        # invalid resume
        nobody = await self.connect()
        await nobody.send({"type": "resume", "code": code, "token": "wrong"})
        self.assertEqual((await nobody.expect_error())["key"], "session_expired")

        # a second device with the same token also works (same participant)
        host2 = await self.connect()
        joined2 = await host2.resume(code, host_token)
        self.assertEqual(joined2["participant_id"], host_pid)
        await host2.sync()

        # leaving detaches the connection but keeps the participant in the room
        before_conns = len(self.server.room_connections[code])
        await guest.send({"type": "leave"})
        await self.wait_room(code, lambda r: len(self.server.room_connections[code]) == before_conns - 1)
        self.assertEqual(len(self.server.room_connections[code]), before_conns - 1)
        ack = await bob.cmd("still_here", "mark_rules_shown", {"stage": "lobby"})
        self.assertTrue(ack["ok"])

    async def test_parallel_rooms_are_independent(self) -> None:
        a_host = await self.connect()
        await a_host.create("Alice")
        a_player = await self.connect()
        await a_player.join(a_host.code, "Bob", ROLE_PLAYER)

        b_host = await self.connect()
        await b_host.create("Carol")
        b_player = await self.connect()
        await b_player.join(b_host.code, "Dave", ROLE_PLAYER)

        self.assertNotEqual(a_host.code, b_host.code)
        self.assertEqual(set(self.server.rooms), {a_host.code, b_host.code})
        await a_host.sync()
        await b_host.sync()
        self.assertEqual(len(a_host.state["participants"]), 2)
        self.assertEqual(len(b_host.state["participants"]), 2)
        self.assertEqual(
            {p["name"] for p in a_host.state["participants"]}, {"Alice", "Bob"}
        )
        self.assertEqual(
            {p["name"] for p in b_host.state["participants"]}, {"Carol", "Dave"}
        )

        # Starting and updating one room must not affect the other room.
        await a_host.ok("start_a", "start_game")
        await a_host.sync()
        await a_player.sync()
        await b_host.sync()
        self.assertTrue(a_host.state["started"])
        self.assertFalse(b_host.state["started"])
        self.assertNotIn("started_at", b_host.state)

        await b_host.ok("start_b", "start_game")
        await a_host.ok("rules_a", "mark_rules_shown", {"stage": "lobby"})
        await a_host.sync()
        await b_host.sync()
        self.assertTrue(b_host.state["started"])
        self.assertTrue(a_host.state["rules_shown"][a_host.pid]["lobby"])
        self.assertNotIn(b_host.pid, b_host.state.get("rules_shown", {}))

        # A token from room A cannot resume in room B.
        a_token = a_player.token
        await a_player.close()
        unrelated = await self.connect()
        await unrelated.send(
            {"type": "resume", "code": b_host.code, "token": a_token}
        )
        self.assertEqual((await unrelated.expect_error())["key"], "session_expired")
        resumed = await self.connect()
        joined = await resumed.resume(a_host.code, a_token)
        self.assertEqual(joined["participant_id"], a_player.pid)

    async def test_room_timers_run_independently(self) -> None:
        a_host = await self.connect()
        await a_host.create("Alice")
        a_player = await self.connect()
        await a_player.join(a_host.code, "Bob", ROLE_PLAYER)
        await a_host.ok("start_a", "start_game")

        # Room B starts 10 seconds after room A.
        self.clock.advance(10.0)
        b_host = await self.connect()
        await b_host.create("Carol")
        b_player = await self.connect()
        await b_player.join(b_host.code, "Dave", ROLE_PLAYER)
        await b_host.ok("start_b", "start_game")

        # A's initial deadline is T0+20, so it auto-completes while B is
        # still mid-draft with ~10 seconds left.
        self.clock.advance(RULES_PAUSE + DRAFT_SECONDS - 10.0 + 0.1)
        a_state = await self.wait_state(
            a_host,
            lambda s: len(s.get("film_rounds", [])) == 2
            and all(d.get("done") for d in s.get("draft_state", {}).values()),
        )
        a_film_deadline = (
            float(a_state["films_assigned_at"]) + GAME_SECONDS + RULES_PAUSE
        )
        await b_host.sync()
        b_draft = b_host.state["draft_state"]
        self.assertEqual(set(b_draft), {b_host.pid, b_player.pid})
        self.assertTrue(all(not d.get("done") for d in b_draft.values()))
        self.assertNotIn("film_rounds", b_host.state)
        self.assertAlmostEqual(
            float(b_draft[b_host.pid]["deadline"]),
            self.clock.now + 9.9,
            delta=0.05,
        )

        # When room B's own deadline passes it advances too, without shifting
        # room A's film clock.
        self.clock.advance(10.0)
        b_state = await self.wait_state(
            b_host,
            lambda s: len(s.get("film_rounds", [])) == 2
            and all(d.get("done") for d in s.get("draft_state", {}).values()),
        )
        self.assertAlmostEqual(
            float(b_state["films_assigned_at"]) + GAME_SECONDS + RULES_PAUSE,
            self.clock.now + GAME_SECONDS + RULES_PAUSE,
            delta=0.05,
        )
        await a_host.sync()
        self.assertAlmostEqual(
            float(a_host.state["films_assigned_at"]) + GAME_SECONDS + RULES_PAUSE,
            a_film_deadline,
            delta=0.05,
        )
        for participant in a_host.state["participants"]:
            if participant["role"] in ("host", "player"):
                self.assertEqual(participant["films_done"], 0)

    async def test_full_round_one_flow_over_ws(self) -> None:
        host = await self.connect()
        await host.create("Alice")
        code = host.code
        players = [host]
        for name in ["Bob", "Carol", "Dave"]:
            client = await self.connect()
            await client.join(code, name, ROLE_PLAYER)
            players.append(client)
        guest = await self.connect()
        await guest.join(code, "Eve", ROLE_GUEST)

        await host.ok("start", "start_game")
        await host.sync()
        # start_game creates the shared draft clock for every player at once.
        self.assertEqual(set(host.state["draft_state"]), {p.pid for p in players})
        deadlines = {
            pid: float(state["deadline"])
            for pid, state in host.state["draft_state"].items()
        }
        for deadline in deadlines.values():
            self.assertAlmostEqual(
                deadline, self.clock.now + RULES_PAUSE + DRAFT_SECONDS, delta=0.05
            )
        for index, player in enumerate(players):
            await player.ok(f"begin{index}", "begin_draft")
            await player.sync()
            draft = player.state["draft_state"][player.pid]
            self.assertEqual(len(draft["choices"]), 3)
            self.assertEqual(draft["deck"], [])
            self.assertFalse(draft["done"])
            # begin_draft from a late client must not move the shared deadline
            self.assertEqual(float(draft["deadline"]), deadlines[player.pid])
            # other players' draft state is part of the shared snapshot, but
            # choices are only relevant to their owner
            self.assertIn(player.pid, player.state["draft_state"])

        # guests cannot draft
        ack = await guest.cmd("guest_draft", "begin_draft")
        self.assertFalse(ack["ok"])

        # everyone drafts using only their own personal snapshot
        pick_counter = 0
        while True:
            pending = []
            for player in players:
                await player.sync()
                if not player.state["draft_state"][player.pid]["done"]:
                    pending.append(player)
            if not pending:
                break
            for player in pending:
                state = player.state["draft_state"][player.pid]
                actor_id = state["choices"][0]
                pick_counter += 1
                await player.ok(f"pick{pick_counter}", "pick_draft_actor", {"actor_id": actor_id})
                self.assertLess(pick_counter, 100)

        for player in players:
            await player.sync()
            me = [p for p in player.state["participants"] if p["id"] == player.pid][0]
            self.assertTrue(me["drafted"])
            self.assertEqual(len(me["deck"]), 7)
            self.assertEqual(len(set(me["deck"])), 7)

        # the server tick assigns film rounds once all players are drafted
        self.clock.advance(0.05)
        state = await self.wait_state(host, lambda s: len(s.get("film_rounds", [])) == 2)
        self.assertEqual(len(state["film_rounds"]), 2)
        for player in players:
            await player.sync()
            self.assertEqual(len(player.state["film_rounds"]), 2)

        # everyone saves a lineup for both films within the 60s window
        for player in players:
            await player.sync()
            deck = [p for p in player.state["participants"] if p["id"] == player.pid][0]["deck"]
            for round_number in (1, 2):
                film_id = ""
                for pair in player.state["film_rounds"][round_number - 1]["pairs"]:
                    if player.pid in pair["players"]:
                        film_id = pair["film"]
                self.assertTrue(film_id)
                slots = deck[(round_number - 1) * 3:(round_number - 1) * 3 + 3]
                await player.ok(
                    f"progress_{player.pid}_{round_number}",
                    "save_film_progress",
                    {"round": round_number, "slot_ids": slots},
                )
                await player.ok(
                    f"lineup_{player.pid}_{round_number}",
                    "save_film_lineup",
                    {"round": round_number, "film_id": film_id, "actor_ids": slots},
                )
                await player.ok(
                    f"done_{player.pid}_{round_number}",
                    "mark_film_done",
                    {"round": round_number},
                )

        # the tick creates voting once all players are done
        state = await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "voting"
        )
        voting = state["voting"]
        self.assertEqual(len(voting["items"]), 4)
        self.assertEqual(voting["index"], 0)
        self.assertEqual(voting["match_round"], 1)
        self.assertGreater(voting["vote_deadline"], self.clock.now)
        self.assertLessEqual(
            voting["vote_deadline"],
            self.clock.now + RULES_PAUSE + VOTE_SECONDS + 0.5,
        )

        item = voting["items"][0]
        authors = set(item["players"])
        voters = [p for p in players if p.pid not in authors]
        self.assertEqual(len(voters), 2)
        self.assertEqual(len(item["entries"]), 2)
        for entry in item["entries"]:
            self.assertEqual(len(entry["actors"]), 3)
            self.assertIn(entry["player"], authors)

        # authors cannot vote; non-authors and guests can
        author = [p for p in players if p.pid in authors][0]
        ack = await author.cmd("author_vote", "save_vote", {"index": 0, "choice": 0})
        self.assertFalse(ack["ok"])

        voter = voters[0]
        await voter.ok("vote_a", "save_vote", {"index": 0, "choice": 0})
        await voter.sync()
        self.assertEqual(voter.my_votes.get("0"), 0)
        other = voters[1]
        await other.sync()
        self.assertNotIn("0", other.my_votes)
        self.assertNotIn("0", guest.my_votes)

        # duplicate vote is accepted but keeps the original choice
        await voter.ok("vote_a_again", "save_vote", {"index": 0, "choice": 1})
        await voter.sync()
        self.assertEqual(voter.my_votes.get("0"), 0)

        # wrong index / bad choice are rejected
        ack = await other.cmd("vote_wrong_index", "save_vote", {"index": 1, "choice": 0})
        self.assertFalse(ack["ok"])
        ack = await other.cmd("vote_bad_choice", "save_vote", {"index": 0, "choice": 7})
        self.assertFalse(ack["ok"])

        await other.ok("vote_b", "save_vote", {"index": 0, "choice": 0})
        await guest.ok("vote_c", "save_vote", {"index": 0, "choice": 1})

        # all three voters voted -> the tick publishes the results
        state = await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "results"
        )
        result = state["voting"]["results"]["0"]
        self.assertEqual(result["votes"], [2, 1])
        self.assertEqual(result["winner"], 0)
        self.assertEqual(result["voters"], 3)
        self.assertEqual(len(state["voting"]["results"]), 1)

        # after RESULTS_SECONDS the tick advances to the next item
        self.clock.advance(RESULTS_SECONDS + 0.1)
        state = await self.wait_state(
            host,
            lambda s: s.get("voting", {}).get("index") == 1
            and s["voting"]["phase"] == "voting",
        )
        self.assertEqual(state["voting"]["results"]["0"]["votes"], [2, 1])

        # snapshots never contain secret tokens
        await host.sync()
        self.assertNotIn("tokens", host.state)
        self.assertNotIn(host.token, json.dumps(host.state))

    async def test_film_timeout_and_vote_timeout_over_ws(self) -> None:
        host = await self.connect()
        await host.create("Alice")
        code = host.code
        bob = await self.connect()
        await bob.join(code, "Bob", ROLE_PLAYER)
        await host.ok("start", "start_game")
        players = [host, bob]
        for player in players:
            await player.ok("begin", "begin_draft")
            while True:
                await player.sync()
                state = player.state["draft_state"][player.pid]
                if state["done"]:
                    break
                await player.ok("pick", "pick_draft_actor", {"actor_id": state["choices"][0]})
        self.clock.advance(0.05)
        state = await self.wait_state(host, lambda s: len(s.get("film_rounds", [])) == 2)
        assigned_at = state["films_assigned_at"]
        self.assertEqual(assigned_at, self.clock.now)

        # nobody saves lineups: after the fixed window the tick auto-fills them
        self.clock.advance(GAME_SECONDS + RULES_PAUSE + 0.2)
        state = await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "voting"
        )
        for participant in state["participants"]:
            if participant["role"] in ("host", "player"):
                self.assertEqual(participant["films_done"], 2)
        self.assertEqual(len(state["voting"]["items"]), 2)

        # With 2 players every item's pair is both players, so nobody can
        # vote; item 0 is published at the deadline with zero votes.
        item = state["voting"]["items"][0]
        self.assertEqual(set(item["players"]), {host.pid, bob.pid})
        ack = await host.cmd("vote_none", "save_vote", {"index": 0, "choice": 0})
        self.assertFalse(ack["ok"])
        self.clock.advance(RULES_PAUSE + VOTE_SECONDS + 0.1)
        state = await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "results"
        )
        result = state["voting"]["results"]["0"]
        self.assertEqual(result["votes"], [0, 0])
        self.assertEqual(result["winner"], -1)
        self.assertEqual(result["voters"], 0)

        # advance through the second item; voting finishes
        self.clock.advance(RESULTS_SECONDS + 0.1)
        await self.wait_state(
            host,
            lambda s: s.get("voting", {}).get("index") == 1
            and s["voting"]["phase"] == "voting",
        )
        self.clock.advance(VOTE_SECONDS + 0.1)
        await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "results"
        )
        self.clock.advance(RESULTS_SECONDS + 0.1)
        state = await self.wait_state(
            host, lambda s: s.get("voting", {}).get("phase") == "finished"
        )
        self.assertGreater(state["voting"]["finished_at"], 0)

        # round transition happens on the server after ROUND_TRANSITION_DELAY
        self.clock.advance(ROUND_TRANSITION_DELAY + 0.1)
        state = await self.wait_state(host, lambda s: s.get("current_round") == 2)
        self.assertNotIn("voting", state)
        self.assertNotIn("film_rounds", state)
        for participant in state["participants"]:
            self.assertFalse(participant["drafted"])
            self.assertEqual(participant["films_done"], 0)
        self.assertIn("1", state.get("round_history", {}))
        # the new round's draft states are already created by the server
        self.assertEqual(set(state["draft_state"]), {host.pid, bob.pid})
        for draft in state["draft_state"].values():
            self.assertAlmostEqual(
                float(draft["deadline"]),
                self.clock.now + RULES_PAUSE + DRAFT_SECONDS,
                delta=0.05,
            )

        # round 2: draft -> film selection, turns expire automatically
        for player in players:
            await player.ok("begin2", "begin_draft")
            while True:
                await player.sync()
                draft = player.state["draft_state"][player.pid]
                if draft["done"]:
                    break
                await player.ok(
                    "pick2", "pick_draft_actor", {"actor_id": draft["choices"][0]}
                )
        state = await self.wait_state(
            host, lambda s: s.get("film_choice", {}).get("phase") == "choosing"
        )
        choice = state["film_choice"]
        self.assertEqual(len(choice["order"]), 2)
        self.assertEqual(len(choice["remaining"]), 4)
        for turn_index, expected_remaining in enumerate((3, 2)):
            self.clock.advance(
                (RULES_PAUSE + TURN_SECONDS if turn_index == 0 else TURN_SECONDS) + 0.1
            )
            state = await self.wait_state(
                host,
                lambda s, n=expected_remaining: len(s.get("film_choice", {}).get("remaining", []))
                == n,
            )
        state = await self.wait_state(
            host,
            lambda s: s.get("film_choice", {}).get("phase") == "finished"
            and len(s.get("film_rounds", [])) == 2,
        )
        self.assertTrue(all(event["auto"] for event in state["film_choice"]["excluded"]))
        assigned = {
            pair["film"] for rnd in state["film_rounds"] for pair in rnd["pairs"]
        }
        self.assertEqual(assigned, set(state["film_choice"]["remaining"]))


class StaticRoutesTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        import httpx

        self.client = httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app_module.app),
            base_url="http://testserver",
        )

    async def asyncTearDown(self) -> None:
        await self.client.aclose()

    async def test_room_url_serves_godot_client(self) -> None:
        self.assertTrue(app_module.WEB_DIR.is_dir(), "web_build must exist for this test")
        index_path = app_module.WEB_DIR / "index.html"
        expected = index_path.read_text(encoding="utf-8")
        client = self.client

        response = await client.get("/ABCD")
        self.assertEqual(response.status_code, 200)
        self.assertIn("text/html", response.headers.get("content-type", ""))
        self.assertEqual(response.headers.get("cache-control"), "no-cache")
        self.assertEqual(response.text, expected)

        response = await client.get("/ABCD", headers={"Accept-Encoding": "gzip"})
        self.assertEqual(response.status_code, 200)
        if (app_module.WEB_DIR / "index.html.gz").is_file():
            self.assertEqual(response.headers.get("content-encoding"), "gzip")
            self.assertIn("Accept-Encoding", response.headers.get("vary", ""))
        self.assertEqual(response.text, expected)

        response = await client.head("/ABCD")
        self.assertEqual(response.status_code, 200)

        response = await client.get("/ABCD/", follow_redirects=False)
        self.assertEqual(response.status_code, 308)
        self.assertEqual(response.headers.get("location"), "/ABCD")

        response = await client.get("/abcd?x=1", follow_redirects=False)
        self.assertEqual(response.status_code, 308)
        self.assertEqual(response.headers.get("location"), "/ABCD?x=1")

        response = await client.get("/ABCD/?x=1", follow_redirects=False)
        self.assertEqual(response.status_code, 308)
        self.assertEqual(response.headers.get("location"), "/ABCD?x=1")

        # Valid-shaped links open the client even when the room is not in
        # memory; the client prefills the code and lets the player try.
        self.assertEqual((await client.get("/ZZZZ")).status_code, 200)
        for bad_path in ("/ABC", "/ABCDE", "/ABCD/extra"):
            self.assertEqual((await client.get(bad_path)).status_code, 404, bad_path)

    async def test_room_url_query_alias_serves_root(self) -> None:
        response = await self.client.get("/?room=ABCD")
        self.assertEqual(response.status_code, 200)
        self.assertIn("GODOT_CONFIG", response.text)


class CleanupTest(unittest.TestCase):
    def test_room_ttl_and_connection_protection(self) -> None:
        from server.app import GameServer
        from server.catalog import Catalog

        clock = FakeClock()
        server = GameServer(catalog=Catalog.load(), clock=clock, room_ttl=10.0, max_rooms=3)

        result, _ = server.create_room("Alice", "ru")
        room, host_id, token = result
        clock.advance(5.0)
        server._cleanup(clock.now)
        self.assertIn(room.code, server.rooms)

        # a connected room is never expired, however long it stays idle
        conn = server.connect(None)
        server.bind(conn, room, host_id)
        clock.advance(100.0)
        server._cleanup(clock.now)
        self.assertIn(room.code, server.rooms)

        # after the last socket detaches the TTL starts counting from then
        server.disconnect(conn)
        clock.advance(9.9)
        server._cleanup(clock.now)
        self.assertIn(room.code, server.rooms)
        clock.advance(0.2)
        server._cleanup(clock.now)
        self.assertNotIn(room.code, server.rooms)
        self.assertIsNone(server.resume(room.code, token)[0])

        # max_rooms: creating beyond the limit evicts the oldest idle room
        codes = []
        for index in range(3):
            result, error = server.create_room(f"P{index}", "ru")
            self.assertIsNotNone(result, error)
            codes.append(result[0].code)
            clock.advance(1.0)
        result, error = server.create_room("Overflow", "ru")
        self.assertIsNotNone(result, error)
        self.assertEqual(len(server.rooms), 3)
        self.assertNotIn(codes[0], server.rooms)
        self.assertIn(result[0].code, server.rooms)


if __name__ == "__main__":
    unittest.main()

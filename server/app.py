"""FastAPI application for My Movie: WebSocket game server + Godot Web hosting.

Run locally:
    python -m uvicorn server.app:app --host 127.0.0.1 --port 8000

Endpoints:
    GET  /healthz  - liveness / readiness probe
    WS   /ws       - game protocol (JSON messages)
    GET  /         - Godot Web export from web_build/ (when present)
"""
from __future__ import annotations

import asyncio
import copy
import json
import logging
import mimetypes
import os
import random
import stat
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Optional

import anyio
import anyio.to_thread
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles
from starlette.datastructures import Headers
from starlette.responses import FileResponse, RedirectResponse, Response
from starlette.staticfiles import NotModifiedResponse

from .catalog import PROJECT_ROOT, Catalog
from .game import (
    CODE_CHARS,
    CODE_LENGTH,
    MAX_GUESTS,
    MAX_PLAYERS,
    ROLE_GUEST,
    ROLE_HOST,
    ROLE_PLAYER,
    Room,
    is_valid_code,
    normalize_code,
)

logger = logging.getLogger("my_movie_server")

ROOM_TTL_SECONDS = 3 * 3600
MAX_ROOMS = 1000
TICK_INTERVAL = 0.1
MESSAGE_BURST = 150
MESSAGE_BURST_WINDOW = 5.0
JOIN_ATTEMPT_BURST = 30
JOIN_ATTEMPT_WINDOW = 10.0

WEB_DIR = Path(os.environ.get("MY_MOVIE_WEB_DIR", str(PROJECT_ROOT / "web_build")))

GZIP_STATIC_EXTENSIONS = (".html", ".js", ".wasm", ".json", ".css", ".svg")


def _accepts_gzip(scope: dict) -> bool:
    header = Headers(scope=scope).get("accept-encoding", "")
    for item in header.split(","):
        parts = item.strip().split(";")
        coding = parts[0].strip().lower()
        if coding not in ("gzip", "*"):
            continue
        quality = 1.0
        for param in parts[1:]:
            param = param.strip()
            if param.startswith("q="):
                try:
                    quality = float(param[2:])
                except ValueError:
                    quality = 0.0
        if quality > 0.0:
            return True
    return False


def _room_code_from_path(raw_path: str) -> Optional[tuple[str, bool]]:
    """Parse ``/CODE`` (or ``/code/``) room links.

    Returns ``(normalized_code, needs_redirect)`` for valid room paths and
    ``None`` for everything else, including invalid room-like paths.
    """
    if not raw_path.startswith("/"):
        return None
    body = raw_path[1:]
    trailing_slash = body.endswith("/")
    if trailing_slash:
        body = body[:-1]
    if not body or "/" in body:
        return None
    code = normalize_code(body)
    if not is_valid_code(code):
        return None
    return code, trailing_slash or body != code


class PrecompressedStaticFiles(StaticFiles):
    """Serve precompressed ``*.gz`` twins with Cache-Control/ETag support.

    Godot's web export is mostly ``index.wasm`` + ``index.pck``. The wasm
    binary compresses ~4x with gzip, while serving it uncompressed is slow on
    Render's free tier. The build step writes deterministic ``*.gz`` files
    next to the originals; this class negotiates them via Accept-Encoding and
    adds ``Cache-Control: no-cache`` so browsers revalidate with ETag (304)
    instead of re-downloading ~110 MB on every visit.

    Single-segment room URLs (``/ABCD``) also serve the Godot web client so
    every game has its own shareable address without a separate SPA server.
    """

    async def _get_file(self, path: str, candidate: str, scope: dict) -> Response:
        if candidate.endswith(GZIP_STATIC_EXTENSIONS) and _accepts_gzip(scope):
            gz_path = candidate + ".gz"
            full_path, stat_result = await anyio.to_thread.run_sync(self.lookup_path, gz_path)
            if stat_result is not None and stat.S_ISREG(stat_result.st_mode):
                media_type = mimetypes.guess_type(candidate)[0]
                response = FileResponse(
                    full_path,
                    media_type=media_type,
                    stat_result=stat_result,
                )
                response.headers["Content-Encoding"] = "gzip"
                response.headers["Vary"] = "Accept-Encoding"
                response.headers["Cache-Control"] = "no-cache"
                request_headers = Headers(scope=scope)
                if self.is_not_modified(response.headers, request_headers):
                    return NotModifiedResponse(response.headers)
                return response
        return await super().get_response(path, scope)

    async def get_response(self, path: str, scope: dict) -> Response:
        if scope.get("method") not in ("GET", "HEAD"):
            return await super().get_response(path, scope)
        raw_path = str(scope.get("path", ""))
        room = _room_code_from_path(raw_path)
        if room is not None:
            code, needs_redirect = room
            if needs_redirect:
                query = scope.get("query_string", b"")
                target = "/" + code
                if query:
                    target += "?" + query.decode("latin-1")
                return RedirectResponse(target, status_code=308)
            return await self._get_file("index.html", "index.html", scope)
        candidate = "index.html" if path in ("", ".") else path
        return await self._get_file(path, candidate, scope)

    def file_response(self, full_path, stat_result, scope, status_code: int = 200) -> Response:
        response = super().file_response(full_path, stat_result, scope, status_code)
        if "cache-control" not in response.headers:
            response.headers["Cache-Control"] = "no-cache"
        if str(full_path).endswith(GZIP_STATIC_EXTENSIONS) and "vary" not in response.headers:
            response.headers["Vary"] = "Accept-Encoding"
        return response


class Connection:
    def __init__(self, websocket: WebSocket):
        self.websocket = websocket
        self.code: Optional[str] = None
        self.participant_id: Optional[str] = None
        self.message_times: list[float] = []
        self.join_attempt_times: list[float] = []

    async def send_text(self, text: str) -> None:
        try:
            await self.websocket.send_text(text)
        except Exception:
            pass

    async def send_json(self, payload: dict) -> None:
        await self.send_text(json.dumps(payload, ensure_ascii=False))


class GameServer:
    """Rooms + connected sockets + tick loop."""

    def __init__(
        self,
        catalog: Optional[Catalog] = None,
        clock=time.time,
        rng: Optional[random.Random] = None,
        room_ttl: float = ROOM_TTL_SECONDS,
        max_rooms: int = MAX_ROOMS,
    ):
        self.catalog = catalog or Catalog.load()
        self.clock = clock
        self.rng = rng or random.Random()
        self.room_ttl = room_ttl
        self.max_rooms = max_rooms
        self.rooms: dict[str, Room] = {}
        self.room_connections: dict[str, set[Connection]] = {}
        self.connections: set[Connection] = set()
        self._tick_task: Optional[asyncio.Task] = None

    # -- room lifecycle -----------------------------------------------------

    def _generate_code(self) -> str:
        return "".join(self.rng.choice(CODE_CHARS) for _ in range(CODE_LENGTH))

    def create_room(self, name: Any, language: Any) -> tuple[Optional[tuple[Room, str, str]], Optional[dict]]:
        name_text = str(name or "").strip()
        if not name_text:
            return None, {"key": "reg_err_name_required", "args": []}
        now = self.clock()
        if len(self.rooms) >= self.max_rooms:
            self._cleanup(now, force=True)
        code = ""
        for _ in range(500):
            candidate = self._generate_code()
            if candidate not in self.rooms:
                code = candidate
                break
        if not code:
            return None, {"key": "reg_err_create_failed", "args": []}
        room = Room(code, name_text, language, now, self.catalog, rng=self.rng)
        owner_id = str(room.data["participants"][0]["id"])
        token = room.issue_token(owner_id)
        self.rooms[code] = room
        self.room_connections.setdefault(code, set())
        return (room, owner_id, token), None

    def _join_error(self, room: Room, role: str) -> dict:
        is_player = role == ROLE_PLAYER
        players_full = room.players_count() >= MAX_PLAYERS
        guests_full = room.guests_count() >= MAX_GUESTS
        started = room.data.get("started") is True
        if is_player and started:
            if guests_full:
                return {"key": "reg_err_started_guests_full", "args": [MAX_GUESTS]}
            return {"key": "reg_err_started_can_spectate", "args": []}
        if is_player and players_full:
            if guests_full:
                return {"key": "reg_err_players_and_guests_full", "args": [MAX_PLAYERS, MAX_GUESTS]}
            return {"key": "reg_err_players_full_can_spectate", "args": [MAX_PLAYERS]}
        if not is_player and guests_full:
            if not started and not players_full:
                return {"key": "reg_err_guests_full_can_play", "args": [MAX_GUESTS]}
            return {"key": "reg_err_guests_full", "args": [MAX_GUESTS]}
        return {"key": "reg_err_join_failed", "args": []}

    def join_room(
        self, code_raw: Any, name: Any, role_raw: Any
    ) -> tuple[Optional[tuple[Room, str, str]], Optional[dict]]:
        name_text = str(name or "").strip()
        role = str(role_raw or "")
        if not name_text:
            return None, {"key": "reg_err_name_required", "args": []}
        if role not in (ROLE_PLAYER, ROLE_GUEST):
            return None, {"key": "reg_err_join_failed", "args": []}
        code = normalize_code(code_raw)
        if not code:
            return None, {"key": "reg_err_code_required", "args": []}
        room = self.rooms.get(code) if is_valid_code(code) else None
        if room is None:
            return None, {"key": "reg_err_game_not_found", "args": []}
        now = self.clock()
        participant_id = room.join(name_text, role, now)
        if not participant_id:
            return None, self._join_error(room, role)
        token = room.issue_token(participant_id)
        room.last_activity = now
        room.rev += 1
        self.room_connections.setdefault(room.code, set())
        return (room, participant_id, token), None

    def resume(self, code_raw: Any, token: Any) -> tuple[Optional[tuple[Room, str, str]], Optional[dict]]:
        code = normalize_code(code_raw)
        room = self.rooms.get(code) if is_valid_code(code) else None
        if room is None:
            return None, {"key": "session_expired", "args": []}
        participant_id = room.participant_by_token(str(token or ""))
        if not participant_id:
            return None, {"key": "session_expired", "args": []}
        room.last_activity = self.clock()
        return (room, participant_id, str(token)), None

    def remove_room(self, code: str) -> None:
        room = self.rooms.pop(code, None)
        conns = self.room_connections.pop(code, set())
        for conn in conns:
            if conn.code == code:
                conn.code = None
                conn.participant_id = None
        if room is not None:
            room.last_activity = 0.0

    def _cleanup(self, now: float, force: bool = False) -> None:
        expired = [
            code
            for code, room in self.rooms.items()
            if not self.room_connections.get(code) and now - room.last_activity >= self.room_ttl
        ]
        for code in expired:
            self.remove_room(code)
        if force and len(self.rooms) >= self.max_rooms:
            # Drop rooms without listeners, oldest activity first.
            idle = sorted(
                (code for code, room in self.rooms.items() if not self.room_connections.get(code)),
                key=lambda code: self.rooms[code].last_activity,
            )
            while idle and len(self.rooms) >= self.max_rooms:
                self.remove_room(idle.pop(0))

    # -- connections --------------------------------------------------------

    def bind(self, conn: Connection, room: Room, participant_id: str) -> None:
        self.detach(conn)
        conn.code = room.code
        conn.participant_id = participant_id
        self.room_connections.setdefault(room.code, set()).add(conn)
        room.set_participant_online(participant_id, True)

    def detach(self, conn: Connection) -> None:
        code = conn.code
        participant_id = conn.participant_id
        if code is not None:
            conns = self.room_connections.get(code)
            if conns is not None:
                conns.discard(conn)
                room = self.rooms.get(code)
                if room is not None:
                    if participant_id:
                        still_online = any(
                            other.participant_id == participant_id for other in conns
                        )
                        if not still_online:
                            room.set_participant_online(participant_id, False)
                    if not conns:
                        # Start the empty-room TTL from the moment the last
                        # player disconnects, even if the room was created or
                        # had its last state change a long time ago.
                        room.last_activity = self.clock()
        conn.code = None
        conn.participant_id = None

    def connect(self, websocket: WebSocket) -> Connection:
        conn = Connection(websocket)
        self.connections.add(conn)
        return conn

    def disconnect(self, conn: Connection) -> None:
        self.detach(conn)
        self.connections.discard(conn)

    # -- payloads -----------------------------------------------------------

    def _joined_payload(self, room: Room, participant_id: str, token: str) -> dict:
        participant = room._participant(participant_id)
        return {
            "type": "joined",
            "code": room.code,
            "participant_id": participant_id,
            "token": token,
            "role": str(participant.get("role", "")),
            "name": str(participant.get("name", "")),
            "language": room.data.get("language", "ru"),
            "rev": room.rev,
            "state": copy.deepcopy(room.data),
            "my_votes": room.my_votes(participant_id),
            "server_time": self.clock(),
        }

    async def broadcast_state(self, room: Room, skip: Optional[Connection] = None) -> None:
        conns = [
            conn
            for conn in self.room_connections.get(room.code, set())
            if conn.participant_id and conn is not skip
        ]
        if not conns:
            return
        state = copy.deepcopy(room.data)
        rev = room.rev
        server_time = self.clock()
        outgoing: list[tuple[Connection, str]] = []
        for conn in conns:
            payload = {
                "type": "state",
                "code": room.code,
                "rev": rev,
                "state": state,
                "my_votes": room.my_votes(conn.participant_id or ""),
                "server_time": server_time,
            }
            outgoing.append((conn, json.dumps(payload, ensure_ascii=False)))
        for conn, text in outgoing:
            await conn.send_text(text)

    async def _send_error(self, conn: Connection, error: dict) -> None:
        await conn.send_json({"type": "error", "key": error.get("key", "error"), "args": error.get("args", [])})

    # -- message handling ---------------------------------------------------

    def _is_flooding(self, conn: Connection, now: float) -> bool:
        conn.message_times = [t for t in conn.message_times if now - t <= MESSAGE_BURST_WINDOW]
        conn.message_times.append(now)
        return len(conn.message_times) > MESSAGE_BURST

    def _is_spamming_joins(self, conn: Connection, now: float) -> bool:
        conn.join_attempt_times = [t for t in conn.join_attempt_times if now - t <= JOIN_ATTEMPT_WINDOW]
        conn.join_attempt_times.append(now)
        return len(conn.join_attempt_times) > JOIN_ATTEMPT_BURST

    async def handle_raw(self, conn: Connection, raw: str) -> None:
        now = self.clock()
        if self._is_flooding(conn, now):
            return
        try:
            msg = json.loads(raw)
        except (TypeError, ValueError):
            return
        if not isinstance(msg, dict):
            return
        msg_type = msg.get("type")
        if msg_type == "ping":
            await conn.send_json({"type": "pong", "server_time": self.clock()})
            return
        if msg_type == "create":
            if self._is_spamming_joins(conn, now):
                await self._send_error(conn, {"key": "rate_limited", "args": []})
                return
            result, error = self.create_room(msg.get("name"), msg.get("lang", "ru"))
            if result is None:
                await self._send_error(conn, error or {"key": "reg_err_create_failed", "args": []})
                return
            room, participant_id, token = result
            self.bind(conn, room, participant_id)
            await conn.send_json(self._joined_payload(room, participant_id, token))
            await self.broadcast_state(room, skip=conn)
            return
        if msg_type == "join":
            if self._is_spamming_joins(conn, now):
                await self._send_error(conn, {"key": "rate_limited", "args": []})
                return
            result, error = self.join_room(msg.get("code"), msg.get("name"), msg.get("role"))
            if result is None:
                await self._send_error(conn, error or {"key": "reg_err_join_failed", "args": []})
                return
            room, participant_id, token = result
            self.bind(conn, room, participant_id)
            await conn.send_json(self._joined_payload(room, participant_id, token))
            await self.broadcast_state(room, skip=conn)
            return
        if msg_type == "resume":
            result, error = self.resume(msg.get("code"), msg.get("token"))
            if result is None:
                await self._send_error(conn, error or {"key": "session_expired", "args": []})
                return
            room, participant_id, token = result
            self.bind(conn, room, participant_id)
            await conn.send_json(self._joined_payload(room, participant_id, token))
            await self.broadcast_state(room, skip=conn)
            return
        if msg_type == "leave":
            room = self.rooms.get(conn.code or "")
            self.detach(conn)
            if room is not None:
                await self.broadcast_state(room)
            return
        if msg_type == "cmd":
            await self.handle_command(conn, msg)
            return

    async def handle_command(self, conn: Connection, msg: dict) -> None:
        cmd_id = msg.get("id")
        room = self.rooms.get(conn.code or "")
        if room is None or not conn.participant_id:
            await conn.send_json({"type": "ack", "id": cmd_id, "ok": False, "error": "not_in_room"})
            return
        cmd = str(msg.get("cmd", ""))
        args = msg.get("args") if isinstance(msg.get("args"), dict) else {}
        before_rev = room.rev
        try:
            ok, error = room.apply_command(conn.participant_id, cmd, args, self.clock())
        except Exception:  # never let a bad command kill the socket loop
            logger.exception("command %s failed", cmd)
            ok, error = False, "bad_request"
        if room.rev != before_rev:
            await self.broadcast_state(room)
        await conn.send_json(
            {"type": "ack", "id": cmd_id, "ok": ok, "error": error, "rev": room.rev}
        )

    # -- server ticks -------------------------------------------------------

    async def tick_once(self) -> None:
        now = self.clock()
        changed: list[Room] = []
        for room in list(self.rooms.values()):
            try:
                if room.tick(now):
                    changed.append(room)
            except Exception:
                logger.exception("tick failed for room %s", room.code)
        for room in changed:
            await self.broadcast_state(room)
        self._cleanup(now)

    def start_ticks(self) -> None:
        if self._tick_task is None or self._tick_task.done():
            self._tick_task = asyncio.create_task(self._tick_loop())

    async def stop_ticks(self) -> None:
        task = self._tick_task
        self._tick_task = None
        if task is not None:
            task.cancel()
            try:
                await task
            except (asyncio.CancelledError, Exception):
                pass

    async def _tick_loop(self) -> None:
        while True:
            await asyncio.sleep(TICK_INTERVAL)
            try:
                await self.tick_once()
            except asyncio.CancelledError:
                raise
            except Exception:
                logger.exception("tick loop error")

    def health(self) -> dict:
        return {
            "status": "ok",
            "rooms": len(self.rooms),
            "connections": len(self.connections),
            "server_time": self.clock(),
        }


# Module-level server instance (one per process).
server = GameServer()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    server.start_ticks()
    try:
        yield
    finally:
        await server.stop_ticks()


app = FastAPI(title="My Movie Server", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET"],
    allow_headers=["*"],
)


@app.get("/healthz")
async def healthz():
    return JSONResponse(server.health())


@app.websocket("/ws")
async def websocket_endpoint(websocket: WebSocket):
    await websocket.accept()
    conn = server.connect(websocket)
    try:
        while True:
            raw = await websocket.receive_text()
            await server.handle_raw(conn, raw)
    except WebSocketDisconnect:
        pass
    except Exception:
        logger.debug("websocket closed with error", exc_info=True)
    finally:
        server.disconnect(conn)


if WEB_DIR.is_dir():
    app.mount("/", PrecompressedStaticFiles(directory=str(WEB_DIR), html=True), name="web")
else:

    @app.get("/")
    async def index_info():
        return JSONResponse(
            {
                "name": "My Movie Server",
                "status": "ok",
                "web_build": False,
                "hint": "Build the Godot Web export into web_build/ to serve the game here.",
            }
        )


def main() -> None:
    import uvicorn

    host = os.environ.get("HOST", "0.0.0.0")
    port = int(os.environ.get("PORT", "8000"))
    uvicorn.run("server.app:app", host=host, port=port, log_level="info")


if __name__ == "__main__":
    main()

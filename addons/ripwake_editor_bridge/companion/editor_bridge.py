"""Ripwake Editor Bridge, the part outside Godot: an MCP server and a command line.

It needs Python 3.10 or later and nothing else. Every command takes --project PATH, the
folder that holds project.godot.

    install   Copy the editor plugin into the project and print the settings for an assistant.
    doctor    Check the files, the key and the port. Works with the editor closed.
    ping      Ask the open editor for an answer.
    call      Run one tool, for example:
              call editor_set_transform --project PATH node_path=Box "position=[0, 1, 0]"
    serve     Run the MCP server. Assistants start this themselves.

After install, switch the plugin on in Godot: Project > Project Settings > Addons > Plugins >
Ripwake Editor Bridge.

The companion talks to the plugin on this PC only (127.0.0.1). Both prove to each other that
they know the key in the project's .godot folder. The key itself is never sent.

Port: --port, else RIPWAKE_EDITOR_BRIDGE_PORT, else ripwake/editor_bridge/port in
project.godot, else 8778.
"""
from __future__ import annotations

import argparse
import contextlib
import difflib
import errno
import hashlib
import hmac
import json
import os
import queue
import re
import secrets
import shutil
import socket
import stat
import struct
import sys
import threading
import time
from pathlib import Path
from typing import IO, Any, Callable, Iterable, Iterator

from rt_output import safe_output

ADDON_NAME = "ripwake_editor_bridge"
_EMBEDDED_ADDON = Path(__file__).resolve().parent.parent
_REPO_ADDON = Path(__file__).resolve().parent / "editor_bridge" / "addons" / ADDON_NAME
ADDON_SOURCE = _REPO_ADDON if (_REPO_ADDON / "plugin.cfg").is_file() else _EMBEDDED_ADDON
ADDON_CORE_FILES = ("plugin.cfg", "editor_bridge.gd")
SERVER_INFO = {"name": "ripwake-editor-bridge", "version": "2.0.0"}
MCP_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")

HELLO = "ripwake-editor-bridge"
HELLO_VERSION = 2
DEFAULT_PORT = 8778
PORT_ENV = "RIPWAKE_EDITOR_BRIDGE_PORT"
TOKEN_FILE = Path(".godot") / "ripwake_editor_bridge.token"
MAX_TOKEN_BYTES = 4096
MAX_REQUEST_BYTES = 1_000_000
MAX_REPLY_BYTES = 32_000_000
# How long the editor may take to finish something after it has started it.
FINISH_SECONDS = 45.0

MENU = "Project > Project Settings > Addons > Plugins"
TOKEN_RECOVERY = (
    "The bridge key of this project (.godot/ripwake_editor_bridge.token) is missing or damaged. "
    "Run install for this project again: it makes a new key if there is none. If the file exists but is "
    "damaged, close Godot and move that one file away first."
)
CACHE_LINK = (
    "The folder .godot of this project is a folder link. The bridge does not keep its key behind a link. Make "
    ".godot an ordinary folder (Godot fills it again by itself), then run install for this project."
)
PORT_HELP = (
    "The port must be a number from 1 to 65535. It is taken from --port, else from the environment variable "
    f"{PORT_ENV}, else from the setting ripwake/editor_bridge/port in project.godot, else it is {DEFAULT_PORT}."
)
LINK_RULE = "The bridge does not follow folder links, because they can lead out of the project."
INSTRUCTIONS = (
    "These tools work on the scene that is in front in the Godot editor on this PC. A person may be working in "
    "the same editor. Start with editor_ping. scene_read_tscn with the path res:// lists the files of the project. "
    "Before your first change, open the scene that you mean with editor_open_scene, or look at the one in front with "
    "editor_get_scene_tree and read the answer. "
    "Every change is one undo step. ok: true means that the result was checked; ok: false means that nothing was "
    "changed, unless the text says otherwise. A note tells you what others have changed in the scene since your last "
    "call. When a person brings another scene to the front, or a scene could "
    "not be opened, your next change is refused until you have looked at the scene in front with "
    "editor_get_scene_tree. Just after a person's Ctrl+Z, new steps wait for up to half a minute, so that the person can "
    "bring back what was undone. Save with editor_save_scene when a piece of work is done. "
    "These tools cannot attach a script, rename a node, move it to another parent or put it in a group: tell the "
    "person what to do there, and when."
)
# Methods that change the scene in front, and those that show which scene that is and what it holds.
CHANGES = (
    "set_node_transform", "set_node_property", "instance_scene", "add_node", "delete_node", "duplicate_node",
    "save_scene", "undo", "redo",
)
LOOKS = ("get_open_scene_tree", "get_selection")
# An assistant may send several calls in one message. A call that comes within this time after an answer was
# decided before that answer could be read.
READING_SECONDS = 0.25


# --- The key, the port and the add-on files ---------------------------------------------

def _linked(path: Path) -> bool:
    """True for a symbolic link or a Windows junction, also a broken one. Files that OneDrive keeps are no links."""
    try:
        meta = path.lstat()
    except FileNotFoundError:
        return False
    junction = getattr(stat, "IO_REPARSE_TAG_MOUNT_POINT", None)
    return stat.S_ISLNK(meta.st_mode) or (junction is not None and getattr(meta, "st_reparse_tag", 0) == junction)


def _read_token(path: Path) -> str | None:
    """Keep byte limits and ASCII edge whitespace in sync with the editor."""
    try:
        if _linked(path.parent) or _linked(path) or not path.is_file():
            return None
        with path.open("rb") as stream:
            raw = stream.read(MAX_TOKEN_BYTES + 1)
    except OSError:
        return None
    value = raw.strip()
    if len(raw) > MAX_TOKEN_BYTES or not re.fullmatch(rb"[0-9a-fA-F]{64}", value):
        return None
    return value.decode("ascii")


def _key_problem(project: Path) -> str:
    return CACHE_LINK if _linked((project / TOKEN_FILE).parent) else TOKEN_RECOVERY


def valid_token(path: Path) -> bool:
    return _read_token(path) is not None


def _same_file(expected: Path, installed: Path) -> bool:
    if _linked(installed) or not installed.is_file() or not expected.is_file():
        return False
    data = installed.read_bytes()
    return bool(data) and data == expected.read_bytes()


def _core_matches(dest: Path) -> bool:
    try:
        return not _linked(dest.parent) and not _linked(dest) and all(
            _same_file(ADDON_SOURCE / name, dest / name) for name in ADDON_CORE_FILES
        )
    except OSError:
        return False


def _installed_version(dest: Path) -> str:
    try:
        text = (dest / "plugin.cfg").read_text("utf-8", errors="replace")
        found = re.search(r'^version\s*=\s*"([^"]*)"', text, re.M)
    except OSError:
        return ""
    return found.group(1) if found else ""


def _setting(project: Path, section: str, key: str) -> str | None:
    """The text after "key=" in one section of project.godot, or None."""
    try:
        text = (project / "project.godot").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    part = re.search(rf"^\[{re.escape(section)}\]\s*$(.*?)(?=^\[|\Z)", text, re.M | re.S)
    row = re.search(rf"^{re.escape(key)}\s*=\s*([^\r\n]*)$", part.group(1), re.M) if part else None
    return row.group(1).strip() if row else None


def _plugin_enabled(project: Path) -> bool:
    return f"res://addons/{ADDON_NAME}/plugin.cfg" in (_setting(project, "editor_plugins", "enabled") or "")


def resolve_port(project: Path, cli_port: int | None = None) -> int:
    """Pick the port from the command line, the environment or the project setting. 0 means that it is unusable."""
    if cli_port is not None:
        return cli_port
    value: str | None = os.environ.get(PORT_ENV, "").strip()
    if not value:
        value = _setting(project, "ripwake", "editor_bridge/port")
        if value is None:
            return DEFAULT_PORT
        value = value.strip('"').strip()
    return int(value) if re.fullmatch(r"[0-9]{1,5}", value) else 0


# --- Talking to the editor --------------------------------------------------------------

def _loads(text: str) -> Any:
    """Read JSON as Godot writes it: control characters as they are, and a vertical tab as \\v."""
    return json.loads(re.sub(r"(?<!\\)((?:\\\\)*)\\v", r"\1\\u000b", text), strict=False)


def _proof(key: str, *parts: str) -> str:
    return hmac.new(key.encode("ascii"), "|".join(parts).encode("utf-8", "replace"), hashlib.sha256).hexdigest()


def _project_mark(nonce: str, project: str) -> str:
    """The same value the editor sends for its project, so that two projects can be told apart."""
    path = project.replace("\\", "/").rstrip("/")
    if os.name == "nt":
        path = path.lower()
    return hashlib.sha256(f"{nonce}|{path}".encode("utf-8", "replace")).hexdigest()


def _same_folder(a: str, b: Path) -> bool:
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False


class _Withdrawn(Exception):
    """The assistant does not want the answer any more."""


# Each connection needs a free number. The system keeps a number for up to two minutes after its connection was closed,
# and some program may have used them all. Then nothing was sent yet, and another try can work.
NO_FREE_NUMBER = (errno.EADDRINUSE, errno.EADDRNOTAVAIL, errno.ENOBUFS)


def _give_back(sock: socket.socket) -> None:
    """Everything was said. Closing without a farewell gives the number of the connection back at once."""
    with contextlib.suppress(OSError):
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("hh" if os.name == "nt" else "ii", 1, 0))


class _Talk:
    """Lines of JSON over one connection. Every wait has an end."""

    def __init__(self, sock: socket.socket) -> None:
        self.sock = sock
        self.rest = bytearray()

    def say(self, message: dict[str, Any], until: float) -> None:
        self.sock.settimeout(max(0.05, until - time.monotonic()))
        self.sock.sendall((json.dumps(message) + "\n").encode("ascii"))

    def hear(self, until: float, stop: threading.Event | None = None) -> dict[str, Any]:
        while (end := self.rest.find(b"\n")) < 0:
            left = until - time.monotonic()
            if left <= 0:
                raise TimeoutError
            self.sock.settimeout(left if stop is None else min(left, 0.1))
            try:
                chunk = self.sock.recv(262144)
            except TimeoutError:
                if stop is not None and stop.is_set():
                    raise _Withdrawn from None
                continue
            if not chunk:
                raise ConnectionError("closed")
            self.rest += chunk
            if len(self.rest) > MAX_REPLY_BYTES:
                raise ValueError("too long")
        line = bytes(self.rest[:end])
        del self.rest[: end + 1]
        message = _loads(line.decode("utf-8"))
        if not isinstance(message, dict):
            raise ValueError("not an object")
        return message


def _no(text: str) -> dict[str, Any]:
    return {"ok": False, "error": text}


class _Workplace:
    """Which scene the assistant works on, as far as it can know. Its changes go to that scene and to no other."""

    def __init__(self) -> None:
        self.scene: dict[str, Any] = {}
        self._before: dict[str, Any] = {}  # the scene before the last look
        self.known_from = 0.0  # calls that came earlier were decided before that look
        self.careful = False  # in a conversation nothing is changed before the assistant has seen a scene
        self._missing = ""  # what the assistant counts on, but did not get
        self._not_opened = ""  # the scene that it wanted, if that is known
        self._looked_from = 0.0
        self.told: dict[str, int] = {}  # scene id -> number of the newest undo step the assistant has heard of

    def expected(self, came: float) -> dict[str, Any]:
        return self.scene if came >= self.known_from else self._before

    def missed(self, what: str, wanted: str = "") -> None:
        """A step was not done, and the calls after it may have been decided as if it had been: a scene was not
        opened, or there is no such tool. They must not change the scene that happens to be in front."""
        self._missing, self._not_opened, self._looked_from = what, wanted, float("inf")

    def refusal(self, method: str, came: float) -> str:
        """Why a change must not run now, or an empty text."""
        if method not in CHANGES:
            return ""
        if self._missing and came < self._looked_from:
            here = self._name(self.scene) if self.scene else "another scene"
            return (
                f"{self._missing}, and {here} is still in front. Nothing was changed. Open the "
                "right scene with editor_open_scene. Or look at this one with editor_get_scene_tree, read the "
                "answer, and go on here."
            )
        self._missing = ""
        if not self.careful or self.expected(came):
            return ""
        if self.scene:
            return (
                f"This call came together with your first look at {self._name(self.scene)}, so it was decided before "
                "you could read the answer. Nothing was changed. Send it again if it is still right."
            )
        return (
            "You have not seen yet which scene is in front in the editor, and a person may be working in it. Nothing "
            "was changed. Call editor_get_scene_tree, or open the scene you mean with editor_open_scene. Then send "
            "this again."
        )

    def learn(
        self, method: str, args: dict[str, Any], ok: bool, scene: dict[str, Any] | None, fate: str = ""
    ) -> str:
        """Takes in what the editor says about the scene in front; None means that the call did not reach it. fate
        is what has become of the scene before: "closed" or "loaded again". Returns a note for the assistant."""
        now = time.monotonic()
        if scene and "id" in scene and "step" in scene:
            self.told.pop(scene["id"], None)
            self.told[scene["id"]] = scene["step"]
            while len(self.told) > 40:
                self.told.pop(next(iter(self.told)))
        lost = f"{self._name(self.scene)} was {fate or 'closed'}. What had not been saved in it is lost."
        if method == "open_scene":
            wanted = "res://" + str(args.get("scene_path", "")).strip().replace("\\", "/").removeprefix("res://")
            if ok or scene is None:
                # Not reached: the changes that follow are still meant for the wanted scene. Should the editor be
                # back by then, it takes them only if that scene is in front.
                self.scene = self._before = scene or {"path": wanted}
                self._missing = self._not_opened = ""
            elif wanted != self.scene.get("path"):
                self.missed(f"{wanted} was not opened", wanted)
            return ""
        if not scene:
            return lost + " No scene is open now." if fate == "closed" else ""
        if self._not_opened and scene.get("path") == self._not_opened:
            self._missing = self._not_opened = ""  # a person has opened it meanwhile
        if not self.scene:
            self.scene = scene
            if method in CHANGES:
                self._before = scene
            else:
                self.known_from = now + READING_SECONDS
                self._looked_from = min(self._looked_from, self.known_from)
        elif self._same(scene, self.scene):
            self.scene = scene
            if fate:
                return lost + " Look at it again with editor_get_scene_tree."
        elif method in LOOKS and ok:
            earlier, self._before, self.scene = self.scene, self.scene, scene
            self.known_from = now + READING_SECONDS
            self._looked_from = min(self._looked_from, self.known_from)
            if fate:
                return f"{lost} {self._name(scene)} is in front now."
            return f"Another scene is in front now. Until now you were working on {self._name(earlier)}."
        elif ok and method not in CHANGES:
            return (
                f"This answer is about {self._name(scene)}, which is in front now. "
                f"{lost if fate else 'You were working on ' + self._name(self.scene) + '.'} "
                "To go on in the scene in front, call editor_get_scene_tree first."
            )
        if method in LOOKS and ok:
            self._looked_from = min(self._looked_from, now + READING_SECONDS)
        return ""

    @staticmethod
    def _same(one: dict[str, Any], other: dict[str, Any]) -> bool:
        return one.get("id") == other.get("id") or bool(one.get("path")) and one.get("path") == other.get("path")

    @staticmethod
    def _name(scene: dict[str, Any]) -> str:
        return str(scene.get("path") or f"the unsaved scene '{scene.get('root', '')}'")


class Bridge:
    """Client for the editor plugin. One request per connection."""

    def __init__(self, project: Path, port: int, host: str = "127.0.0.1", timeout: float = 10.0) -> None:
        self.project = project
        self.port = port
        self.host = host
        self.timeout = timeout  # seconds the editor has to start on a request
        self.place = _Workplace()
        self.withdrawn = threading.Event()  # set when the assistant withdraws the call that is waiting now

    def call(self, method: str, params: dict[str, Any] | None = None, came: float | None = None) -> dict[str, Any]:
        """Run one bridge method in the editor that has this project open. came is when the call was read."""
        args = params or {}
        came = time.monotonic() if came is None else came
        problem = self.place.refusal(method, came)
        if problem:
            return _no(problem)
        expected = self.place.expected(came) if method in CHANGES else {}
        answer = self._send(method, args, str(self.project.resolve()), expected)
        theirs = answer.get("project_dir", "")
        if theirs and _same_folder(theirs, self.project):
            # The same project, opened in the editor through a folder link or another drive letter.
            answer = self._send(method, args, theirs, expected)
        elif theirs:
            answer["error"] = self._other_project(theirs)
        answer.pop("project_dir", None)
        scene = answer.pop("scene", None)
        changed = answer.pop("scene_changed", False)
        fate = str(answer.pop("scene_was", ""))
        notes = [] if changed else [self.place.learn(
            method, args, answer.get("ok") is True, scene if isinstance(scene, dict) else None, fate)]
        news = answer.pop("news", [])
        if news:
            earlier = f"{len(news) - 6} earlier steps; " if len(news) > 6 else ""
            notes.append(
                f"Since your last call others have changed this scene: {earlier}{'; '.join(map(str, news[-6:]))}. "
                "Look again at what you rely on, and ask before you set back what a person has done."
            )
        notes.append(str(answer.pop("waited", "")))
        if isinstance(scene, dict) and scene:
            answer["open_scene"] = scene.get("path") or f"(never saved) {scene.get('root', '')}"
        if any(notes):
            answer["note"] = " ".join(note for note in notes if note)
        if changed and came < self.place.known_from:
            answer["error"] += (" If you mean the scene in front: this call came together with your last look, so it was "
                "taken as decided before it. Send it again.")
        return answer

    def _other_project(self, folder: str = "") -> str:
        return (
            f"The editor that answers on port {self.port} has another project open{': ' + folder if folder else ''}. "
            "Nothing was changed there. If both projects are open, give each its own port: Project > Project "
            "Settings > "
            "General, setting ripwake/editor_bridge/port, then switch the plugin off and on."
        )

    def _stranger(self) -> str:
        return (
            f"The program that answers on port {self.port} is not the Ripwake Editor Bridge of this project. "
            "It got neither the key nor the request. Close that program, or choose another port in Godot: "
            "Project > Project Settings > General, setting ripwake/editor_bridge/port."
        )

    def _check_greeting(self, greeting: dict[str, Any], key: str, nonce: str, project_dir: str) -> str:
        if greeting.get("hello") != HELLO:
            if greeting.get("ok") is False and "error" in greeting:
                return (
                    "The add-on that runs in the editor is an older version than this companion. Run install for "
                    "this "
                    f"project with --force, then switch the plugin off and on in Godot ({MENU})."
                )
            return self._stranger()
        if greeting.get("protocol") != HELLO_VERSION:
            return (
                f"The add-on in the editor is version {greeting.get('plugin')}, this companion is version "
                f"{SERVER_INFO['version']}. Use both from the same package."
            )
        if not greeting.get("nonce"):
            return "The editor cannot read the bridge key of its project. " + TOKEN_RECOVERY
        mark = str(greeting.get("project"))
        wanted = _proof(key, "server", nonce, str(greeting["nonce"]), mark)
        if hmac.compare_digest(wanted, str(greeting.get("proof")).encode("ascii", "replace").decode("ascii")):
            return ""
        return self._stranger() if mark == _project_mark(nonce, project_dir) else self._other_project()

    def _connect(self, until: float) -> socket.socket:
        while True:
            left = until - time.monotonic()
            try:
                return socket.create_connection((self.host, self.port), timeout=max(0.05, left))
            except OSError as exc:
                if exc.errno not in NO_FREE_NUMBER or left < 1.0 or self.withdrawn.is_set():
                    raise
            time.sleep(0.2)

    def _send(self, method: str, args: dict[str, Any], project_dir: str, expected: dict[str, Any]) -> dict[str, Any]:
        if not (self.project / "project.godot").is_file():
            return _no((f"This is not a Godot project, there is no project.godot in it: {self.project}. Check "
                "--project."))
        key = _read_token(self.project / TOKEN_FILE)
        if key is None:
            return _no(_key_problem(self.project))
        if self.host != "127.0.0.1" or not 1 <= self.port <= 65535:
            return _no("The bridge works on 127.0.0.1 only. " + PORT_HELP)
        start_by = time.monotonic() + self.timeout
        request = {
            "id": 1, "project_dir": project_dir, "method": "authorized_call", "deadline": time.time() + self.timeout,
            "params": {
                "method": method, "args": args, "expect": expected,
                "knows": {"scene": self.place.scene, "steps": self.place.told},
            },
        }
        try:
            text = json.dumps(request, allow_nan=False)
        except ValueError:
            return _no("The request holds a number that is not finite (NaN or Infinity). Nothing was sent.")
        if re.search(r"(?<!\\)(?:\\\\)*\\u0000", text):
            return _no("A text in the request holds a NUL character, which Godot cannot keep. Nothing was sent.")
        size = len(json.dumps(text))
        if size > MAX_REQUEST_BYTES:
            return _no(f"The request is too large ({size} bytes, at most {MAX_REQUEST_BYTES}). Nothing was sent.")
        try:
            sock = self._connect(start_by)
        except OSError as exc:
            if exc.errno in NO_FREE_NUMBER:
                return _no(
                    "This PC has no free connection number at the moment, because some program has opened a great many "
                    "connections. Nothing was sent to Godot and nothing was changed. Try again in a minute or two."
                )
            return _no(
                f"No Godot editor answers on {self.host}:{self.port} (Ripwake Editor Bridge protocol "
                f"{HELLO_VERSION}; "
                f"{type(exc).__name__}). Open this project in Godot and check that the plugin is on: {MENU} > "
                "Ripwake Editor Bridge. scene_read_tscn works without the editor."
            )
        asked = started = False
        until = start_by
        try:
            with sock:
                talk = _Talk(sock)
                nonce = secrets.token_hex(32)
                talk.say({"hello": HELLO, "protocol": HELLO_VERSION, "nonce": nonce}, until)
                greeting = talk.hear(until)
                problem = self._check_greeting(greeting, key, nonce, project_dir)
                if problem:
                    return _no(problem)
                theirs = str(greeting["nonce"])
                asked = True
                talk.say({"request": text, "proof": _proof(key, "request", nonce, theirs, text)}, until)
                # The editor drops a request when its time is over, just before it would start. A little
                # patience after that moment makes sure that both sides agree on which of the two happened.
                until += 1.0
                message = talk.hear(until, self.withdrawn)
                if message.get("started") is True:
                    started = True
                    until = time.monotonic() + FINISH_SECONDS
                    message = talk.hear(until)
                _give_back(sock)
                reply = str(message.get("reply", ""))
                if not hmac.compare_digest(_proof(key, "reply", nonce, theirs, reply), str(message.get("proof", ""))):
                    raise ValueError("wrong proof")
                answer = _loads(reply)
        except _Withdrawn:
            return _no("This was withdrawn before the Godot editor started on it. Nothing was changed.")
        except TimeoutError:
            if started:
                return _no(
                    f"The Godot editor has started this but did not finish within {FINISH_SECONDS:.0f} seconds. "
                    "The change may still be applied. Look at the scene before you repeat it."
                )
            return _no(
                f"The Godot editor did not answer in time ({self.timeout:.0f} seconds). It is busy, for example "
                "saving, "
                "importing, or showing a message that waits for a person. Nothing was changed, and this request will "
                "not be carried out later. Try again in a moment. If this keeps happening, look at the editor "
                "window; "
                f"another program could also be using port {self.port}."
            )
        except OSError:
            if started:
                return _no(
                    "The Godot editor broke off while it was working on this. It may have been closed, or the plugin "
                    "switched off. Look at the scene before you repeat it."
                )
            # Without its first sign the editor has not begun, unless a program in between swallowed that sign.
            result = "Look at the scene before you repeat it" if asked else "Nothing was changed"
            return _no(
                f"The Godot editor closed the connection before it said that it started on this. {result}. Check that "
                f"the project is still open and the plugin still on ({MENU})."
            )
        except (ValueError, RecursionError):
            return _no(self._stranger() if not asked else (
                "The answer of the Godot editor could not be read. The change may have been applied. "
                "Look at the scene before you repeat it."
            ))
        if not isinstance(answer, dict):
            return _no("The answer of the Godot editor could not be read. Look at the scene before you repeat this.")
        extras = ("scene", "scene_changed", "project_dir", "scene_was", "news", "waited")
        kept = {name: answer[name] for name in extras if name in answer}
        if answer.get("ok") is True:
            return {"ok": True, "result": answer.get("result", {}), **kept}
        return {**_no(str(answer.get("error", "The editor gave no reason."))), **kept}


# --- Reading a scene file without the editor --------------------------------------------

_TOKEN = re.compile(r'"[^"\\]*(?:\\.[^"\\]*)*"|[\[({]|[\])}]|\n|[^"\[\](){}\n]+', re.S)
_ATTRIBUTE = re.compile(
    r'([A-Za-z_]\w*)\s*=\s*(?:("[^"\\]*(?:\\.[^"\\]*)*")'
    r'|(?:ExtResource|SubResource)\(\s*"?([^")\s]+)"?\s*\)|([^\s\]"]+))', re.S)


def _entries(text: str) -> Iterator[str]:
    """The entries of a .tscn file: [tags] and name = value. Text in quotes may hold anything, also line breaks."""
    at = start = depth = 0
    while at < len(text):
        if start == at:
            if text[at].isspace():
                at = start = at + 1
                continue
            if text[at] == ";":
                at = start = (text.find("\n", at) + 1) or len(text)
                continue
        found = _TOKEN.match(text, at)
        if not found:
            raise ValueError("it ends in the middle of a text")
        token, at = found.group(), found.end()
        if token in ("[", "(", "{"):
            depth += 1
        elif token in ("]", ")", "}"):
            depth -= 1
            if depth < 0:
                raise ValueError("a bracket is closed that was never opened")
        elif token == "\n" and depth == 0:
            yield text[start:at].strip()
            start = at
    if depth:
        raise ValueError("it ends in the middle of an entry")
    if text[start:].strip():
        yield text[start:].strip()


def _unquote(text: str) -> str:
    try:
        return str(json.loads(text, strict=False))
    except ValueError:
        return re.sub(r"\\(.)", r"\1", text[1:-1], flags=re.S)


def _coordinates(value: str, take: int) -> list[Any]:
    """The last numbers of a value such as Vector2(1, 2). Infinite ones stay text, because JSON has none."""
    found = re.fullmatch(r"\w+\(([^()]*)\)", value.strip())
    numbers = []
    for part in found.group(1).split(",")[-take:] if found else []:
        number = float(part.replace("inf_neg", "-inf"))
        numbers.append(round(number, 6) if abs(number) < float("inf") else str(number))
    if len(numbers) != take:
        raise ValueError
    return numbers


def _shown(names: Iterable[str]) -> list[str]:
    """File names without hidden files and the small files that Godot adds for itself."""
    return [name for name in names if not name.startswith(".") and not name.endswith((".import", ".uid"))]


def _instead(names: Iterable[str], wanted: str, folder: str) -> str:
    """What the folder holds instead, with the names that are most like the wanted one first."""
    def unlike(name: str) -> tuple[float, str]:
        return -difflib.SequenceMatcher(None, name.lower(), wanted.lower()).ratio(), name

    there = sorted(_shown(names), key=unlike)
    if not there:
        return f" {folder} is empty."
    more = f" and {len(there) - 12} more" if len(there) > 12 else ""
    return f" {folder} holds: {', '.join(there[:12])}{more}."


def _project_path(project: Path, asked: str) -> tuple[Path | None, str]:
    """Find a file or folder under the rules the editor side uses: right capitals, inside the project, no links."""
    relative = asked.strip().replace("\\", "/").removeprefix("res://").rstrip("/")
    root = full = project.resolve()
    parts = relative.split("/") if relative else []
    if ":" in relative or any(part in ("", ".", "..") for part in parts):
        return None, f"Scene not found in the project: {asked}. Use a path such as res://rooms/cellar.tscn."
    for part in parts:
        try:
            names = os.listdir(full)
        except OSError:
            names = []
        if part not in names:
            near = next((name for name in names if name.lower() == part.lower()), "")
            there = _instead(names, part, _res(root, full)) if full.is_dir() else ""
            hint = f" The name is spelled {_res(root, full / near)}." if near else there
            return None, f"Scene not found in the project: {asked}.{hint}"
        full = full / part
        if _linked(full):
            return None, f"res://{relative} is reached through the folder link {_res(root, full)}. {LINK_RULE}"
    return full, ""


def _res(root: Path, path: Path) -> str:
    return "res://" + ("" if path == root else path.relative_to(root).as_posix())


def list_folder(project: Path, folder: Path, limit: int = 150) -> dict[str, Any]:
    """The files of a folder and of the folders in it, as Godot sees them: nothing hidden, no links, and nothing
    that a .gdignore keeps out."""
    root = project.resolve()
    files: list[str] = []
    folders: dict[str, int] = {}
    notes: list[str] = []
    todo, seen = [folder], 0
    while todo and seen < 50_000:
        here = todo.pop(0)
        try:
            with os.scandir(here) as found:
                entries = sorted(found, key=lambda entry: entry.name.lower())
        except OSError:
            continue
        seen += len(entries)
        if any(entry.name == ".gdignore" for entry in entries):
            continue
        shown = set(_shown(entry.name for entry in entries))
        inside = 0
        for entry in entries:
            path = here / entry.name
            if entry.name not in shown or entry.is_symlink():
                continue
            if entry.is_file():
                files.append(_res(root, path))
                inside += 1
            elif path == root / "addons" and folder == root:
                notes.append("res://addons is left out; ask for it by its own path.")
            elif not _linked(path):
                todo.append(path)
        if here != folder:
            folders[_res(root, here)] = inside
    if todo or len(files) > limit or len(folders) > limit:
        notes.append("Not everything is shown; ask for one of the folders, or for more with max_nodes.")
    return {
        "ok": True, "folder": _res(root, folder), "files_shown": min(len(files), limit),
        "truncated": max(0, len(files) - limit), "files": files[:limit],
        "folders": dict(list(folders.items())[:limit]), **({"note": " ".join(notes)} if notes else {}),
    }


def read_tscn(project: Path, scene_path: str, max_nodes: int = 150) -> dict[str, Any]:
    """List the nodes of a .tscn file (name, type, parent, instance, position) or the files of a folder, without
    Godot."""
    full, problem = _project_path(project, scene_path)
    if full is None:
        return _no(problem)
    if full.is_dir():
        return list_folder(project, full, max(1, max_nodes))
    if full.suffix != ".tscn":
        return _no(f"Only .tscn scene files can be read without the editor: {scene_path} is another kind of file.")
    name = "res://" + full.relative_to(project.resolve()).as_posix()
    files: dict[str, str] = {}
    nodes: list[dict[str, Any]] = []
    is_scene = False
    node: dict[str, Any] | None = None
    try:
        for entry in _entries(full.read_bytes().decode("utf-8-sig").replace("\r\n", "\n")):
            if entry.startswith("["):
                tag = re.match(r"\[\s*(\w+)", entry)
                kind = tag.group(1) if tag else ""
                if not is_scene and kind != "gd_scene":
                    raise ValueError("it does not begin like a scene file")
                is_scene, node = True, None
                got = {m[1]: _unquote(m[2]) if m[2] else (m[3] or m[4]) for m in _ATTRIBUTE.finditer(entry)}
                if kind == "ext_resource":
                    files[got.get("id", "")] = got.get("path", "")
                elif kind == "node":
                    node = {"name": got.get("name", ""), "type": got.get("type", "")}
                    node["parent"] = got.get("parent", "(root)")
                    placed = files.get(got.get("instance", ""), "") or got.get("instance_placeholder", "")
                    if placed:
                        node["instance"] = placed
                    nodes.append(node)
            elif not is_scene or "=" not in entry:
                raise ValueError(f"this line makes no sense: {entry.splitlines()[0][:80]}")
            elif node is not None:
                key, _, value = entry.partition("=")
                key = key.strip()
                # A script may have a value of its own with the name position, for example a number.
                if key in ("transform", "position") and re.match(r"\s*(Transform[23]D|Vector[23]i?)\b", value):
                    take = 3 if "3" in value.split("(")[0] else 2
                    try:
                        node["pos"] = _coordinates(value, take)
                    except ValueError:
                        shown = value.strip()[:80]
                        raise ValueError(f"the {key} of '{node['name']}' is not readable: {shown}") from None
        if not nodes:
            raise ValueError("it holds no nodes")
    except UnicodeDecodeError:
        return _no(f"{name} is damaged or not a scene: it is not a text file.")
    except (ValueError, OSError) as exc:
        return _no(f"{name} is damaged or not a scene: {exc}.")
    listed = nodes[: max(1, max_nodes)]
    return {
        "ok": True, "scene_path": name, "nodes_shown": len(listed), "truncated": len(nodes) - len(listed),
        "nodes": listed,
    }


# --- The tools --------------------------------------------------------------------------

def _text(about: str = "", **more: Any) -> dict[str, Any]:
    return {"type": "string", **({"description": about} if about else {}), **more}


NODE = _text("Path below the scene's top node, for example Room/Crate. '.' is the top node.")
PARENT = _text("Node that gets the new one as a child. '.' is the top node.", default=".")
PLACE = {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 3}
POSITION = {**PLACE, "description": "[x, y, z], or [x, y] for a 2D node or screen control"}
ROTATION = {
    "type": ["array", "number"], "items": {"type": "number"}, "minItems": 3, "maxItems": 3,
    "description": "[x, y, z] in degrees in 3D, or a single angle (or [0, 0, angle]) for a 2D node",
}
SCALE = {**PLACE, "description": "[x, y, z], or [x, y] for a 2D node or screen control"}
VEC3 = {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3}
COLOR = {
    "type": ["array", "string"], "items": {"type": "number"}, "minItems": 3, "maxItems": 4,
    "description": "[red, green, blue] from 0 to 1, and alpha if you like, or a text such as '#ff8800' or 'red'",
}
MOVE = {"position": POSITION, "rotation_degrees": ROTATION, "scale": SCALE}
ANY_STEP = {"any_step": {
    "type": "boolean", "default": False, "description": ("Also take a step that a person made in the editor. Ask "
        "them first."),
}}

# Tool name: (method in the editor, description, parameters, required parameters)
LIVE: dict[str, tuple[str, str, dict[str, Any], list[str]]] = {
    "editor_ping": (
        "ping", ("Check that the Godot editor answers. Returns the project, the scene in front and the view in "
            "front."), {}, [],
    ),
    "editor_get_scene_tree": (
        "get_open_scene_tree",
        "List the nodes of the scene in front with path, type, position, rotation, and scale where it is not 1. "
        "For a large scene, read one part with node_path, and long lists of children in pieces with first_child.",
        {
            "node_path": {**NODE, "default": "."},
            "max_depth": {"type": "integer", "default": 3, "minimum": 1, "maximum": 8},
            "max_children": {"type": "integer", "default": 60, "minimum": 1, "maximum": 1000},
            "first_child": {"type": "integer", "default": 0, "minimum": 0, "maximum": 1000000},
        },
        [],
    ),
    "editor_get_selection": ("get_selection", "List the nodes that are selected in the Godot editor.", {}, []),
    "editor_inspect_node": (
        "inspect_node",
        "Show one node: place, groups, script, the values its script shows in the Inspector, and every other value "
        "that is not the default, such as text, mesh size or light energy.",
        {"node_path": NODE},
        ["node_path"],
    ),
    "editor_set_transform": (
        "set_node_transform",
        "Set position, rotation_degrees or scale of a 3D node, 2D node or screen control in the scene in front. "
        "One undo step.",
        {"node_path": NODE, **MOVE},
        ["node_path"],
    ),
    "editor_set_property": (
        "set_node_property",
        "Set one value of a node in the scene in front. One undo step. Takes numbers, true or false, text, [x, y], "
        "[x, y, z], lists of points, colours as [r, g, b] or '#ff8800', choices by name or number, and files such as "
        "materials, meshes and textures as 'res://...'. A colour for material_override paints the part. null empties a "
        "slot. Angles that Godot keeps in radians, such as floor_max_angle, are in radians; to turn a node use "
        "rotation_degrees. A value that the Inspector would not take either is refused. Scripts, names, groups and "
        "values inside a material or mesh cannot be set; ask the person for that.",
        {
            "node_path": NODE,
            "property": _text("Name as in a script, for example light_energy or material_override"),
            "value": {"description": "Number, true or false, text, list, file path starting with res://, or null"},
        },
        ["node_path", "property", "value"],
    ),
    "editor_instance_scene": (
        "instance_scene",
        "Place a scene or an imported model of the project in the scene in front. One undo step.",
        {
            "scene_path": _text("File, for example res://props/crate.tscn"), "parent_path": PARENT, "name": _text(),
            **MOVE,
        },
        ["scene_path"],
    ),
    "editor_delete_node": (
        "delete_node",
        "Delete a node and everything below it from the scene in front. The top node and parts that belong to a "
        "base scene are refused. One undo step.",
        {"node_path": NODE},
        ["node_path"],
    ),
    "editor_open_scene": (
        "open_scene",
        "Open a scene of the project in the editor and bring it to the front. When another program has changed the "
        "file of an open scene, this loads the new version, unless the open one has unsaved changes.",
        {"scene_path": _text("File, for example res://rooms/cellar.tscn")},
        ["scene_path"],
    ),
    "editor_save_scene": (
        "save_scene",
        "Save the scene in front to its file and read the file back to check it. A scene that has no file yet "
        "must be saved by a person once.",
        {}, [],
    ),
    "editor_rescan_filesystem": (
        "rescan_filesystem",
        "Make Godot look for new and changed files and wait until they are imported. Call it after you have added or "
        "changed files outside the editor, for example a model, a picture or a script. Errors in scripts are listed.",
        {}, [],
    ),
    "editor_capture_viewport": (
        "capture_viewport",
        "Save a picture of the 3D or the 2D view as a PNG file and return its path. It shows the scene as it is "
        "now, also while another view is in front; a 2D picture then shows the area of the game's window.",
        {
            "mode": _text(enum=["3d", "2d"], default="3d"),
            "name": _text("File name; a picture with the same name is replaced"),
            "viewport_index": {
                "type": "integer", "default": 0, "minimum": 0, "maximum": 3,
                "description": "Which 3D view, if several are shown",
            },
        },
        [],
    ),
    "editor_focus_node": (
        "focus_node",
        "Point the editor's 3D view at a 3D node. Use it before editor_capture_viewport. What is selected stays "
        "selected.",
        {
            "node_path": NODE,
            "distance": {"type": "number", "default": 8.0},
            "yaw_deg": {"type": "number", "default": 35.0},
            "pitch_deg": {"type": "number", "default": 24.0},
            "height_offset": {"type": "number", "default": 1.2},
        },
        ["node_path"],
    ),
    "editor_add_node": (
        "add_node",
        "Add a node of a built-in type (Node3D, MeshInstance3D, OmniLight3D, Camera3D, StaticBody3D, Label ...) "
        "to the scene in front. One undo step. primitive gives a MeshInstance3D something to see, or a "
        "CollisionShape3D something to touch. In 2D, add a CollisionPolygon2D and set its polygon to a list of "
        "points. color works for meshes, lights, sprites, labels and other 2D nodes.",
        {
            "type": _text("Built-in Godot node type"), "name": _text(), "parent_path": PARENT, **MOVE,
            "primitive": _text(enum=["box", "sphere", "cylinder", "plane"]),
            "primitive_size": {**VEC3, "description": "[width, height, depth] in metres"},
            "color": COLOR,
        },
        ["type"],
    ),
    "editor_duplicate_node": (
        "duplicate_node",
        "Copy a node with everything below it. The copy comes directly behind the original. One undo step.",
        {"node_path": NODE, "name": _text(), **MOVE},
        ["node_path"],
    ),
    "editor_undo": ("undo", ("Take back the last step made through the bridge. If a person made the last step, this "
        "is refused."), ANY_STEP, []),
    "editor_redo": ("redo", ("Bring back the step that was last undone. If a person made that step, this is "
        "refused."), ANY_STEP, []),
}


def _schema(props: dict[str, Any], required: list[str]) -> dict[str, Any]:
    schema: dict[str, Any] = {"type": "object", "properties": props}
    if required:
        schema["required"] = required
    return schema


READ_PROPS: dict[str, Any] = {
    "scene_path": _text("Scene file or folder, for example res://rooms/cellar.tscn or res://"),
    "max_nodes": {"type": "integer", "default": 150, "minimum": 1, "description": "Most nodes or files to list"},
}
TOOLS: list[dict[str, Any]] = [
    {"name": name, "description": desc, "inputSchema": _schema(props, req)}
    for name, (_method, desc, props, req) in LIVE.items()
] + [
    {
        "name": "scene_read_tscn",
        "description": ("List the nodes of a saved .tscn file (name, type, parent, instance, position). Give it a "
            "folder, such as res:// or res://materials, and it lists the project's files there: scenes, scripts, "
            "materials, models, pictures. Works without the editor."),
        "inputSchema": _schema(READ_PROPS, ["scene_path"]),
    }
]


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and abs(value) < 1e300


def _misfit(key: str, value: Any, rule: dict[str, Any]) -> str:
    """What is wrong with one parameter, or an empty text."""
    kind = rule.get("type")
    if value is None or kind is None:
        return ""
    if "enum" in rule:
        if str(value).strip().lower() in rule["enum"]:
            return ""
        *first, last = [repr(choice) if key == "mode" else choice for choice in rule["enum"]]
        return f"unsupported {key} {value!r}; expected {', '.join(first)}{',' if len(first) > 1 else ''} or {last}"
    if kind == "string":
        return "" if isinstance(value, str) else f"parameter '{key}' must be a text"
    if kind == "boolean":
        return "" if isinstance(value, bool) else f"parameter '{key}' must be true or false"
    if kind in ("integer", "number"):
        if not _is_number(value) or (kind == "integer" and value != int(value)):
            return f"parameter '{key}' must be a {'whole ' if kind == 'integer' else ''}number"
        low, high = rule.get("minimum"), rule.get("maximum")
        if (low is not None and value < low) or (high is not None and value > high):
            return f"parameter '{key}' must be " + (f"from {low} to {high}" if high is not None else f"at least {low}")
        return ""
    if isinstance(value, list) and rule["minItems"] <= len(value) <= rule["maxItems"] and all(map(_is_number, value)):
        return ""
    if key == "rotation_degrees" and _is_number(value):
        return ""
    if key == "color":
        if isinstance(value, str) and value.strip():
            return ""  # '#ff8800' or the name of a colour: the editor reads it, as it does for editor_set_property
        return (
            "parameter 'color' must be a list of 3 or 4 numbers [red, green, blue, alpha] from 0 to 1, or a text such "
            "as '#ff8800'"
        )
    two = ", or [x, y] for a 2D node" if rule["minItems"] == 2 else ""
    return f"parameter '{key}' must be a 3-number array [x, y, z]{two}"


class Server:
    def __init__(self, project: Path, bridge: Bridge, follow_port: bool = False) -> None:
        self.project = project
        self.bridge = bridge
        self.follow_port = follow_port  # look the port up again for each call
        self._lock = threading.Lock()
        self._calls: dict[str, bool] = {}  # calls that wait or run; True when the assistant has withdrawn one
        self._came: dict[str, float] = {}  # when each of them was read
        self._running = ""

    def _validate_args(self, name: str, args: dict[str, Any], props: dict[str, Any], required: list[str]) -> str | None:
        if not isinstance(args, dict):
            return f"{name}: arguments must be an object with named values. Nothing was done."
        unknown = [k for k in args if k not in props]
        if unknown:
            allowed = ", ".join(sorted(props)) or "(none)"
            return f"{name}: unknown parameter(s) {unknown}; valid parameters: {allowed}"
        for key in required:
            value = args.get(key)
            blank = value is None or (isinstance(value, str) and not value.strip())
            if key not in args or ("type" in props[key] and blank):
                return f"{name}: missing required parameter '{key}'"
        for key, value in args.items():
            problem = _misfit(key, value, props[key])
            if problem:
                return f"{name}: {problem}"
        return None

    @staticmethod
    def _tidy(args: Any, props: dict[str, Any]) -> Any:
        """Some assistants send a list as a text, and whole numbers that JSON readers would round."""
        if not isinstance(args, dict):
            return args
        out = dict(args)
        for key, value in args.items():
            kind = props.get(key, {}).get("type")
            is_list = kind == "array" or isinstance(kind, list) and "array" in kind
            if is_list and isinstance(value, str) and value.strip().startswith("["):
                try:
                    out[key] = json.loads(value)
                except (ValueError, RecursionError):
                    pass
            elif kind is None and isinstance(value, int) and abs(value) > 2**53:
                out[key] = str(value)
        return out

    def call_tool(self, name: str, args: dict[str, Any], came: float | None = None) -> dict[str, Any]:
        if name in LIVE:
            method, _desc, props, req = LIVE[name]
            args = self._tidy(args, props)
            err = self._validate_args(name, args, props, req)
            if err:
                if method == "open_scene":
                    self._missed("The scene you asked for was not opened")
                return _no(err)
            if self.follow_port:
                self.bridge.port = resolve_port(self.project)
            return self.bridge.call(method, args, came)
        if name == "scene_read_tscn":
            err = self._validate_args(name, args, READ_PROPS, ["scene_path"])
            if err:
                return _no(err)
            return read_tscn(self.project, args["scene_path"], int(args.get("max_nodes") or 150))
        self._missed(f"There is no tool '{name[:80]}', so that step was not done")
        return _no(f"unknown tool: {name}")

    def _missed(self, what: str) -> None:
        self.bridge.place.missed(what)

    def handle(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        """Answer one JSON-RPC message. Notifications get no answer and never run a tool."""
        method = msg.get("method")
        req_id = msg.get("id")
        if not isinstance(method, str):
            if "result" in msg or "error" in msg:
                return None
            return _rpc_error(req_id, -32600, "Invalid Request: a method name is needed")
        if "id" not in msg:
            return None
        if isinstance(req_id, bool) or not isinstance(req_id, (str, int, float)):
            return _rpc_error(None, -32600, "Invalid Request: the id must be a text or a number")
        given = msg.get("params")
        params: dict[str, Any] = given if isinstance(given, dict) else {}
        if method == "initialize":
            asked = params.get("protocolVersion")
            result: dict[str, Any] = {
                "protocolVersion": asked if asked in MCP_VERSIONS else MCP_VERSIONS[0],
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO,
                "instructions": INSTRUCTIONS,
            }
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            args = params.get("arguments")
            key = json.dumps(req_id)
            with self._lock:
                came = self._came.pop(key, None)
                if self._calls.pop(key, False):  # withdrawn before its turn came
                    if params.get("name") == "editor_open_scene":
                        self._missed("The call that opens a scene was withdrawn")
                    return None
                self._calls[key] = False
                self._running = key
                self.bridge.withdrawn.clear()
            try:
                res = self.call_tool(str(params.get("name", "")), {} if args is None else args, came)
            finally:
                with self._lock:
                    self._running = ""
                    withdrawn = self._calls.pop(key, False)
            if withdrawn:
                return None
            text = json.dumps(res, ensure_ascii=False)  # real letters, and no line of its own for every number
            result = {"content": [{"type": "text", "text": text}], "isError": not res.get("ok", True)}
        else:
            return _rpc_error(req_id, -32601, f"Method not found: {method}")
        return {"jsonrpc": "2.0", "id": req_id, "result": result}

    def _answer(self, msg: Any) -> dict[str, Any] | None:
        if not isinstance(msg, dict):
            return _rpc_error(None, -32600, "Invalid Request: an object is needed")
        try:
            return self.handle(msg)
        except Exception as exc:  # one bad request must never end the server
            print(f"ripwake-editor-bridge: {type(exc).__name__}: {exc}", file=sys.stderr)
            return _rpc_error(msg.get("id"), -32603, (f"Internal error ({type(exc).__name__}). Nothing is known "
                "about the result."))

    def _look_ahead(self, msg: Any) -> None:
        """Note which calls are waiting and since when, and withdraw the one that the assistant cancels."""
        if not isinstance(msg, dict):
            return
        params = msg.get("params")
        with self._lock:
            if msg.get("method") == "tools/call" and "id" in msg:
                self._calls[json.dumps(msg["id"])] = False
                self._came[json.dumps(msg["id"])] = time.monotonic()
            elif msg.get("method") == "notifications/cancelled" and isinstance(params, dict):
                key = json.dumps(params.get("requestId"))
                if key in self._calls:
                    self._calls[key] = True
                    if key == self._running:
                        self.bridge.withdrawn.set()

    def _work(self, todo: queue.SimpleQueue[Any], stdout: IO[str]) -> None:
        while (line := todo.get()) is not None:
            problem, msg = line
            if problem:
                answer: Any = _rpc_error(None, -32700, f"Parse error: {problem}")
            elif isinstance(msg, list) and msg:
                answer = [one for one in map(self._answer, msg) if one is not None] or None
            else:
                answer = self._answer(msg)
            if answer is not None:
                try:
                    stdout.write(json.dumps(answer) + "\n")
                    stdout.flush()
                except (OSError, ValueError):
                    return  # the assistant has gone

    def serve(self, stdin: Iterable[bytes | str], stdout: IO[str]) -> int:
        """Answer one line after the other. Reading goes on meanwhile, so that an assistant can withdraw a call
        that is still waiting for the editor. MCP is UTF-8 on every system, whatever Windows uses by default."""
        todo: queue.SimpleQueue[Any] = queue.SimpleQueue()
        worker = threading.Thread(target=self._work, args=(todo, stdout), daemon=True)
        worker.start()
        for raw in stdin:
            if not worker.is_alive():
                break
            try:
                line = (raw.decode("utf-8") if isinstance(raw, bytes) else raw).lstrip("\ufeff").strip()
                if not line:
                    continue
                msg = json.loads(line)
                for one in msg if isinstance(msg, list) else [msg]:
                    self._look_ahead(one)
            except (ValueError, RecursionError) as exc:
                todo.put((str(exc) or type(exc).__name__, None))
            else:
                todo.put(("", msg))
        todo.put(None)
        while worker.is_alive():
            worker.join(0.5)
        return 0


def _rpc_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


# --- Install, doctor and the command line -----------------------------------------------

def _toml(text: str) -> str:
    """A TOML text. JSON writes an emoji as two halves, and TOML refuses those."""
    out = ""
    for ch in text:
        if " " <= ch <= "~":
            out += "\\" + ch if ch in '"\\' else ch
        else:
            out += f"\\u{ord(ch):04X}" if ord(ch) < 0x10000 else f"\\U{ord(ch):08X}"
    return f'"{out}"'


def _print_settings(project: Path, out: Callable[[str], None]) -> None:
    args = [str(Path(__file__).resolve()), "serve", "--project", str(project)]
    entry = {"command": sys.executable, "args": args}
    out("Claude Code, as a file. Save this as .mcp.json in the folder in which you start Claude Code:")
    out(json.dumps({"mcpServers": {"ripwake-editor-bridge": entry}}, indent=2))
    out("")
    out("Claude Code, as a command. Paste this line in a terminal in that folder:")
    out(f'claude mcp add ripwake-editor-bridge "--" "{sys.executable}" "{args[0]}" serve --project "{project}"')
    out("")
    out("Claude Code, the text that claude mcp add-json ripwake-editor-bridge takes:")
    out(json.dumps({"type": "stdio", **entry}))
    out("")
    out("Codex. Add this to .codex/config.toml in your user folder:")
    out("[mcp_servers.ripwake-editor-bridge]")
    out("command = " + _toml(sys.executable))
    out("args = [" + ", ".join(map(_toml, args)) + "]")
    out("")
    out("Other assistants with an mcpServers list take the same text as .mcp.json.")


def install(project: Path, force: bool = False, out: Callable[[str], None] = print) -> int:
    """Copy the plugin into a Godot project. Refuses to replace changed files without force."""
    if not (project / "project.godot").is_file():
        out(f"Not a Godot project (no project.godot): {project}")
        return 2
    project = project.resolve()
    dest = project / "addons" / ADDON_NAME
    token_path = project / TOKEN_FILE
    try:
        if _linked(token_path.parent) or _linked(token_path) or (token_path.exists() and not valid_token(token_path)):
            out(_key_problem(project))
            return 1
        if any(_linked(p) for p in (dest.parent, dest, *(dest / name for name in ADDON_CORE_FILES))):
            out(f"{dest} is or holds a folder link. Install into an ordinary folder.")
            return 1
        if not _core_matches(ADDON_SOURCE):
            out("This package is incomplete. Unzip a fresh copy in a separate folder.")
            return 1
        there = [name for name in ADDON_CORE_FILES if os.path.lexists(dest / name)]
        changed = [name for name in there if not _same_file(ADDON_SOURCE / name, dest / name)]
        if changed and not force:
            found = _installed_version(dest)
            if found and found != SERVER_INFO["version"]:
                out((f"Version {found} is installed in {dest}. To replace it with {SERVER_INFO['version']}, run "
                    "install again with --force."))
            else:
                out((f"{' and '.join(changed)} in {dest} differ from this version. To replace them, run install "
                    "again with --force."))
            out("Your own changes to these files would be lost, so copy them somewhere else first.")
            return 1
        for name in changed:
            if not (dest / name).is_file() or (dest / name).stat().st_nlink != 1:
                out(f"{dest / name} is not an ordinary file, so it was not replaced.")
                return 1
        token_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            fd = os.open(token_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            pass
        else:
            with os.fdopen(fd, "w", encoding="ascii", newline="\n") as token_file:
                token_file.write(secrets.token_hex(32) + "\n")
        if not valid_token(token_path):
            out(TOKEN_RECOVERY)
            return 1
        copied = not _core_matches(dest)
        if copied:
            dest.mkdir(parents=True, exist_ok=True)
            for name in ADDON_CORE_FILES:
                shutil.copy2(ADDON_SOURCE / name, dest / name)
        if not _core_matches(dest):
            out(f"The copied files could not be verified. Look at {dest} and run install again.")
            return 1
    except OSError as exc:
        out((f"Install stopped ({type(exc).__name__}: {exc.strerror}). Check file access and free space, then run it "
            "again."))
        return 1
    out(f"Ripwake Editor Bridge {SERVER_INFO['version']} is installed in {dest}")
    out("")
    if _plugin_enabled(project):
        out((f"Next: if this project is open in Godot, switch the plugin off and on once ({MENU}), so that Godot "
            "uses these files."))
    else:
        out(f"Next: open the project in Godot and enable Ripwake Editor Bridge under {MENU}.")
    out("Then run ping. For an assistant, add one of these settings. install changes no settings by itself.")
    out("")
    _print_settings(project, out)
    return 0


def _doctor(project: Path, port: int) -> dict[str, Any]:
    addon = project / "addons" / ADDON_NAME
    is_project = (project / "project.godot").is_file()
    core_ok = _core_matches(addon)
    has_addon = all((addon / name).is_file() for name in ADDON_CORE_FILES)
    token_ok = valid_token(project / TOKEN_FILE)
    enabled = _plugin_enabled(project)
    port_ok = 1 <= port <= 65535
    if not is_project:
        step = "This folder has no project.godot. Check --project."
    elif not has_addon:
        step = "Run install for this project."
    elif not core_ok:
        step = ("The add-on in the project differs from this package. Run install with --force to replace it. Your "
            "own changes to it would be lost.")
    elif not token_ok:
        step = _key_problem(project)
    elif not port_ok:
        step = PORT_HELP
    elif not enabled:
        step = f"Open the project in Godot and enable Ripwake Editor Bridge under {MENU}. Then run ping."
    else:
        step = "The files are fine. Open the project in Godot and run ping."
    return {
        "ok": is_project and core_ok and token_ok and port_ok,
        "version": SERVER_INFO["version"],
        "project": str(project),
        "has_project_godot": is_project,
        "has_addon": has_addon,
        "addon_matches": core_ok,
        "installed_version": _installed_version(addon),
        "plugin_enabled": enabled,
        "has_token": os.path.lexists(project / TOKEN_FILE),
        "token_valid": token_ok,
        "token_recovery": None if token_ok else _key_problem(project),
        "resolved_port": port,
        "live_checked": False,
        "tool_count": len(TOOLS),
        "next_step": step,
    }


def _named_values(tool: str, pairs: list[str]) -> dict[str, Any]:
    """Turn name=value words into tool arguments. Values are read as JSON where possible, else as text."""
    props = next((entry["inputSchema"]["properties"] for entry in TOOLS if entry["name"] == tool), {})
    args: dict[str, Any] = {}
    for pair in pairs:
        key, equals, text = pair.partition("=")
        if not equals:
            raise ValueError((f"'{pair}' is not name=value. Put a value with spaces or commas in quotes, for example "
                "\"position=[0, 1, 0]\"."))
        args[key] = text
        kind = props.get(key, {}).get("type")
        if kind != "string":
            try:
                value = json.loads(text)
            except (ValueError, RecursionError):
                continue
            # 1.50, 1e3 or a very long number goes on as it was typed. It may be meant for a text.
            if kind or re.sub(r"\s", "", json.dumps(value, ensure_ascii=False)) == re.sub(r"\s", "", text):
                args[key] = value
    return args


def main(argv: list[str] | None = None) -> int:
    safe_output()
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n", 1)[0])
    sub = parser.add_subparsers(dest="command", required=True)

    def command(name: str, about: str, project_needed: bool = False, port: bool = True) -> argparse.ArgumentParser:
        added = sub.add_parser(name, help=about, description=about)
        added.add_argument("--project", default=".", required=project_needed, help=("Godot project folder (it holds "
            "project.godot)"))
        if port:
            added.add_argument("--port", type=int, default=None, help=("only if it is not the one in the project "
                "settings"))
        return added

    command("serve", "Run the MCP server. Assistants start this themselves.")
    p_install = command(
        "install", "Copy the editor plugin into a Godot project and print the settings for an assistant.", True, False)
    p_install.add_argument("--force", action="store_true", help="replace plugin files that differ from this package")
    command("ping", "Ask the open Godot editor for an answer.")
    command("doctor", "Check the files, the key and the port of a project. Works with the editor closed.")
    p_call = command("call", ('Run one tool. Example: call editor_set_transform --project PATH node_path=Box '
        '"position=[0, 1, 0]"'))
    p_call.add_argument("tool", help="one of: " + ", ".join(entry["name"] for entry in TOOLS))
    p_call.add_argument("--args", default="{}", help="all values as one JSON object, instead of name=value words")
    p_call.usage = "%(prog)s TOOL [--project PROJECT] [--port PORT] [--args JSON] [name=value ...]"
    args, words = parser.parse_known_args(argv)
    if words and (args.command != "call" or any(word.startswith("-") for word in words)):
        parser.error("unrecognized arguments: " + " ".join(words))
    project = Path(args.project).resolve()
    if args.command == "install":
        return install(project, args.force)
    port = resolve_port(project, args.port)
    if args.command == "doctor":
        info = _doctor(project, port)
        print(json.dumps(info, indent=2))
        return 0 if info["ok"] else 1
    bridge = Bridge(project, port)
    if args.command == "serve":
        bridge.place.careful = True
        if not (project / "project.godot").is_file():
            print(f"ripwake-editor-bridge: there is no project.godot in {project}", file=sys.stderr)
        if hasattr(sys.stdout, "reconfigure"):
            sys.stdout.reconfigure(encoding="utf-8", newline="\n")
        try:
            return Server(project, bridge, follow_port=args.port is None).serve(sys.stdin.buffer, sys.stdout)
        except (BrokenPipeError, KeyboardInterrupt):
            return 0
    if args.command == "ping":
        res = bridge.call("ping")
    else:
        try:
            given = json.loads(args.args)
            named = _named_values(args.tool, words)
        except ValueError as exc:
            hint = f"invalid --args JSON: {exc}. In PowerShell and the command prompt, name=value words are easier."
            print(json.dumps(_no(str(exc) if words else hint), indent=2))
            return 1
        res = Server(project, bridge).call_tool(args.tool, {**given, **named} if isinstance(given, dict) else given)
    print(json.dumps(res, indent=2))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())

"""Tests for editor_bridge.py (no Godot needed: a fake bridge stands in for the plugin)."""
from __future__ import annotations

import hashlib
import hmac
import io
import json
import os
import re
import socket
import tempfile
import threading
import unittest
from pathlib import Path

import editor_bridge

SCENE = """[gd_scene load_steps=2 format=3]

[ext_resource type="PackedScene" path="res://props/crate.tscn" id="1_a"]

[node name="Room" type="Node3D"]

[node name="Crate" parent="." instance=ExtResource("1_a")]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 2, 0, -3)

[node name="Label" type="Label" parent="."]
position = Vector2(10, 20)
"""


class FakeBridge:
    """A one-thread TCP server that answers like the editor plugin: a greeting first, then one request.

    behaviour: "normal", or one of the ways in which the other side can go wrong.
    """

    def __init__(self, project_dir: str, key: str = "a" * 64, behaviour: str = "normal") -> None:
        self.project_dir = project_dir
        self.key = key
        self.behaviour = behaviour
        self.methods: list[str] = []
        self.expected_scenes: list[dict] = []
        self.known: list[dict] = []
        self.more: dict = {}  # what the editor adds to its answers
        self.received = b""
        self.asked, self.gone, self.left = threading.Event(), threading.Event(), False
        self.scene = {"path": "res://room.tscn", "root": "Room", "id": "1"}
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen()
        self.port = self.sock.getsockname()[1]
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _proof(self, *parts: str) -> str:
        return hmac.new(self.key.encode(), "|".join(parts).encode("utf-8"), hashlib.sha256).hexdigest()

    def _line(self, conn: socket.socket) -> bytes:
        data = b""
        while not data.endswith(b"\n"):
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
        self.received += data
        return data

    def _run(self) -> None:
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with conn:
                try:
                    self._talk(conn)
                except (OSError, ValueError):
                    pass

    def _talk(self, conn: socket.socket) -> None:
        def say(message: object) -> None:
            conn.sendall((json.dumps(message, ensure_ascii=False) + "\n").encode("utf-8"))

        first = self._line(conn)
        if self.behaviour == "hangs up":
            return
        if self.behaviour == "silent":
            conn.recv(1)
            return
        if self.behaviour == "web server":
            conn.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            return
        if self.behaviour == "old add-on":
            say({"id": None, "ok": False, "error": "bridge authorization failed"})
            return
        theirs = json.loads(first)["nonce"]
        path = self.project_dir.replace("\\", "/").rstrip("/")
        mark = hashlib.sha256(f"{theirs}|{path.lower() if os.name == 'nt' else path}".encode("utf-8")).hexdigest()
        ours = "5" * 64
        say({"hello": "ripwake-editor-bridge", "protocol": 2, "plugin": "2.0.0", "nonce": ours, "project": mark,
             "proof": self._proof("server", theirs, ours, mark)})
        if self.behaviour == "closes":
            return
        message = json.loads(self._line(conn))
        if message["proof"] != self._proof("request", theirs, ours, message["request"]):
            return
        req = json.loads(message["request"])

        def answer(reply: dict) -> None:
            text = json.dumps(reply, ensure_ascii=False)
            say({"reply": text, "proof": self._proof("reply", theirs, ours, text)})

        if self.behaviour == "has not started yet":
            self.asked.set()
            self.left = conn.recv(1) == b""  # nothing more comes, but the caller may leave
            self.gone.set()
            return
        if self.behaviour == "answers without a proof":
            say({"reply": "{}", "proof": "0" * 64})
            return
        same = Path(req["project_dir"]) == Path(self.project_dir)
        if not same:
            answer({"id": req["id"], "ok": False, "error": "editor has another project open", "project_dir": self.project_dir})
            return
        say({"started": True})
        if self.behaviour == "never finishes":
            conn.recv(1)
            return
        if self.behaviour == "breaks off":
            return
        call = req["params"]
        seen = call.get("expect")
        self.methods.append(call["method"])
        self.expected_scenes.append(seen)
        self.known.append(call.get("knows"))
        if call["method"] == "open_scene":
            if "gone" in call["args"]["scene_path"]:
                answer({"id": req["id"], "ok": False, "error": "scene not found", "scene": self.scene})
                return
            self.show(call["args"]["scene_path"])
        elif seen and seen["path"] != self.scene["path"]:
            answer({"id": req["id"], "ok": False, "error": "The scene in front has changed", "scene_changed": True})
            return
        if call["method"] == "ping":
            result = {"status": "ok", "project_dir": self.project_dir, "open_scene": "res://room.tscn"}
        else:
            result = {"echo": call["args"]}
        answer({"id": req["id"], "ok": True, "result": result, "scene": self.scene, **self.more})

    def show(self, path: str) -> None:
        """Another scene comes to the front, as when a person clicks its tab."""
        self.scene = {"path": path, "root": "Another", "id": str(int(self.scene["id"]) + 1)}

    def close(self) -> None:
        self.sock.close()


class EditorBridgeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.project = Path(self.tmp.name) / "game"
        self.project.mkdir()
        (self.project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
        (self.project / "room.tscn").write_text(SCENE, encoding="utf-8")
        token_path = self.project / editor_bridge.TOKEN_FILE
        token_path.parent.mkdir()
        token_path.write_text("a" * 64, encoding="ascii")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _rpc(self, server: editor_bridge.Server, *msgs: dict) -> list[dict]:
        stdin = io.StringIO("".join(json.dumps(m) + "\n" for m in msgs))
        stdout = io.StringIO()
        server.serve(stdin, stdout)
        return [json.loads(line) for line in stdout.getvalue().splitlines()]

    def test_handshake_and_tool_list(self) -> None:
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, 1))
        out = self._rpc(
            server,
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "nope"},
        )
        self.assertEqual(len(out), 3)
        self.assertEqual(out[0]["result"]["protocolVersion"], "2025-06-18")
        names = {t["name"] for t in out[1]["result"]["tools"]}
        self.assertIn("editor_capture_viewport", names)
        self.assertIn("scene_read_tscn", names)
        self.assertEqual(len(names), 18)
        self.assertEqual(out[2]["error"]["code"], -32601)

    def test_read_tscn_and_project_boundary(self) -> None:
        res = editor_bridge.read_tscn(self.project, "res://room.tscn")
        self.assertTrue(res["ok"])
        nodes = {n["name"]: n for n in res["nodes"]}
        self.assertEqual(nodes["Crate"]["instance"], "res://props/crate.tscn")
        self.assertEqual(nodes["Crate"]["pos"], [2.0, 0.0, -3.0])
        self.assertEqual(nodes["Label"]["pos"], [10.0, 20.0])
        outside = Path(self.tmp.name) / "outside.tscn"
        outside.write_text(SCENE, encoding="utf-8")
        self.assertFalse(editor_bridge.read_tscn(self.project, "res://../outside.tscn")["ok"])
        self.assertFalse(editor_bridge.read_tscn(self.project, "res://project.godot")["ok"])

    def test_bridge_checks_project_before_calls(self) -> None:
        fake = FakeBridge(str(self.project) + "/")
        try:
            server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
            res = server.call_tool("editor_set_transform", {"node_path": ".", "position": [1, 2, 3]})
            self.assertTrue(res["ok"], res)
            self.assertEqual(res["result"]["echo"]["position"], [1, 2, 3])
            self.assertEqual(fake.methods, ["set_node_transform"])
            fake.project_dir = str(Path(self.tmp.name) / "other")
            res = server.call_tool("editor_delete_node", {"node_path": "Crate"})
            self.assertFalse(res["ok"])
            self.assertIn("another project", res["error"])
            self.assertNotIn("delete_node", fake.methods)
        finally:
            fake.close()

    def test_writes_authenticate_on_actual_request(self) -> None:
        fake = FakeBridge(str(self.project))
        try:
            bridge = editor_bridge.Bridge(self.project, fake.port)
            (self.project / editor_bridge.TOKEN_FILE).write_text("b" * 64)
            self.assertFalse(bridge.call("delete_node")["ok"])
            self.assertEqual(fake.methods, [])
        finally:
            fake.close()

    def test_unreachable_editor_is_a_clear_error(self) -> None:
        free = socket.socket()
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
        free.close()
        res = editor_bridge.Bridge(self.project, port, timeout=1.0).call("ping")
        self.assertFalse(res["ok"])
        self.assertIn("Ripwake Editor Bridge", res["error"])

    def test_port_resolution(self) -> None:
        self.assertEqual(editor_bridge.resolve_port(self.project, 9001), 9001)
        self.assertEqual(editor_bridge.resolve_port(self.project), editor_bridge.DEFAULT_PORT)
        (self.project / "project.godot").write_text(
            "config_version=5\n\n[ripwake]\n\neditor_bridge/port=8791\n\n[rendering]\n", encoding="utf-8"
        )
        self.assertEqual(editor_bridge.resolve_port(self.project), 8791)

    def test_install_copies_and_protects_changes(self) -> None:
        lines: list[str] = []
        self.assertEqual(editor_bridge.install(self.project, out=lines.append), 0)
        dest = self.project / "addons" / editor_bridge.ADDON_NAME
        self.assertTrue((dest / "plugin.cfg").is_file())
        self.assertTrue((dest / "editor_bridge.gd").is_file())
        self.assertEqual((self.project / "project.godot").read_text(encoding="utf-8"), "config_version=5\n")
        self.assertEqual(editor_bridge.install(self.project, out=lines.append), 0)
        (dest / "editor_bridge.gd").write_text("# local change\n", encoding="utf-8")
        self.assertEqual(editor_bridge.install(self.project, out=lines.append), 1)
        self.assertEqual((dest / "editor_bridge.gd").read_text(encoding="utf-8"), "# local change\n")
        self.assertEqual(editor_bridge.install(self.project, force=True, out=lines.append), 0)
        self.assertNotEqual((dest / "editor_bridge.gd").read_text(encoding="utf-8"), "# local change\n")
        self.assertEqual(editor_bridge.install(Path(self.tmp.name) / "missing", out=lines.append), 2)

    def test_addon_has_no_machine_paths_or_game_names(self) -> None:
        for f in editor_bridge.ADDON_SOURCE.iterdir():
            if not f.is_file():
                continue
            text = f.read_text(encoding="utf-8")
            self.assertIsNone(re.search(r"(?<![A-Za-z])[A-Za-z]:[\\/](?![\\/])", text), f.name)
            self.assertNotIn("res://local-only", text)


    def test_missing_or_unknown_params_refused(self) -> None:
        fake = FakeBridge(str(self.project))
        try:
            server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
            # Misspelled 'node' instead of 'node_path' must NOT reach bridge or mutate root
            res1 = server.call_tool("editor_set_transform", {"node": "Crate", "position": [0, 0, 0]})
            self.assertFalse(res1["ok"])
            self.assertIn("unknown parameter", res1["error"])
            # Missing required node_path must fail before calling bridge
            res2 = server.call_tool("editor_set_transform", {"position": [0, 0, 0]})
            self.assertFalse(res2["ok"])
            self.assertIn("missing required parameter", res2["error"])
            # Unsupported capture mode must fail
            res3 = server.call_tool("editor_capture_viewport", {"mode": "vr"})
            self.assertFalse(res3["ok"])
            self.assertIn("unsupported mode", res3["error"])
            self.assertEqual(fake.methods, [])
        finally:
            fake.close()


    def test_v120_scene_building_and_validation_contracts(self) -> None:
        fake = FakeBridge(str(self.project))
        try:
            server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
            # Bad position array rejected before reaching bridge
            bad_pos = server.call_tool("editor_add_node", {"type": "Node3D", "position": ["x", 0, 0]})
            self.assertFalse(bad_pos["ok"])
            self.assertIn("3-number array", bad_pos["error"])
            # Bad primitive rejected before reaching bridge
            bad_prim = server.call_tool("editor_add_node", {"type": "MeshInstance3D", "primitive": "teapot"})
            self.assertFalse(bad_prim["ok"])
            self.assertIn("unsupported primitive", bad_prim["error"])
            self.assertEqual(fake.methods, [])
            # Valid add_node, duplicate_node, undo, redo forward cleanly
            r1 = server.call_tool("editor_add_node", {"type": "MeshInstance3D", "name": "Floor", "primitive": "box", "primitive_size": [10, 0.4, 10], "color": [0.3, 0.35, 0.4]})
            self.assertTrue(r1["ok"])
            r2 = server.call_tool("editor_duplicate_node", {"node_path": "Floor", "name": "Floor2", "position": [0, 1, 0]})
            self.assertTrue(r2["ok"])
            r3 = server.call_tool("editor_undo", {})
            self.assertTrue(r3["ok"])
            r4 = server.call_tool("editor_redo", {})
            self.assertTrue(r4["ok"])
            self.assertEqual(fake.methods, ["add_node", "duplicate_node", "undo", "redo"])
        finally:
            fake.close()

    def test_v120_protocol_and_plugin_version_match(self) -> None:
        cfg = (editor_bridge.ADDON_SOURCE / "plugin.cfg").read_text(encoding="utf-8")
        gd = (editor_bridge.ADDON_SOURCE / "editor_bridge.gd").read_text(encoding="utf-8")
        self.assertIn('version="2.0.0"', cfg)
        self.assertIn('PROTOCOL_VERSION: String = "2.0.0"', gd)
        self.assertEqual(editor_bridge.SERVER_INFO["version"], "2.0.0")


if __name__ == "__main__":
    unittest.main()

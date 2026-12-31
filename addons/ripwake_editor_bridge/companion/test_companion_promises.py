"""What the companion promises to a customer, one test per promise. No Godot needed."""
from __future__ import annotations

import contextlib
import errno
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Iterator
from unittest import mock

import editor_bridge
from test_editor_bridge import SCENE, FakeBridge

KEY = "a" * 64
MULTI_LINE = """[gd_scene format=3]

[node name="Sign" type="Label"]
position = Vector2(10, 20)
text = "Help
position = Vector2(x, y)
[node name=\\"Not a node\\" type=\\"Node\\"]
\u00fc \u65e5"

[node name="Far" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -inf, 0, 4)
"""


class Case(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.project = self.folder / "game"
        self.project.mkdir()
        (self.project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
        (self.project / "room.tscn").write_text(SCENE, encoding="utf-8")
        key = self.project / editor_bridge.TOKEN_FILE
        key.parent.mkdir()
        key.write_text(KEY, encoding="ascii")

    def editor(self, behaviour: str = "normal", **more: str) -> FakeBridge:
        fake = FakeBridge(more.get("project_dir", str(self.project)), more.get("key", KEY), behaviour)
        self.addCleanup(fake.close)
        return fake

    def link(self, link: Path, target: Path) -> None:
        if os.name != "nt":
            link.symlink_to(target, target_is_directory=True)
        elif subprocess.run(["cmd", "/c", "mklink", "/J", str(link), str(target)], capture_output=True).returncode:
            self.skipTest("no folder link could be made here")

    def ask(self, fake: FakeBridge, method: str = "delete_node", timeout: float = 0.5) -> dict:
        return editor_bridge.Bridge(self.project, fake.port, timeout=timeout).call(method, {"node_path": "Crate"})


class TheKeyStaysHere(Case):
    def test_a_stranger_on_the_port_gets_neither_key_nor_request(self) -> None:
        for behaviour in ("web server", "silent", "old add-on"):
            with self.subTest(behaviour=behaviour):
                fake = self.editor(behaviour)
                answer = self.ask(fake)
                self.assertFalse(answer["ok"])
                for secret in (KEY, "delete_node", "Crate", self.project.name):
                    self.assertNotIn(secret.encode(), fake.received)
        self.assertIn("not the Ripwake Editor Bridge", self.ask(self.editor("web server"))["error"])

    def test_a_program_without_the_key_is_found_out(self) -> None:
        fake = self.editor(key="b" * 64)
        answer = self.ask(fake)
        self.assertIn("not the Ripwake Editor Bridge", answer["error"])
        self.assertNotIn(b"delete_node", fake.received)

    def test_the_real_editor_does_not_get_the_key_either(self) -> None:
        fake = self.editor()
        self.assertTrue(self.ask(fake)["ok"])
        self.assertNotIn(KEY.encode(), fake.received)


class TheAnswerIsTrue(Case):
    def test_another_project_on_the_port(self) -> None:
        for key in (KEY, "b" * 64):
            with self.subTest(same_key=key == KEY):
                fake = self.editor(project_dir=str(self.folder / "other"), key=key)
                answer = self.ask(fake)
                self.assertIn("has another project open", answer["error"])
                self.assertIn("ripwake/editor_bridge/port", answer["error"])
                self.assertEqual(fake.methods, [])

    def test_an_older_add_on(self) -> None:
        self.assertIn("older version", self.ask(self.editor("old add-on"))["error"])

    def test_a_busy_editor(self) -> None:
        answer = self.ask(self.editor("silent"))
        self.assertIn("did not answer in time", answer["error"])
        self.assertIn("Nothing was changed", answer["error"])
        self.assertNotIn(editor_bridge.MENU, answer["error"])

    def test_an_editor_that_starts_and_does_not_finish(self) -> None:
        with mock.patch.object(editor_bridge, "FINISH_SECONDS", 0.3):
            answer = self.ask(self.editor("never finishes"))
        self.assertIn("may still be applied", answer["error"])
        self.assertNotIn("Nothing was changed", answer["error"])

    def test_an_editor_that_goes_away(self) -> None:
        self.assertIn("Nothing was changed", self.ask(self.editor("hangs up"))["error"])
        for behaviour in ("closes", "breaks off"):  # the request was on its way already
            with self.subTest(behaviour=behaviour):
                answer = self.ask(self.editor(behaviour))["error"]
                self.assertIn("Look at the scene before you repeat it", answer)
                self.assertNotIn("Nothing was changed", answer)

    def test_an_answer_without_a_proof(self) -> None:
        answer = self.ask(self.editor("answers without a proof"))
        self.assertIn("may have been applied", answer["error"])
        self.assertNotIn("Nothing was changed", answer["error"])

    def test_when_the_system_has_no_free_connection_number(self) -> None:
        """Other programs can use them all up. Nothing was sent then, so the companion waits and tries again."""
        fake, real, tries = self.editor("normal"), socket.create_connection, []

        def busy(*args, **more) -> socket.socket:
            tries.append(args)
            if len(tries) < 3:
                raise OSError(errno.EADDRINUSE, "Only one usage of each socket address is normally permitted")
            return real(*args, **more)

        with mock.patch("socket.create_connection", busy):
            self.assertTrue(self.ask(fake, timeout=5.0)["ok"])
        self.assertEqual((len(tries), fake.methods), (3, ["delete_node"]))
        with mock.patch("socket.create_connection", side_effect=OSError(errno.EADDRNOTAVAIL, "none is left")):
            answer = self.ask(fake, timeout=1.2)
        self.assertIn("no free connection number", answer["error"])
        self.assertIn("nothing was changed", answer["error"])
        self.assertEqual(fake.methods, ["delete_node"])

    def test_an_assistant_can_withdraw_a_call_that_still_waits(self) -> None:
        fake = self.editor("has not started yet")
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port, timeout=20.0))
        ping = {"jsonrpc": "2.0", "id": 9, "method": "ping"}

        def assistant() -> Iterator[str]:
            for number in (1, 2):
                yield json.dumps({"jsonrpc": "2.0", "id": number, "method": "tools/call",
                                  "params": {"name": "editor_delete_node", "arguments": {"node_path": "Crate"}}})
            self.assertTrue(fake.asked.wait(10))
            for number in (77, None, 2, 1):  # unknown, nonsense, not yet begun, waiting for the editor
                yield json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": number}})
            yield json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled"})
            self.assertTrue(fake.gone.wait(5))
            yield json.dumps(ping)

        out = io.StringIO()
        self.assertEqual(server.serve(assistant(), out), 0)
        self.assertEqual([json.loads(line)["id"] for line in out.getvalue().splitlines()], [9])
        self.assertTrue(fake.left, "the companion left before the editor started")
        self.assertEqual(fake.received.count(b"authorized_call"), 1)

    def test_a_call_after_a_withdrawn_one_works(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        server.bridge.withdrawn.set()
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "editor_ping", "arguments": {}}}
        out = io.StringIO()
        server.serve([json.dumps(call), json.dumps({**call, "id": "1"})], out)
        self.assertEqual([json.loads(line)["id"] for line in out.getvalue().splitlines()], [1, "1"])

    def test_the_scene_in_front_is_named_and_remembered(self) -> None:
        fake = self.editor()
        bridge = editor_bridge.Bridge(self.project, fake.port)
        self.assertEqual(bridge.call("add_node")["open_scene"], "res://room.tscn")
        bridge.call("save_scene")
        self.assertEqual(fake.expected_scenes, [{}, fake.scene])

    def test_what_others_did_is_told_once_and_in_one_sentence(self) -> None:
        fake = self.editor()
        bridge = editor_bridge.Bridge(self.project, fake.port)
        fake.scene = {**fake.scene, "step": 7}
        self.assertNotIn("note", bridge.call("get_open_scene_tree"))
        fake.more = {"news": [f"'Step {number}'" for number in range(9)], "waited": "It had to wait 2.0 seconds."}
        fake.scene = {**fake.scene, "step": 16}
        note = bridge.call("add_node")["note"]
        for part in ("others have changed this scene: 3 earlier steps; 'Step 3'; ", "'Step 8'. Look again", "wait 2.0 seconds."):
            self.assertIn(part, note)
        fake.more = {}
        self.assertNotIn("note", bridge.call("ping"))
        self.assertEqual([known["steps"] for known in fake.known], [{}, {"1": 7}, {"1": 16}])

    def test_what_has_become_of_the_scene(self) -> None:
        fake = self.editor()
        bridge = editor_bridge.Bridge(self.project, fake.port)
        bridge.call("get_open_scene_tree")
        fake.more, fake.scene = {"scene_was": "loaded again"}, {**fake.scene, "id": "2"}
        note = bridge.call("inspect_node")["note"]
        self.assertIn("res://room.tscn was loaded again. What had not been saved in it is lost.", note)
        fake.show("res://hall.tscn")
        fake.more = {"scene_was": "closed"}
        self.assertIn("res://room.tscn was closed. What had not been saved in it is lost.", bridge.call("ping")["note"])
        note = bridge.call("get_open_scene_tree")["note"]
        self.assertIn("res://room.tscn was closed.", note)
        self.assertIn("res://hall.tscn is in front now", note)
        fake.scene = {}
        self.assertIn("res://hall.tscn was closed. What had not been saved in it is lost. No scene is open now.",
                      bridge.call("ping")["note"])

    def test_a_folder_link_to_the_project_works(self) -> None:
        link = self.folder / "link"
        self.link(link, self.project)
        try:
            fake = self.editor(project_dir=str(link))
            self.assertTrue(self.ask(fake)["ok"])
            self.assertEqual(fake.methods, ["delete_node"])
        finally:
            os.rmdir(link) if os.name == "nt" else link.unlink()

    def test_a_linked_cache_folder_is_named_as_the_reason(self) -> None:
        elsewhere, cache = self.folder / "elsewhere", self.project / ".godot"
        cache.rename(elsewhere)
        self.link(cache, elsewhere)
        try:
            out: list[str] = []
            self.assertIn("is a folder link", self.ask(self.editor())["error"])
            self.assertEqual(editor_bridge.install(self.project, out=out.append), 1)
            self.assertIn("is a folder link", " ".join(out))
            self.assertIn("is a folder link", editor_bridge._doctor(self.project, 8778)["token_recovery"])
        finally:
            os.rmdir(cache) if os.name == "nt" else cache.unlink()


class TheRightScene(Case):
    """An assistant may decide several calls at once, before it has seen the first answer."""

    def setUp(self) -> None:
        super().setUp()
        self.fake = self.editor()
        self.server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, self.fake.port))

    def group(self, *calls: tuple[str, dict]) -> list[dict]:
        """All calls in one go, as programs send them that do not wait for answers."""
        lines = [json.dumps({"jsonrpc": "2.0", "id": number, "method": "tools/call", "params": {"name": name, "arguments": values}})
                 for number, (name, values) in enumerate(calls)]
        out = io.StringIO()
        self.server.serve(lines, out)
        time.sleep(editor_bridge.READING_SECONDS)  # the assistant reads the answers
        return [json.loads(json.loads(line)["result"]["content"][0]["text"]) for line in out.getvalue().splitlines()]

    DELETE = ("editor_delete_node", {"node_path": "Crate"})
    SAVE = ("editor_save_scene", {})
    TREE = ("editor_get_scene_tree", {})

    def test_after_a_refused_open_nothing_is_changed_until_the_assistant_has_looked(self) -> None:
        self.group(self.TREE)
        answers = self.group(("editor_open_scene", {"scene_path": "gone.tscn"}), self.DELETE, self.SAVE)
        self.assertEqual([answer["ok"] for answer in answers], [False, False, False])
        for part in ("res://gone.tscn was not opened", "res://room.tscn is still in front", "Nothing was changed"):
            self.assertIn(part, answers[1]["error"])
        self.assertFalse(self.group(self.DELETE)[0]["ok"], "also in the next message")
        self.assertEqual([answer["ok"] for answer in self.group(self.TREE, self.DELETE)], [True, False])
        self.assertTrue(self.group(self.DELETE)[0]["ok"])
        self.assertEqual(self.fake.methods, ["get_open_scene_tree", "open_scene", "get_open_scene_tree", "delete_node"])

    def test_an_open_that_was_misspelt_counts_as_refused_too(self) -> None:
        """The editor never hears of it. But the assistant has planned the rest of its message for the other scene."""
        hall = {"scene_path": "hall.tscn"}
        for name, values in (("editor_open_scene", {"path": "hall.tscn"}), ("editor_open_scene", {}), ("editor_open_scene", {**hall, "force": True}),
                             ("editor_open_scene", {"scene_path": ["hall.tscn"]}), ("editor_open_scene", {"scene_path": ""}),
                             ("open_scene", hall), ("editor_new_scene", {})):
            for looked_before in (True, False):
                with self.subTest(name=name, values=values, looked_before=looked_before):
                    self.fake = self.editor()
                    self.server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, self.fake.port))
                    if looked_before:
                        self.group(self.TREE)
                    answers = self.group((name, values), self.DELETE, self.SAVE)
                    self.assertEqual([answer["ok"] for answer in answers], [False, False, False])
                    self.assertIn("is still in front. Nothing was changed", answers[1]["error"])
                    self.assertFalse(self.group(self.DELETE)[0]["ok"], "also in the next message")
                    self.group(self.TREE)
                    self.assertTrue(self.group(self.DELETE)[0]["ok"])
                    self.assertEqual(self.fake.methods.count("delete_node"), 1)

    def test_an_open_that_was_withdrawn_before_its_turn_counts_too(self) -> None:
        self.group(self.TREE)
        messages = [{"jsonrpc": "2.0", "id": number, "method": "tools/call", "params": {"name": name, "arguments": values}}
                    for number, (name, values) in enumerate((("editor_open_scene", {"scene_path": "hall.tscn"}), self.DELETE))]
        for message in [*messages, {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 0}}]:
            self.server._look_ahead(message)
        self.assertIsNone(self.server.handle(messages[0]))
        self.assertIn("was withdrawn, and res://room.tscn is still in front", self.server.handle(messages[1])["result"]["content"][0]["text"])
        self.assertEqual(self.fake.methods, ["get_open_scene_tree"])

    def test_the_first_change_of_a_conversation_needs_a_look(self) -> None:
        """Also when an old conversation goes on: this program is new then, and the person may be somewhere else."""
        self.server.bridge.place.careful = True  # serve() of a real conversation sets this, see below
        for answer in self.group(self.DELETE, self.SAVE):
            self.assertIn("You have not seen yet which scene is in front", answer["error"])
        answers = self.group(("editor_ping", {}), self.DELETE, self.SAVE)
        self.assertEqual([answer["ok"] for answer in answers], [True, False, False])
        self.assertIn("came together with your first look at res://room.tscn", answers[1]["error"])
        self.assertTrue(self.group(self.DELETE)[0]["ok"])
        self.assertEqual(self.fake.methods, ["ping", "delete_node"])

    def test_a_conversation_may_begin_with_an_opening(self) -> None:
        self.server.bridge.place.careful = True
        answers = self.group(("editor_open_scene", {"scene_path": "hall.tscn"}), self.DELETE, self.SAVE)
        self.assertEqual([answer["ok"] for answer in answers], [True, True, True])

    def test_opening_the_right_scene_ends_the_wait(self) -> None:
        self.group(self.TREE)
        answers = self.group(("editor_open_scene", {"scene_path": "res://gone.tscn"}),
                             ("editor_open_scene", {"scene_path": "res://hall.tscn"}), self.DELETE, self.SAVE)
        self.assertEqual([answer["ok"] for answer in answers], [False, True, True, True])
        self.assertEqual([seen["path"] for seen in self.fake.expected_scenes[-2:]], ["res://hall.tscn"] * 2)

    def test_a_refused_open_of_the_scene_in_front_changes_nothing(self) -> None:
        self.fake.show("res://gone.tscn")
        self.group(self.TREE)
        answers = self.group(("editor_open_scene", {"scene_path": "gone.tscn"}), self.DELETE)
        self.assertEqual([answer["ok"] for answer in answers], [False, True])

    def test_an_open_that_reached_no_editor(self) -> None:
        """Then the connection is the trouble, and every answer says so. Later changes still go to the wanted scene only."""
        self.group(self.TREE)
        self.server.bridge.port = 1  # nothing listens there
        answers = self.group(("editor_open_scene", {"scene_path": "hall.tscn"}), self.DELETE, self.SAVE)
        for answer in answers:
            self.assertIn("No Godot editor answers on 127.0.0.1:1", answer["error"])
        self.server.bridge.port = self.fake.port
        answer = self.group(self.DELETE)[0]
        self.assertIn("The scene in front has changed", answer["error"])
        self.assertEqual(self.fake.expected_scenes[-1], {"path": "res://hall.tscn"})
        self.fake.show("res://hall.tscn")  # a person opens it
        self.assertTrue(self.group(self.DELETE)[0]["ok"])

    def test_a_look_and_changes_in_one_message(self) -> None:
        self.group(self.TREE)
        self.fake.show("res://hall.tscn")
        answers = self.group(self.TREE, self.DELETE, self.SAVE)
        self.assertEqual([answer["ok"] for answer in answers], [True, False, False])
        self.assertIn("you were working on res://room.tscn", answers[0]["note"])
        self.assertIn("came together with your last look", answers[1]["error"])
        self.assertTrue(self.group(self.DELETE)[0]["ok"], "the assistant has read the look by now")

    def test_other_answers_are_no_look(self) -> None:
        self.group(self.TREE)
        self.fake.show("res://hall.tscn")
        answer = self.group(("editor_inspect_node", {"node_path": "Crate"}))[0]
        self.assertIn("is about res://hall.tscn", answer["note"])
        self.assertIn("You were working on res://room.tscn", answer["note"])
        self.assertFalse(self.group(self.DELETE)[0]["ok"])


class ValuesAndRequests(Case):
    def serve(self, *lines: bytes) -> list[dict]:
        env = {name: value for name, value in os.environ.items() if not name.startswith("PYTHON")}
        run = subprocess.run([sys.executable, editor_bridge.__file__, "serve", "--project", str(self.project), "--port", "1"],
                             input=b"\n".join(lines) + b"\n", capture_output=True, env=env, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        return [json.loads(line) for line in run.stdout.splitlines()]

    def tool(self, number: int, name: str, arguments: object) -> bytes:
        message = {"jsonrpc": "2.0", "id": number, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
        return json.dumps(message, ensure_ascii=False).encode("utf-8")

    def test_letters_of_all_languages_arrive_with_system_defaults(self) -> None:
        name = "Gr\u00fc\u00dfe \u041f\u0440\u0438\u0432\u0435\u0442 \u65e5\u672c \u201cit\u2019s\u201d \U0001f600.tscn"
        (self.project / name).write_text(SCENE, encoding="utf-8")
        answer = self.serve(self.tool(1, "scene_read_tscn", {"scene_path": "res://" + name}))[0]
        self.assertEqual(json.loads(answer["result"]["content"][0]["text"])["scene_path"], "res://" + name)

    def test_no_request_ends_the_server(self) -> None:
        (self.project / "typo.tscn").write_text('[gd_scene format=3]\n\n[node name="R" type="Node2D"]\nposition = Vector2(12, 3O)\n', encoding="utf-8")
        answers = self.serve(b"\xff\xfe", b"[" * 100000, b"5", b'{"id": 1}', b'{"jsonrpc": "2.0", "id": null, "method": "ping"}',
                             self.tool(2, "scene_read_tscn", {"scene_path": "res://typo.tscn"}), self.tool(3, "editor_save_scene", [1]),
                             b'{"jsonrpc": "2.0", "id": 4, "method": "ping"}')
        self.assertEqual([answer.get("error", {}).get("code") for answer in answers], [-32700, -32700, -32600, -32600, -32600, None, None, None])
        self.assertIn("typo.tscn", answers[5]["result"]["content"][0]["text"])
        self.assertTrue(answers[6]["result"]["isError"])
        self.assertIn("named values", answers[6]["result"]["content"][0]["text"])

    def test_a_real_conversation_begins_with_a_look(self) -> None:
        answer = self.serve(self.tool(1, "editor_delete_node", {"node_path": "Crate"}))[0]["result"]
        self.assertTrue(answer["isError"])
        self.assertIn("You have not seen yet which scene is in front", answer["content"][0]["text"])

    def test_versions_are_agreed_on(self) -> None:
        ask = '{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "%s"}}'
        answers = self.serve((ask % "2025-03-26").encode(), (ask % "1999-01-01").encode())
        self.assertEqual([answer["result"]["protocolVersion"] for answer in answers], ["2025-03-26", editor_bridge.MCP_VERSIONS[0]])

    def test_an_empty_text_is_a_value_and_a_missing_one_is_not(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        self.assertTrue(server.call_tool("editor_set_property", {"node_path": "A", "property": "text", "value": ""})["ok"])
        self.assertTrue(server.call_tool("editor_set_property", {"node_path": "A", "property": "mesh", "value": None})["ok"])
        self.assertIn("missing required parameter 'value'", server.call_tool("editor_set_property", {"node_path": "A", "property": "text"})["error"])

    def test_limits_are_told_and_not_applied_silently(self) -> None:
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, 1))
        self.assertIn("from 1 to 8", server.call_tool("editor_get_scene_tree", {"max_depth": 20})["error"])
        self.assertIn("must be a text", server.call_tool("editor_add_node", {"type": 5})["error"])

    def test_a_list_may_come_as_a_text(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        self.assertEqual(server.call_tool("editor_set_transform", {"node_path": "A", "position": "[1, 2, 3]"})["result"]["echo"]["position"], [1, 2, 3])
        self.assertEqual(server.call_tool("editor_add_node", {"type": "Node2D", "color": "[1, 0, 0]"})["result"]["echo"]["color"], [1, 0, 0])
        for wrong in ("[1, 2", "[1, 2, 3, 4]", "1, 2, 3"):
            self.assertIn("3-number array", server.call_tool("editor_set_transform", {"node_path": "A", "position": wrong})["error"])

    def test_whole_numbers_that_json_would_round_go_out_as_text(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        for number, sent in ((2**53, 2**53), (2**53 + 1, str(2**53 + 1)), (-(2**63), str(-(2**63))), (True, True)):
            answer = server.call_tool("editor_set_property", {"node_path": "A", "property": "seed", "value": number})
            self.assertEqual(answer["result"]["echo"]["value"], sent)

    def test_a_character_that_godot_cannot_keep(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        call = lambda text: server.call_tool("editor_set_property", {"node_path": "A", "property": "text", "value": text})
        self.assertIn("NUL", call("a\0b")["error"])
        self.assertIn("NUL", call("a\\\0b")["error"])
        self.assertTrue(call("a\\u0000b")["ok"], "these are six ordinary letters")
        self.assertEqual(fake.methods, ["set_node_property"])

    def test_answers_are_utf_8_whatever_python_is_told(self) -> None:
        env = {**os.environ, "PYTHONIOENCODING": "utf-16"}
        run = subprocess.run([sys.executable, editor_bridge.__file__, "serve", "--project", str(self.project), "--port", "1"],
                             input=b'{"jsonrpc": "2.0", "id": 1, "method": "ping"}\n', capture_output=True, env=env, timeout=60)
        self.assertEqual(json.loads(run.stdout.decode("utf-8")), {"jsonrpc": "2.0", "id": 1, "result": {}})

    def test_a_colour_may_be_a_text_everywhere(self) -> None:
        fake = self.editor()
        server = editor_bridge.Server(self.project, editor_bridge.Bridge(self.project, fake.port))
        self.assertTrue(server.call_tool("editor_add_node", {"type": "OmniLight3D", "color": "#ff8800"})["ok"])
        self.assertIn(b"#ff8800", fake.received)
        for wrong in (5, " ", [1, 0], ["red", 0, 0]):
            self.assertIn("'#ff8800'", server.call_tool("editor_add_node", {"type": "OmniLight3D", "color": wrong})["error"])
        self.assertEqual(fake.methods, ["add_node"])

    def test_name_value_words(self) -> None:
        words = ["node_path=5", "property=text", "value=[1, 2]"]
        self.assertEqual(editor_bridge._named_values("editor_set_property", words), {"node_path": "5", "property": "text", "value": [1, 2]})
        self.assertEqual(editor_bridge._named_values("editor_set_property", ["value=Hello = you"]), {"value": "Hello = you"})
        for typed, sent in (("1.50", "1.50"), ("1e3", "1e3"), ("7", 7), ("2.5", 2.5), ("true", True), ("null", None),
                            ("12345678901234567890123", 12345678901234567890123), ('{"a": [1, "b c"]}', {"a": [1, "b c"]})):
            with self.subTest(typed=typed):
                self.assertEqual(editor_bridge._named_values("editor_set_property", ["value=" + typed]), {"value": sent})
        with contextlib.redirect_stdout(io.StringIO()) as out:
            status = editor_bridge.main(["call", "editor_set_transform", "--project", str(self.project), "position=[0", "1", "0]"])
        self.assertEqual(status, 1)
        self.assertIn("in quotes", out.getvalue())


class SceneFiles(Case):
    def read(self, name: str) -> dict:
        return editor_bridge.read_tscn(self.project, "res://" + name)

    def test_text_that_looks_like_a_scene_is_only_text(self) -> None:
        (self.project / "sign.tscn").write_text(MULTI_LINE, encoding="utf-8")
        answer = self.read("sign.tscn")
        self.assertEqual([node["name"] for node in answer["nodes"]], ["Sign", "Far"])
        self.assertEqual([node["pos"] for node in answer["nodes"]], [[10.0, 20.0], ["-inf", 0.0, 4.0]])

    def test_damaged_files_are_named(self) -> None:
        whole = SCENE.encode("utf-8")
        for name, data in (("empty.tscn", b""), ("random.tscn", bytes(range(256))), ("cut.tscn", whole[:190]), ("words.tscn", b"hello\n")):
            with self.subTest(file=name):
                (self.project / name).write_bytes(data)
                answer = self.read(name)
                self.assertFalse(answer["ok"])
                self.assertIn(name, answer["error"])

    def test_a_script_may_have_its_own_value_called_position(self) -> None:
        (self.project / "own.tscn").write_text('[gd_scene format=3]\n\n[node name="Track" type="Node"]\nposition = 1\ntransform = "wide"\n', encoding="utf-8")
        self.assertEqual(self.read("own.tscn")["nodes"], [{"name": "Track", "type": "Node", "parent": "(root)"}])

    def test_capital_letters_matter(self) -> None:
        self.assertIn("res://room.tscn", self.read("Room.tscn")["error"])

    def test_a_folder_lists_the_files_that_godot_sees(self) -> None:
        for name in ("materials/wood.tres", "materials/wood.tres.uid", "art/tree.png", "art/tree.png.import", ".hidden/key.txt",
                     "docs/.gdignore", "docs/note.png", "addons/big/one.gd", "art/old/tree2.png"):
            path = self.project / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x", encoding="utf-8")
        answer = self.read("")
        self.assertEqual([name for name in answer["files"] if "/" in name.removeprefix("res://")],
                         ["res://art/tree.png", "res://materials/wood.tres", "res://art/old/tree2.png"])
        self.assertIn("res://room.tscn", answer["files"])
        self.assertEqual(answer["folders"], {"res://art": 1, "res://materials": 1, "res://art/old": 1})
        self.assertIn("res://addons is left out", answer["note"])
        self.assertEqual(self.read("addons/big/")["files"], ["res://addons/big/one.gd"])
        few = editor_bridge.read_tscn(self.project, "res://", 2)
        self.assertEqual((few["files_shown"], few["truncated"]), (2, len(answer["files"]) - 2))
        self.assertIn("Not everything is shown", few["note"])

    def test_a_wrong_name_brings_the_names_that_are_there(self) -> None:
        for number in range(20):
            (self.project / f"crate{number}.tscn").write_text(SCENE, encoding="utf-8")
        error = self.read("rom.tscn")["error"]
        self.assertIn("res:// holds: room.tscn, ", error)
        self.assertIn(" more.", error)
        self.assertNotIn("holds", self.read("room.tscn/deeper")["error"])
        self.assertNotIn("holds", self.read("../room.tscn")["error"])


class Installing(Case):
    def install(self, force: bool = False) -> tuple[int, str]:
        lines: list[str] = []
        return editor_bridge.install(self.project, force, lines.append), "\n".join(lines)

    def test_into_what_an_old_copy_left_behind(self) -> None:
        addon = self.project / "addons" / editor_bridge.ADDON_NAME
        addon.mkdir(parents=True)
        self.assertEqual(self.install()[0], 0)
        for name in editor_bridge.ADDON_CORE_FILES:
            (addon / name).unlink()
        (addon / "editor_bridge.gd.uid").write_text("uid://x\n", encoding="utf-8")
        self.assertEqual(self.install()[0], 0)

    def test_over_an_older_version(self) -> None:
        self.install()
        cfg = self.project / "addons" / editor_bridge.ADDON_NAME / "plugin.cfg"
        cfg.write_text('[plugin]\nversion="1.3.0"\n', encoding="utf-8")
        status, text = self.install()
        self.assertEqual(status, 1)
        self.assertIn("1.3.0", text)
        self.assertIn("--force", text)
        self.assertEqual(self.install(force=True)[0], 0)

    def test_the_printed_settings_are_complete(self) -> None:
        text = self.install()[1]
        self.assertIn("Project > Project Settings > Addons > Plugins", text)
        blocks = []
        for at, letter in enumerate(text):
            if letter == "{" and text[at - 1] == "\n":
                blocks.append(json.JSONDecoder().raw_decode(text[at:])[0])
        whole, inner = blocks
        self.assertEqual(whole["mcpServers"]["ripwake-editor-bridge"]["args"], inner["args"])
        self.assertEqual(inner["args"][1:], ["serve", "--project", str(self.project.resolve())])

    def test_codex_settings_with_an_emoji(self) -> None:
        try:
            import tomllib
        except ImportError:
            self.skipTest("Python 3.11 or later reads TOML")
        for text in ("caf\u00e9", "\u65e5\u672c", "game \U0001f600", 'a "b" \\ c'):
            self.assertEqual(tomllib.loads("x = " + editor_bridge._toml(text))["x"], text)

    def test_a_port_kept_as_text(self) -> None:
        (self.project / "project.godot").write_text('config_version=5\n\n[ripwake]\n\neditor_bridge/port="8790"\n', encoding="utf-8")
        self.assertEqual(editor_bridge.resolve_port(self.project), 8790)
        self.assertIn("ripwake/editor_bridge/port", editor_bridge.Bridge(self.project, 0).call("ping")["error"])


if __name__ == "__main__":
    unittest.main()

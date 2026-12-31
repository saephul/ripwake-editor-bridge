"""Synthetic project checks. Never inherit an editor project or configure a client."""
import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import editor_bridge as bridge


class Recovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.project = Path(temp.name) / "Test room 01"
        self.project.mkdir()
        self.config = self.project / "project.godot"
        self.config.write_text("config_version=5\n", encoding="utf8")
        self.addon = self.project / "addons" / bridge.ADDON_NAME
        self.key = self.project / bridge.TOKEN_FILE
        self.assertEqual(self.install(), 0)

    def install(self, force=False):
        return bridge.install(self.project, force=force, out=lambda line: None)

    def doctor(self, *options):
        with contextlib.redirect_stdout(io.StringIO()) as stream:
            status = bridge.main(["doctor", "--project", str(self.project), *options])
        return status, json.loads(stream.getvalue())

    def test_same_byte_rules_without_editor(self):
        values = [
            (b"Ff" * 32, True), (b" \t\v" + b"01" * 32 + b"\r\n\f", True),
            (b"", False), (b"f" * 63, False), (b"g" * 64, False),
            (b"+" + b"0" * 63, False), (b"a" * 65, False),
            (b"\x1c" + b"a" * 64, False), (b"\0" + b"a" * 64, False),
            (b"\xff" * 64, False), (b"a" * 31 + b"\n" + b"a" * 32, False),
            (b" " * 4032 + b"b" * 64, True), (b" " * 4033 + b"b" * 64, False),
        ]
        for index, (value, valid) in enumerate(values):
            with self.subTest(case=index):
                self.key.write_bytes(value)
                status, result = self.doctor()
                self.assertEqual(result["token_valid"], valid)
                self.assertTrue(result["has_token"])
                self.assertFalse(result["live_checked"])
                self.assertEqual(status, 0 if valid else 1)
                self.assertEqual(self.install(), status)
                self.assertEqual(self.key.read_bytes(), value)

    def test_unreadable_file(self):
        with mock.patch.object(Path, "open", side_effect=PermissionError("test denied")):
            self.assertFalse(bridge.valid_token(self.key))
            self.assertEqual(self.install(force=True), 1)

    def test_broken_key_blocks_any_socket(self):
        with mock.patch.object(bridge.socket, "create_connection") as dial:
            for data in (b"", b"bad", b"k" * 64, b"\xff" * 64):
                self.key.write_bytes(data)
                result = bridge.Bridge(self.project, 1).call("ping")
                self.assertFalse(result["ok"])
                self.assertIn("install", result["error"])
            dial.assert_not_called()

    def test_recover_after_cache_loss(self):
        original = self.key.read_bytes()
        self.key.unlink()
        self.key.parent.rmdir()
        status, result = self.doctor()
        self.assertEqual(status, 1)
        self.assertFalse(result["has_token"])
        self.assertFalse(result["token_valid"])
        self.assertEqual(self.install(), 0)
        self.assertNotEqual(self.key.read_bytes(), original)
        self.assertTrue(bridge.valid_token(self.key))
        self.assertEqual(self.config.read_text(encoding="utf8"), "config_version=5\n")

    def test_corrupt_file_and_local_changes_survive_force(self):
        local = self.addon / "editor_bridge.gd"
        local.write_bytes(b"# local change\n")
        self.key.write_bytes(b"corrupt")
        self.assertEqual(self.install(force=True), 1)
        self.assertEqual(local.read_bytes(), b"# local change\n")
        self.assertEqual(self.key.read_bytes(), b"corrupt")
        self.key.rename(self.key.with_suffix(".private-backup"))
        self.assertEqual(self.install(), 1)
        self.assertFalse(self.key.exists())
        self.assertEqual(self.install(force=True), 0)
        self.assertEqual(self.key.with_suffix(".private-backup").read_bytes(), b"corrupt")
        self.assertEqual(self.doctor()[0], 0)

    def test_missing_plugin_script_and_separate_package_comparison(self):
        script = self.addon / "editor_bridge.gd"
        script.unlink()
        status, result = self.doctor()
        self.assertEqual(status, 1)
        self.assertFalse(result["has_addon"])
        self.assertFalse(result["addon_matches"])
        self.assertEqual(self.install(force=True), 0)
        script.write_bytes(b"# modified\n")
        status, result = self.doctor()
        self.assertEqual(status, 1)
        self.assertTrue(result["has_addon"])
        self.assertFalse(result["addon_matches"])

    def test_offline_status_and_invalid_port(self):
        with mock.patch.object(bridge.socket, "create_connection") as dial:
            self.assertEqual(self.doctor()[0], 0)
            for value in ("-1", "0", "65536"):
                self.assertEqual(self.doctor("--port", value)[0], 1)
            with mock.patch.dict(os.environ, {bridge.PORT_ENV: "not a port"}):
                self.assertEqual(self.doctor()[0], 1)
            self.assertFalse(bridge.Bridge(self.project, 0).call("ping")["ok"])
            self.assertFalse(bridge.Bridge(self.project, 1, host="invalid.invalid").call("ping")["ok"])
            dial.assert_not_called()

    def test_removal_leaves_saved_scene_and_project_untouched(self):
        saved = self.project / "saved.tscn"
        data = b'[gd_scene format=3]\n[node name="Saved" type="Node3D"]\n'
        saved.write_bytes(data)
        for name in ("editor_bridge.gd", "plugin.cfg"):
            (self.addon / name).unlink()
        self.addon.rmdir()
        self.key.unlink()
        self.assertEqual(self.doctor()[0], 1)
        self.assertEqual(saved.read_bytes(), data)
        self.assertEqual(self.install(), 0)
        self.assertEqual(saved.read_bytes(), data)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Plugin bundle rules: the reference implementation must accept a good bundle
and refuse each bad one for the documented reason.

Nothing here touches Cyanide itself; it pins PLUGIN-BUNDLE-FORMAT.md, which
plugin_bundle.m implements. A rule that drifts in one place fails here first.
"""
import json
import tempfile
import unittest
import zipfile
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools/cyplug"))
import cyplug  # noqa: E402

GOOD_JS = b'//@param:slider|Density|Density|60\nlog("hello");\n'


def manifest(**overrides):
    base = {"spec": 1, "id": "com.you.snow", "name": "Snow", "version": "1.0", "kind": "script"}
    base.update(overrides)
    return base


def build(entries, out):
    with zipfile.ZipFile(out, "w") as zf:
        for name, data in entries.items():
            zf.writestr(name, data)
    return out


class BundleRules(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def assertRefused(self, entries, needle):
        archive = build(entries, self.dir / "bad.cyplug")
        with self.assertRaises(cyplug.Refused) as caught:
            cyplug.validate_archive(archive)
        self.assertIn(needle, str(caught.exception))

    def test_a_script_bundle_passes(self):
        archive = build({"bundle.json": json.dumps(manifest()).encode(), "main.js": GOOD_JS},
                        self.dir / "good.cyplug")
        info = cyplug.validate_archive(archive)
        self.assertEqual(info["kind"], "script")
        self.assertEqual(info["entry"], "main.js")

    def test_a_declared_hash_must_match(self):
        declared = [{"path": "main.js", "sha256": "0" * 64}]
        self.assertRefused({"bundle.json": json.dumps(manifest(files=declared)).encode(),
                            "main.js": GOOD_JS}, "does not match its declared sha256")

    def test_strict_mode_refuses_extras(self):
        declared = [{"path": "main.js", "sha256": cyplug._sha256(GOOD_JS)}]
        self.assertRefused({"bundle.json": json.dumps(manifest(files=declared)).encode(),
                            "main.js": GOOD_JS,
                            "extra.txt": b"hi"}, "no extras are allowed")

    def test_a_bad_id_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(id="Not Reverse DNS")).encode(),
                            "main.js": GOOD_JS}, "reverse-DNS")

    def test_a_single_label_id_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(id="snow")).encode(),
                            "main.js": GOOD_JS}, "reverse-DNS")

    def test_a_bad_version_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(version="1")).encode(),
                            "main.js": GOOD_JS}, '"version"')

    def test_an_unknown_kind_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(kind="dylib")).encode(),
                            "main.js": GOOD_JS}, '"kind"')

    def test_a_missing_entry_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(entry="other.js")).encode(),
                            "main.js": GOOD_JS}, "does not contain")

    def test_a_non_js_entry_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(entry="main.txt")).encode(),
                            "main.txt": GOOD_JS}, "relative .js path")

    def test_compiled_code_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest(kind="native")).encode(),
                            "src/snow.dylib": b"\xcf\xfa\xed\xfe"}, "compiled code")

    def test_a_missing_manifest_is_refused(self):
        self.assertRefused({"main.js": GOOD_JS}, "no bundle.json")

    def test_traversal_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest()).encode(),
                            "../escape.js": GOOD_JS}, "'..' component")

    def test_an_absolute_path_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest()).encode(),
                            "/tmp/escape.js": GOOD_JS}, "not a plain relative path")

    def test_too_many_files_are_refused(self):
        entries = {"bundle.json": json.dumps(manifest()).encode(), "main.js": GOOD_JS}
        for index in range(cyplug.MAX_ENTRIES):
            entries[f"assets/a{index}.txt"] = b"x"
        self.assertRefused(entries, "at most 256 files")

    def test_a_big_script_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest()).encode(),
                            "main.js": b"x" * (cyplug.MAX_SCRIPT_BYTES + 1)}, "the limit is")

    def test_an_empty_file_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest()).encode(),
                            "main.js": GOOD_JS, "assets/empty.txt": b""}, "is empty")

    def test_a_non_utf8_script_is_refused(self):
        self.assertRefused({"bundle.json": json.dumps(manifest()).encode(),
                            "main.js": b"\xff\xfe\x00bad"}, "not UTF-8")

    def test_pack_js_round_trips(self):
        script = self.dir / "snowflakes.js"
        script.write_bytes(GOOD_JS)
        out = self.dir / "snow.cyplug"
        cyplug.main(["pack-js", "--js", str(script), "--id", "com.you.snow",
                     "--name", "Snow", "--version", "1.0", str(out)])
        info = cyplug.validate_archive(out)
        self.assertEqual(info["id"], "com.you.snow")
        self.assertEqual(info["entries"]["main.js"], GOOD_JS)

    def test_a_folder_around_the_manifest_is_looked_into(self):
        archive = build({"snow/bundle.json": json.dumps(manifest()).encode(),
                         "snow/main.js": GOOD_JS}, self.dir / "nested.cyplug")
        info = cyplug.validate_archive(archive)
        self.assertEqual(info["prefix"], "snow/")
        self.assertEqual(info["entry"], "snow/main.js")


if __name__ == "__main__":
    unittest.main(verbosity=2)

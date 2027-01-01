#!/usr/bin/env python3
"""Native plugin bundles: the generator that compiles them in, and the rules a
bundle has to meet to get there.

Covers scripts/plugin_native_gen.py (record table, includes, staleness) and the
`kind: "native"` half of PLUGIN-BUNDLE-FORMAT.md. Nothing here compiles
Objective-C; that is the build's job, and the CI build is the test for it.
"""
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
GEN = ROOT / "scripts/plugin_native_gen.py"
sys.path.insert(0, str(ROOT / "tools/cyplug"))
import cyplug  # noqa: E402

GOOD_SOURCE = b"""#import <Foundation/Foundation.h>\n@interface P : NSObject\n@end\n@implementation P\n@end\n"""


def native_manifest(**overrides):
    base = {
        "spec": 1,
        "id": "com.you.gravity",
        "name": "Gravity",
        "version": "1.0",
        "kind": "native",
        "native": {"class": "CyanideGravityPlugin", "sources": ["src/gravity.m"]},
    }
    base.update(overrides)
    return base


class Generator(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "Cyanide" / "tweaks").mkdir(parents=True)

    def tearDown(self):
        self.tmp.cleanup()

    def add_plugin(self, ident="com.you.gravity", klass="CyanideGravityPlugin",
                   name="Gravity", version="1.0", source="src/gravity.m",
                   manifest_extra=None, write_source=True):
        folder = self.root / "plugins" / "native" / ident
        (folder / "src").mkdir(parents=True)
        body = native_manifest(id=ident, name=name, version=version)
        body["native"]["class"] = klass
        body["native"]["sources"] = [source]
        if manifest_extra:
            body.update(manifest_extra)
        (folder / "bundle.json").write_text(json.dumps(body), encoding="utf-8")
        if write_source:
            target = folder / source
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(GOOD_SOURCE)
        return folder

    def run_gen(self, *args):
        return subprocess.run([sys.executable, str(GEN), "--root", str(self.root), *args],
                              capture_output=True, text=True)

    def generated(self):
        return (self.root / "Cyanide/tweaks/PluginNativeGenerated.m").read_text("utf-8")

    def test_empty_tree_generates_an_empty_table(self):
        result = self.run_gen()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.generated()
        self.assertIn("#define PLUGIN_NATIVE_RECORD_COUNT 0", text)
        self.assertNotIn("#include \"../../plugins/", text)

    def test_one_plugin_is_included_and_published(self):
        self.add_plugin()
        result = self.run_gen()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.generated()
        self.assertIn('#include "../../plugins/native/com.you.gravity/src/gravity.m"', text)
        self.assertIn("#define PLUGIN_NATIVE_RECORD_COUNT 1", text)
        self.assertIn('{ "com.you.gravity", "Gravity", "1.0", "CyanideGravityPlugin" }', text)

    def test_two_plugins_keep_their_order(self):
        self.add_plugin(ident="com.you.a", klass="APlugin", name="A")
        self.add_plugin(ident="com.you.b", klass="BPlugin", name="B")
        self.assertEqual(self.run_gen().returncode, 0)
        text = self.generated()
        self.assertIn("#define PLUGIN_NATIVE_RECORD_COUNT 2", text)
        self.assertLess(text.index('"com.you.a"'), text.index('"com.you.b"'))

    def test_check_reports_a_stale_file(self):
        self.add_plugin()
        self.assertEqual(self.run_gen("--check").returncode, 1)
        self.run_gen()
        self.assertEqual(self.run_gen("--check").returncode, 0)

    def test_sources_default_to_src_wildcard(self):
        folder = self.add_plugin()
        body = json.loads((folder / "bundle.json").read_text("utf-8"))
        del body["native"]["sources"]
        (folder / "bundle.json").write_text(json.dumps(body), encoding="utf-8")
        self.assertEqual(self.run_gen().returncode, 0)
        self.assertIn("src/gravity.m", self.generated())

    def test_a_folder_not_named_after_its_id_is_refused(self):
        folder = self.add_plugin(ident="com.you.gravity")
        (folder / "bundle.json").write_text(
            json.dumps(native_manifest(id="com.you.other")), encoding="utf-8")
        result = self.run_gen()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("named after the id", result.stderr)

    def test_a_script_bundle_in_the_native_folder_is_refused(self):
        folder = self.add_plugin()
        body = json.loads((folder / "bundle.json").read_text("utf-8"))
        body["kind"] = "script"
        (folder / "bundle.json").write_text(json.dumps(body), encoding="utf-8")
        result = self.run_gen()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('kind "native"', result.stderr)

    def test_a_missing_source_is_refused(self):
        self.add_plugin(source="src/gone.m", write_source=False)
        result = self.run_gen()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not exist", result.stderr)

    def test_a_source_outside_the_bundle_is_refused(self):
        folder = self.add_plugin()
        body = json.loads((folder / "bundle.json").read_text("utf-8"))
        body["native"]["sources"] = ["../../elsewhere.m"]
        (folder / "bundle.json").write_text(json.dumps(body), encoding="utf-8")
        result = self.run_gen()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside the bundle", result.stderr)

    def test_a_bad_class_name_is_refused(self):
        self.add_plugin(klass="not a class")
        result = self.run_gen()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("plain Objective-C class name", result.stderr)


class NativeBundleRules(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, entries):
        archive = self.dir / "bundle.cyplug"
        with zipfile.ZipFile(archive, "w") as zf:
            for name, data in entries.items():
                zf.writestr(name, data)
        try:
            return cyplug.validate_archive(archive), None
        except cyplug.Refused as exc:
            return None, str(exc)

    def test_a_good_native_bundle_passes(self):
        info, error = self.check({
            "bundle.json": json.dumps(native_manifest()).encode(),
            "src/gravity.m": GOOD_SOURCE,
        })
        self.assertIsNone(error)
        self.assertEqual(info["kind"], "native")

    def test_native_without_class_is_refused(self):
        body = native_manifest()
        del body["native"]["class"]
        _, error = self.check({"bundle.json": json.dumps(body).encode(),
                               "src/gravity.m": GOOD_SOURCE})
        self.assertIn("native.class", error)

    def test_native_source_not_in_archive_is_refused(self):
        _, error = self.check({"bundle.json": json.dumps(native_manifest()).encode(),
                               "src/other.m": GOOD_SOURCE})
        self.assertIn("which the archive does not contain", error)

    def test_native_without_any_source_is_refused(self):
        body = native_manifest()
        del body["native"]["sources"]
        _, error = self.check({"bundle.json": json.dumps(body).encode(),
                               "src/nothing.h": b"// header only\n"})
        self.assertIn("at least one .m", error)

    def test_a_compiled_binary_is_still_refused(self):
        _, error = self.check({"bundle.json": json.dumps(native_manifest()).encode(),
                               "src/gravity.m": GOOD_SOURCE,
                               "src/gravity.dylib": b"\xcf\xfa\xed\xfe"})
        self.assertIn("compiled code", error)


class ShippedExample(unittest.TestCase):
    def test_the_example_bundle_still_validates(self):
        info = cyplug.validate_archive(ROOT / "examples" / "hello-native-1.0.cyplug")
        self.assertEqual(info["kind"], "native")

    def test_the_example_plugin_is_compiled_into_this_tree(self):
        text = (ROOT / "Cyanide/tweaks/PluginNativeGenerated.m").read_text("utf-8")
        self.assertIn("com.cyanide.example", text)
        self.assertIn("CyanideExampleNativePlugin", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)

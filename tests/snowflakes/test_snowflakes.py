#!/usr/bin/env python3
"""Snowflakes: the plugin only uses helpers the repo actually declares, and it
keeps the contract every other tweak in Cyanide/tweaks keeps.

Run from the repository root:
    python3 tests/snowflakes/test_snowflakes.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HEADER = ROOT / "Cyanide/tweaks/snowflakes.h"
SOURCE = ROOT / "Cyanide/tweaks/snowflakes.m"

# Where the RemoteCall-side helpers are declared. Every r_/cyl_/log_ call in the
# tweak has to appear in one of these, or it will not link.
DECLARATIONS = [
    "Cyanide/tweaks/remote_objc.h",
    "Cyanide/tweaks/cylinder_home.h",
    "Cyanide/tweaks/sb_walk.h",
    "Cyanide/LogTextView.h",
    "Cyanide/TaskRop/RemoteCall.h",
]


def declared_names():
    names = set()
    for rel in DECLARATIONS:
        text = (ROOT / rel).read_text()
        for match in re.finditer(r"\b([a-zA-Z_][a-zA-Z0-9_]*)\s*\(", text):
            names.add(match.group(1))
    return names


class SnowflakesTests(unittest.TestCase):
    def setUp(self):
        self.source = SOURCE.read_text()
        self.header = HEADER.read_text()

    def test_every_remote_helper_is_declared_by_the_repo(self):
        used = set(re.findall(r"\b((?:r|cyl|sb|log|kernel)_[a-zA-Z0-9_]+)\s*\(", self.source))
        missing = sorted(used - declared_names())
        self.assertEqual(missing, [], f"undeclared helpers: {missing}")

    def test_the_entry_points_match_the_header(self):
        for name in ("snowflakes_apply_in_session", "snowflakes_stop_in_session",
                     "snowflakes_is_running_in_session"):
            self.assertIn(name + "(", self.header)
            self.assertIn("bool " + name + "(", self.source)
        # Teardown drops state without talking to SpringBoard: void, not bool.
        self.assertIn("void snowflakes_forget_remote_state(void)", self.header)
        self.assertIn("void snowflakes_forget_remote_state(void)", self.source)

    def test_struct_and_float_arguments_only_travel_the_raw_path(self):
        # A CGRect or a CGFloat passed through r_msg2_main would land in x0-x7 and
        # read as garbage: those two setters must go through a raw helper.
        for setter in ("setFrame:", "setBounds:", "setPosition:", "setOpacity:",
                       "setContentsScale:", "setDuration:", "setRepeatCount:", "setTimeOffset:"):
            for receiver in ("layer", "field", "flake", "mask", "anim"):
                self.assertNotIn('r_msg2_main(%s, "%s"' % (receiver, setter), self.source,
                                 f"{setter} carries a struct or a float")

    def test_nothing_is_left_running(self):
        # Snow is animated by the render server, so there is no timer and no live
        # loop: the source must not carry either.
        for token in ("setInterval", "dispatch_source_create", "while (1)"):
            self.assertNotIn(token, self.source)

    def test_stopping_finds_the_layer_by_name(self):
        # Cyanide may have been restarted between apply and stop, so the layer is
        # looked up by name in the live windows instead of a cached handle.
        self.assertIn('SNOW_LAYER_NAME', self.source)
        stop = self.source[self.source.index("bool snowflakes_stop_in_session"):]
        self.assertIn("snow_layer_named", stop)

    def test_the_colour_comes_from_the_layer_not_from_a_tinted_image(self):
        # The symbol's CGImage is an alpha mask with black pixels, and
        # -imageWithTintColor: does not bake the colour into that CGImage: every
        # flake drew black whatever colours were configured. The flake layer gets
        # the colour as its background and the glyph as its mask instead.
        self.assertNotIn("imageWithTintColor", self.source.split("snow_flake_image")[1])
        self.assertIn('snow_set_object(mask, "setContents:", glyph)', self.source)
        self.assertIn('snow_set_object(face, "setMask:", mask)', self.source)
        self.assertIn('if (glyph) {', self.source)
        # The glyph is the flake; no extra halo is drawn beside it. A plain dot is
        # kept only for a build without the symbol.
        self.assertIn('if (!glyph) {', self.source)
        self.assertNotIn('setCornerRadius:", points * 0.675', self.source)

    def test_layer_colours_are_cgcolors(self):
        # -backgroundColor is a CGColorRef: a UIColor there paints nothing, which
        # is how 50 flakes could be placed with no pixel on screen.
        self.assertIn('r_msg2_main(color, "CGColor", 0, 0, 0, 0)', self.source)
        self.assertNotIn('"setBackgroundColor:", color)', self.source)

    def test_the_flakes_hang_off_the_named_container(self):
        # One named container per window is what Stop and "is it running" find, so
        # the flakes have to be its children rather than loose siblings.
        place = self.source[self.source.index("static int snow_place_flakes"):]
        # The forward declaration near the top is not the definition.
        place = place[:place.index("static uint64_t snow_layer_named(uint64_t windowLayer)")]
        self.assertIn('snow_set_string(field, "setName:", SNOW_LAYER_NAME)', place)
        self.assertIn('r_msg2_main(field, "addSublayer:", flake', place)
        self.assertIn('r_msg2_main(windowLayer, "addSublayer:", field', place)

    def test_the_lock_screen_is_found_without_being_visible(self):
        # Run happens while the phone is unlocked, so the Lock Screen window is
        # hidden: it has to be matched by class name before the visibility pass,
        # otherwise it could never be a target.
        lock = self.source[self.source.index("uint64_t lock = 0;"):]
        lock = lock[:lock.index("uint64_t top = 0, iconsWindow = 0")]
        self.assertIn("snow_window_is_lock(windows[i])", lock)
        self.assertNotIn('snow_bool_ret(windows[i], "isHidden")', lock)
        self.assertIn("CoverSheet", self.source)
        self.assertIn("object_getClass", self.source)

    def test_header_guard_and_limits(self):
        self.assertIn("#ifndef snowflakes_h", self.header)
        self.assertIn("#define snowflakes_h", self.header)
        self.assertIn("SNOWFLAKES_DENSITY_MIN", self.header)
        self.assertIn("SNOWFLAKES_SIZE_MAX", self.header)


if __name__ == "__main__":
    unittest.main(verbosity=2)

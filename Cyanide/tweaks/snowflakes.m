//
//  snowflakes.m
//  Cyanide
//
//  See snowflakes.h.
//
//  How it works, and why it is done this way:
//
//  A tweak here never draws anything itself -- it asks SpringBoard, over
//  RemoteCall, to build objects that SpringBoard then animates. Snow is one
//  CALayer per flake, each with a CABasicAnimation on position.y: CoreAnimation's
//  render server moves them from then on, so the effect costs a few round trips
//  per flake once and nothing while it runs. That matters: every r_msg_main hop
//  is ~23 RemoteCall round trips (see remote_objc.h).
//
//  This build has no working CAEmitterLayer: on iOS 27 / iPhone15,3 an emitter
//  configured correctly (cells attached, birthRate, contents, lifetime, velocity,
//  opacity all read back right) never drew a single flake. Plain CALayers with an
//  animation do work, so that is what this file builds.
//
//  Colour comes from the layer, not from the image. The flake bitmap is SF
//  Symbol "snowflake", whose CGImage is an alpha mask with black pixels; tinting
//  it (-imageWithTintColor:renderingMode:) did not take effect and every flake
//  drew black, whatever colour was configured. So each flake is a layer whose
//  -backgroundColor is the configured colour, and the glyph is only an optional
//  face drawn on top of it through a mask. The glyph is best-effort: without it
//  the flake is a plain coloured dot, which still falls and still has the
//  configured colour, instead of nothing at all.
//
//  Drawing our own flake is not the way out: every CG function that takes a
//  struct (CGContextFillEllipseInRect, and so on) is unreachable from here --
//  r_dlsym_call only fills x0-x7, so anything passed in FP registers (a CGRect is
//  four doubles) cannot be passed. Struct and float arguments only survive on the
//  r_msg2_main_raw path, which goes through NSInvocation and therefore honours
//  the ABI. Everything below sticks to that: floats and structs go through the
//  raw path, pointers and integers through the ordinary one.
//
//  Placement: one named container layer is added to the window's own layer, above
//  its other sublayers, so the snow covers the icons, not just the wallpaper; the
//  flakes are its children. A CALayer never takes part in hit-testing, so the
//  screen stays usable while the snow falls.
//
//  Finding it again: the layer carries a name (SNOW_LAYER_NAME). Stopping, and
//  the "is it still running" check, look for that name in each window's
//  sublayers instead of trusting a handle kept in this app: Cyanide can be
//  closed and reopened while the snow stays up, exactly like SpringBoard Tools
//  and the theme engine.
//

#import "snowflakes.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <Foundation/Foundation.h>
#import <math.h>
#import <stdio.h>
#import <string.h>

#define SNOW_LAYER_NAME "CyanideSnowV1"
#define SNOW_FLAKE_ANIM_NAME "CyanideSnowFall"
#define SNOW_MAX_WINDOWS 8
// Flake size in points at 100%: 22pt reads as a snowflake on this screen.
#define SNOW_FLAKE_POINTS 22.0

typedef struct { double x, y, w, h; } SnowRect;    // CGRect
typedef struct { double x, y; } SnowPoint;         // CGPoint
typedef struct { double w, h; } SnowSize;          // CGSize

static uint64_t g_snow_image;                      // CGImageRef, kept alive by ...
static uint64_t g_snow_image_owner;                // ... the UIImage we retained

static SnowRect snow_window_bounds(uint64_t layer);   // -bounds as a CGRect
static double snow_screen_scale(void);
static uint64_t snow_layer_named(uint64_t windowLayer);   // -sublayers walk by -name
static bool snow_class_name(uint64_t obj, char *out, size_t outLen);   // runtime class name

// ============================================================================
// MARK: - Small helpers
// ============================================================================

static bool snow_is_kind_of(uint64_t obj, uint64_t cls)
{
    if (!r_is_objc_ptr(obj) || !r_is_objc_ptr(cls)) return false;
    return (r_msg2_main(obj, "isKindOfClass:", cls, 0, 0, 0) & 0xff) != 0;
}

// A float property. NSInvocation carries it in s0 where it belongs.
static bool snow_set_float(uint64_t obj, const char *sel, float value)
{
    if (!r_is_objc_ptr(obj) || !sel) return false;
    r_msg2_main_raw(obj, sel, &value, sizeof(value), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

// A CGFloat property, which is a double argument: -zPosition, -opacity and
// -contentsScale go through here.
static bool snow_set_double(uint64_t obj, const char *sel, double value)
{
    if (!r_is_objc_ptr(obj) || !sel) return false;
    r_msg2_main_raw(obj, sel, &value, sizeof(value), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

static bool snow_set_point(uint64_t obj, const char *sel, double x, double y)
{
    SnowPoint point = {x, y};
    r_msg2_main_raw(obj, sel, &point, sizeof(point), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

static bool snow_set_rect(uint64_t obj, const char *sel, double x, double y, double w, double h)
{
    SnowRect rect = {x, y, w, h};
    r_msg2_main_raw(obj, sel, &rect, sizeof(rect), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

// An object argument: the pointer itself travels as one 8-byte slot.
static bool snow_set_object(uint64_t obj, const char *sel, uint64_t value)
{
    if (!r_is_objc_ptr(obj) || !sel) return false;
    r_msg2_main_raw(obj, sel, &value, sizeof(value), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

// "line", "surface", and so on: a settable CALayer property whose value is a
// string, passed as a retained NSString that the setter copies.
static bool snow_set_string(uint64_t obj, const char *sel, const char *value)
{
    uint64_t string = r_nsstr_retained(value);
    if (!r_is_objc_ptr(string)) return false;
    const bool ok = snow_set_object(obj, sel, string);
    r_release(string);
    return ok;
}

static double snow_screen_scale(void)
{
    double scale = 0;
    uint64_t screen = r_msg2_main(r_class("UIScreen"), "mainScreen", 0, 0, 0, 0);
    if (r_is_objc_ptr(screen))
        r_msg2_main_struct_ret(screen, "scale", &scale, sizeof(scale),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    if (!(scale >= 1 && scale <= 4)) scale = 2.0;
    return scale;
}

// A double the render server can animate: CABasicAnimation's fromValue/toValue
// are objects, so the number travels as an NSNumber.
static uint64_t snow_number(double value)
{
    return r_msg2_main_raw(r_class("NSNumber"), "numberWithDouble:", &value, sizeof(value),
                           NULL, 0, NULL, 0, NULL, 0);
}

// ============================================================================
// MARK: - Windows
// ============================================================================

static int snow_windows(uint64_t *out, int cap)
{
    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app)) return 0;
    int written = 0;
    uint64_t windows = r_msg2_main(app, "windows", 0, 0, 0, 0);
    if (r_is_objc_ptr(windows)) {
        const uint64_t count = r_msg2_main(windows, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < count && written < cap; i++) {
            uint64_t window = r_msg2_main(windows, "objectAtIndex:", i, 0, 0, 0);
            if (r_is_objc_ptr(window)) out[written++] = window;
        }
    }
    // A scene-based SpringBoard can leave -windows empty. -keyWindow is the
    // only handle UIKit still hands out then, and it is the window on screen.
    if (written == 0) {
        uint64_t key = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
        if (r_is_objc_ptr(key)) out[written++] = key;
    }
    return written;
}

// The home screen window is the one that holds an SBHomeScreenView -- it can be
// a direct subview or one level further in, depending on the build.
static bool snow_window_is_home(uint64_t window)
{
    uint64_t cls = r_class("SBHomeScreenView");
    if (!r_is_objc_ptr(window) || !r_is_objc_ptr(cls)) return false;
    uint64_t subviews = r_msg2_main(window, "subviews", 0, 0, 0, 0);
    const uint64_t count = r_is_objc_ptr(subviews) ? r_msg2_main(subviews, "count", 0, 0, 0, 0) : 0;
    for (uint64_t i = 0; i < count && i < 8; i++) {
        uint64_t view = r_msg2_main(subviews, "objectAtIndex:", i, 0, 0, 0);
        if (snow_is_kind_of(view, cls)) return true;
        uint64_t deeper = r_msg2_main(view, "subviews", 0, 0, 0, 0);
        const uint64_t inner = r_is_objc_ptr(deeper) ? r_msg2_main(deeper, "count", 0, 0, 0, 0) : 0;
        for (uint64_t j = 0; j < inner && j < 8; j++)
            if (snow_is_kind_of(r_msg2_main(deeper, "objectAtIndex:", j, 0, 0, 0), cls)) return true;
    }
    return false;
}

// The runtime class name of an object, read in SpringBoard: object_getClass ->
// class_getName -> strdup, and the copy is read back and freed here.
static bool snow_class_name(uint64_t obj, char *out, size_t outLen)
{
    if (!r_is_objc_ptr(obj) || !out || outLen == 0) return false;
    out[0] = '\0';
    uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass", obj, 0, 0, 0, 0, 0, 0, 0);
    if (!r_is_objc_ptr(cls)) return false;
    uint64_t name = r_dlsym_call(R_TIMEOUT, "class_getName", cls, 0, 0, 0, 0, 0, 0, 0);
    if (!name) return false;
    uint64_t copy = r_dlsym_call(R_TIMEOUT, "strdup", name, 0, 0, 0, 0, 0, 0, 0);
    if (!copy) return false;
    const bool ok = remote_read_string(copy, out, outLen);
    r_free(copy);
    return ok && out[0] != '\0';
}

// The Lock Screen is the cover sheet: its window (SBCoverSheetWindow on some
// builds, a CoverSheet-framework subclass on others) is hidden while the phone is
// unlocked, so it is matched by class name rather than by being on screen.
static bool snow_window_is_lock(uint64_t window)
{
    if (!r_is_objc_ptr(window)) return false;
    if (snow_is_kind_of(window, r_class("SBCoverSheetWindow"))) return true;
    char name[96] = {0};
    if (!snow_class_name(window, name, sizeof(name))) return false;
    return strstr(name, "CoverSheet") || strstr(name, "LockScreen");
}

// ============================================================================
// MARK: - The flake
// ============================================================================

// "#RRGGBB" as a UIColor. Unparsable or missing: plain white, which is what the
// tweak used before the colour became a setting.
static uint64_t snow_color_from_hex(const char *hex)
{
    double r = 1.0, g = 1.0, b = 1.0, a = 1.0;
    const char *digits = hex;
    if (digits && *digits == '#') digits++;
    unsigned int value = 0;
    if (digits && strlen(digits) >= 6 && sscanf(digits, "%6x", &value) == 1) {
        r = ((value >> 16) & 0xFF) / 255.0;
        g = ((value >> 8) & 0xFF) / 255.0;
        b = (value & 0xFF) / 255.0;
    }
    return r_msg2_main_raw(r_class("UIColor"), "colorWithRed:green:blue:alpha:",
                           &r, sizeof(r), &g, sizeof(g), &b, sizeof(b), &a, sizeof(a));
}

// The symbol's CGImage, used only as the shape drawn on top of a coloured layer.
// It is kept alive by retaining the UIImage that owns it: -CGImage is borrowed and
// a CGImageRetain through dlsym did not survive the hop, so the owner is what we
// hold. Returns 0 when this build has no usable symbol, which is not fatal: the
// flakes are coloured layers in their own right and fall back to plain dots.
static uint64_t snow_flake_image(void)
{
    if (g_snow_image) return g_snow_image;

    static const char *const candidates[] = { "snowflake", "cloud.snow", "wind.snow" };
    uint64_t image = 0;
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]) && !r_is_objc_ptr(image); i++) {
        uint64_t name = r_nsstr_retained(candidates[i]);
        if (!r_is_objc_ptr(name)) continue;
        image = r_msg2_main(r_class("UIImage"), "systemImageNamed:", name, 0, 0, 0);
        r_release(name);
    }
    if (!r_is_objc_ptr(image)) {
        log_user("[SNOW] This build has no snowflake symbol; falling back to round flakes.\n");
        return 0;
    }

    // -systemImageNamed: hands back an autoreleased image. Retain it so the
    // CGImage below stays valid after this call returns; ARC never sees the call.
    r_msg2_main(image, "retain", 0, 0, 0, 0);
    g_snow_image_owner = image;

    uint64_t cgImage = r_msg2_main(image, "CGImage", 0, 0, 0, 0);
    if (!cgImage) {
        log_user("[SNOW] The snowflake symbol has no CGImage; falling back to round flakes.\n");
        return 0;
    }
    g_snow_image = cgImage;
    log_user("[SNOW] Snowflake glyph ready.\n");
    return cgImage;
}

// Every flake is a coloured CALayer of its own: -backgroundColor is the configured
// colour, so the colour can never fail to show the way a tinted image did. On top
// of it sits the glyph (as a masked coloured layer) when the build has one, so the
// flake still reads as a snowflake; without the glyph it is a soft round dot.
static int snow_place_flakes(uint64_t windowLayer, long density, uint64_t glyph,
                             const char *colorHex, long sizePercent)
{
    if (!r_is_objc_ptr(windowLayer)) return 0;

    const SnowRect bounds = snow_window_bounds(windowLayer);
    if (!(bounds.w >= 80 && bounds.h >= 80)) return 0;

    const uint64_t color = snow_color_from_hex(colorHex);
    if (!r_is_objc_ptr(color)) {
        log_user("[SNOW] The colour %s could not be built.\n", colorHex ? colorHex : "(none)");
        return 0;
    }
    // -backgroundColor is a CGColorRef, not a UIColor: handing CALayer a UIColor
    // keeps the layers alive but paints nothing, which is how 50 flakes could be
    // placed and not one pixel show up.
    const uint64_t cgColor = r_msg2_main(color, "CGColor", 0, 0, 0, 0);
    if (!cgColor) {
        log_user("[SNOW] The colour %s has no CGColor.\n", colorHex ? colorHex : "(none)");
        return 0;
    }

    double points = SNOW_FLAKE_POINTS * (sizePercent / 100.0);
    if (points < 4) points = 4;
    if (points > 120) points = 120;

    // An existing field is dropped first: re-applying after a settings change has
    // to replace the snow, not stack a second snowfall on top of the first.
    uint64_t field = snow_layer_named(windowLayer);
    if (r_is_objc_ptr(field)) {
        uint64_t kids = r_msg2_main(field, "sublayers", 0, 0, 0, 0);
        if (r_is_objc_ptr(kids) && r_msg2_main(kids, "count", 0, 0, 0, 0) > 0)
            r_msg2_main(field, "removeFromSuperlayer", 0, 0, 0, 0);
    }

    field = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(field)) return 0;
    snow_set_string(field, "setName:", SNOW_LAYER_NAME);
    snow_set_rect(field, "setFrame:", bounds.x, bounds.y, bounds.w, bounds.h);
    snow_set_double(field, "setZPosition:", 1000.0);
    snow_set_float(field, "setOpacity:", 1.0f);
    r_msg2_main(field, "setHidden:", 0, 0, 0, 0);
    r_msg2_main(field, "setMasksToBounds:", 0, 0, 0, 0);
    r_msg2_main(windowLayer, "addSublayer:", field, 0, 0, 0);
    if (!r_last_main_ok()) {
        log_user("[SNOW] The window refused the snow container.\n");
        return 0;
    }

    long want = density / 2;
    if (want < 10) want = 10;
    if (want > 40) want = 40;

    const uint64_t keyPosition = r_nsstr_retained("position.y");
    const uint64_t animationName = r_nsstr_retained(SNOW_FLAKE_ANIM_NAME);
    const double screenScale = snow_screen_scale();
    int placed = 0;
    for (long i = 0; i < want; i++) {
        // An even spread from an irrational step: the flakes never line up in
        // columns, and they do not all start falling at the same moment.
        const double spread = fmod((double)i * 0.6180339887, 1.0);
        const double x = bounds.w * (0.04 + 0.92 * spread);
        const double duration = 9.0 + fmod((double)i * 0.37, 1.0) * 8.0;
        const double startY = -points * 2.0;
        const float flakeOpacity = (float)(0.6 + fmod((double)i * 0.29, 1.0) * 0.4);

        uint64_t flake = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
        if (!r_is_objc_ptr(flake)) break;
        snow_set_rect(flake, "setBounds:", 0, 0, points, points);
        snow_set_point(flake, "setPosition:", x, startY);
        snow_set_float(flake, "setOpacity:", flakeOpacity);

        // No halo behind the glyph: it drew as a second, darker dot next to every
        // snowflake. It is kept only for the case where this build has no glyph at
        // all, so the snow is round dots instead of nothing.
        if (!glyph) {
            uint64_t dot = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
            if (r_is_objc_ptr(dot)) {
                snow_set_rect(dot, "setBounds:", 0, 0, points, points);
                snow_set_point(dot, "setPosition:", points / 2.0, points / 2.0);
                snow_set_object(dot, "setBackgroundColor:", cgColor);
                snow_set_double(dot, "setCornerRadius:", points * 0.5);
                r_msg2_main(flake, "addSublayer:", dot, 0, 0, 0);
            }
        }

        // The flake itself: the symbol's alpha mask over the same colour.
        if (glyph) {
            uint64_t face = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
            uint64_t mask = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
            if (r_is_objc_ptr(face) && r_is_objc_ptr(mask)) {
                snow_set_rect(face, "setBounds:", 0, 0, points, points);
                snow_set_point(face, "setPosition:", points / 2.0, points / 2.0);
                snow_set_object(face, "setBackgroundColor:", cgColor);
                snow_set_rect(mask, "setBounds:", 0, 0, points, points);
                snow_set_point(mask, "setPosition:", points / 2.0, points / 2.0);
                snow_set_double(mask, "setContentsScale:", screenScale);
                snow_set_object(mask, "setContents:", glyph);
                snow_set_object(face, "setMask:", mask);
                r_msg2_main(flake, "addSublayer:", face, 0, 0, 0);
            }
        }
        r_msg2_main(field, "addSublayer:", flake, 0, 0, 0);

        uint64_t anim = r_msg2_main(r_class("CABasicAnimation"), "animationWithKeyPath:",
                                    keyPosition, 0, 0, 0);
        if (r_is_objc_ptr(anim)) {
            snow_set_object(anim, "setFromValue:", snow_number(startY));
            snow_set_object(anim, "setToValue:", snow_number(bounds.h + points * 2.0));
            snow_set_double(anim, "setDuration:", duration);
            // Start mid-fall, so the screen has snow on it immediately instead of
            // one bare moment before the first flakes arrive.
            snow_set_double(anim, "setTimeOffset:", fmod((double)i * 0.41, 1.0) * duration);
            snow_set_float(anim, "setRepeatCount:", 1.0e9f);
            r_msg2_main(anim, "setRemovedOnCompletion:", 0, 0, 0, 0);
            r_msg2_main(flake, "addAnimation:forKey:", anim, animationName, 0, 0);
        }
        placed++;
    }
    r_release(keyPosition);
    r_release(animationName);
    return placed;
}

// The named container is how Stop and "is it still running" find the snow after
// Cyanide was closed and reopened: the name is on the container, and the flakes
// are its children, so removing it takes them with it.
static uint64_t snow_layer_named(uint64_t windowLayer)
{
    if (!r_is_objc_ptr(windowLayer)) return 0;
    uint64_t layers = r_msg2_main(windowLayer, "sublayers", 0, 0, 0, 0);
    const uint64_t count = r_is_objc_ptr(layers) ? r_msg2_main(layers, "count", 0, 0, 0, 0) : 0;
    for (uint64_t i = 0; i < count && i < 64; i++) {
        uint64_t layer = r_msg2_main(layers, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(layer)) continue;
        uint64_t name = r_msg2_main(layer, "name", 0, 0, 0, 0);
        if (!r_is_objc_ptr(name)) continue;
        char text[32] = {0};
        if (r_read_nsstring(name, text, sizeof(text)) && strcmp(text, SNOW_LAYER_NAME) == 0)
            return layer;
    }
    return 0;
}

// ============================================================================
// MARK: - Entry points
// ============================================================================

// Every window that owns an icon list. The Home Screen one is among them, and
// so are the offscreen and snapshot windows SpringBoard keeps around for app
// launch animations -- which is why the caller still has to check visibility
// before choosing.
static int snow_icon_windows(uint64_t *out, int cap)
{
    uint64_t lists[16] = {0};
    const int n = sb_collect_views_in_windows_main(r_class("SBIconListView"), lists, 16);
    int written = 0;
    for (int i = 0; i < n && written < cap; i++) {
        uint64_t window = r_msg2_main(lists[i], "window", 0, 0, 0, 0);
        if (!r_is_objc_ptr(window)) continue;
        bool dup = false;
        for (int j = 0; j < written; j++) if (out[j] == window) dup = true;
        if (!dup) out[written++] = window;
    }
    return written;
}

// CGFloat and BOOL returns come back in x0, so the bits are read back as they
// are.
static double snow_double_ret(uint64_t obj, const char *sel)
{
    const uint64_t bits = r_msg2_main(obj, sel, 0, 0, 0, 0);
    double value = 0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static bool snow_bool_ret(uint64_t obj, const char *sel)
{
    return (r_msg2_main(obj, sel, 0, 0, 0, 0) & 0xff) != 0;
}

static SnowRect snow_window_bounds(uint64_t window)
{
    SnowRect bounds = {0};
    if (r_is_objc_ptr(window))
        r_msg2_main_struct_ret(window, "bounds", &bounds, sizeof(bounds),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    return bounds;
}

// One line per window in the log: the class, its level, and whether it is on the
// screen at all. This is what tells a window-that-is-not-showing problem apart
// from a flake-that-does-not-draw problem.
static void snow_window_log(uint64_t window, int index, bool icons)
{
    const SnowRect bounds = snow_window_bounds(window);
    char name[96] = {0};
    uint64_t description = r_msg2_main(window, "description", 0, 0, 0, 0);
    if (r_is_objc_ptr(description)) r_read_nsstring(description, name, sizeof(name));
    for (char *p = name; *p; p++) if (*p == '\n' || *p == '\r' || *p == '%') *p = ' ';
    char cls[96] = {0};
    snow_class_name(window, cls, sizeof(cls));
    log_user("[SNOW] window %d %s %s level=%.0f hidden=%d alpha=%.2f %.0fx%.0f icons=%d\n",
             index, cls[0] ? cls : "(unknown class)", name[0] ? name : "(unnamed)",
             snow_double_ret(window, "windowLevel"),
             snow_bool_ret(window, "isHidden") ? 1 : 0,
             snow_double_ret(window, "alpha"), bounds.w, bounds.h, icons ? 1 : 0);
}

static double snow_window_area(uint64_t window)
{
    if (!r_is_objc_ptr(window)) return 0;
    SnowRect bounds = {0};
    r_msg2_main_struct_ret(window, "bounds", &bounds, sizeof(bounds),
                           NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    if (!(bounds.w >= 80 && bounds.h >= 80)) return 0;
    return bounds.w * bounds.h;
}

// Last resort when no icon list answers: the biggest window is the one the user
// is looking at.
static uint64_t snow_largest_window(uint64_t *windows, int count)
{
    uint64_t best = 0;
    double bestArea = 0;
    for (int i = 0; i < count; i++) {
        const double area = snow_window_area(windows[i]);
        if (area > bestArea) { bestArea = area; best = windows[i]; }
    }
    return best;
}

bool snowflakes_apply_in_session(long density, long sizePercent, const char *colorHex, bool onLockScreen)
{
    if (density < SNOWFLAKES_DENSITY_MIN || density > SNOWFLAKES_DENSITY_MAX)
        density = SNOWFLAKES_DENSITY_DEFAULT;
    if (sizePercent < SNOWFLAKES_SIZE_MIN || sizePercent > SNOWFLAKES_SIZE_MAX)
        sizePercent = SNOWFLAKES_SIZE_DEFAULT;

    // 0 when this build has no usable symbol: the flakes then fall back to round
    // coloured dots, which is still snow, so this is not an error.
    uint64_t cgImage = snow_flake_image();

    uint64_t windows[SNOW_MAX_WINDOWS];
    const int count = snow_windows(windows, SNOW_MAX_WINDOWS);
    if (count == 0) {
        log_user("[SNOW] No window to put the snow on.\n");
        return false;
    }

    uint64_t iconWindows[SNOW_MAX_WINDOWS] = {0};
    const int iconCount = snow_icon_windows(iconWindows, SNOW_MAX_WINDOWS);

    double screenArea = 0;
    uint64_t screen = r_msg2_main(r_class("UIScreen"), "mainScreen", 0, 0, 0, 0);
    if (r_is_objc_ptr(screen)) {
        const SnowRect screenBounds = snow_window_bounds(screen);
        screenArea = screenBounds.w * screenBounds.h;
    }

    // Pick the window the user is actually looking at. A hidden, zero-alpha or
    // half-size window that merely owns an icon list would take the flakes with
    // it and show nothing, which is exactly how the snow can be "attached" and
    // still invisible.
    // Three targets, in the order they are tried:
    // 1. the topmost visible full-screen window, whatever it holds -- nothing
    //    can be drawn over it, so the snow is on the screen the user sees;
    // 2. the window that owns the icon list, when it is a different visible one
    //    (that is the Home Screen proper on some builds);
    // 3. the Lock Screen window, when that half is turned on.
    // A window that is hidden, transparent or smaller than half the screen is
    // skipped: attaching there is the "attached and invisible" failure.
    // The Lock Screen window is looked for first and on its own: while the phone
    // is unlocked (which is when Run is pressed) it is hidden and off screen, so
    // the visibility pass below would never pick it.
    uint64_t lock = 0;
    if (onLockScreen) {
        for (int i = 0; i < count; i++) {
            if (snow_window_is_lock(windows[i])) { lock = windows[i]; break; }
        }
        if (!lock) {
            // Some builds keep the cover sheet in a child scene, not in -windows:
            // fall back to the Lock Screen view itself and draw on its layer.
            static const char *const lockViews[] = { "SBLockScreenView", "CSCoverSheetView",
                                                     "SBUILockScreenView" };
            for (size_t v = 0; v < sizeof(lockViews) / sizeof(lockViews[0]) && !lock; v++) {
                uint64_t cls = r_class(lockViews[v]);
                if (!r_is_objc_ptr(cls)) continue;
                uint64_t views[4] = {0};
                if (sb_collect_views_in_windows_main(cls, views, 4) > 0) lock = views[0];
            }
            if (lock) log_user("[SNOW] Using the Lock Screen view for the snow.\n");
        }
        if (!lock) log_user("[SNOW] No Lock Screen window is reachable; the Lock Screen will not snow.\n");
        else log_user("[SNOW] Lock Screen window found (hidden=%d).\n",
                      snow_bool_ret(lock, "isHidden") ? 1 : 0);
    }

    uint64_t top = 0, iconsWindow = 0, fallback = 0;
    double topLevel = -1e9, iconLevel = -1e9, fallbackLevel = -1e9;
    for (int i = 0; i < count; i++) {
        bool icons = false;
        for (int k = 0; k < iconCount; k++) if (iconWindows[k] == windows[i]) icons = true;
        snow_window_log(windows[i], i, icons);

        const SnowRect bounds = snow_window_bounds(windows[i]);
        if (snow_bool_ret(windows[i], "isHidden")) continue;
        if (!(snow_double_ret(windows[i], "alpha") > 0.5)) continue;
        if (!(bounds.w * bounds.h >= screenArea * 0.4)) continue;

        const double level = snow_double_ret(windows[i], "windowLevel");
        if (level >= fallbackLevel) { fallbackLevel = level; fallback = windows[i]; }
        if (level >= topLevel) { topLevel = level; top = windows[i]; }
        if ((icons || snow_window_is_home(windows[i])) && level >= iconLevel) {
            iconLevel = level;
            iconsWindow = windows[i];
        }
    }
    if (!top) {
        top = fallback ? fallback : snow_largest_window(windows, count);
        log_user("[SNOW] No visible window to draw on; using the largest one.\n");
    }

    // Layers, not windows: the Lock Screen target may be a view's layer.
    uint64_t targets[3] = { top, iconsWindow, lock };
    int covered = 0, flakes = 0;
    for (int t = 0; t < 3; t++) {
        uint64_t window = targets[t];
        if (!r_is_objc_ptr(window)) continue;
        uint64_t windowLayer = r_msg2_main(window, "layer", 0, 0, 0, 0);
        if (!r_is_objc_ptr(windowLayer)) continue;
        bool dup = false;
        for (int k = 0; k < t; k++) {
            uint64_t other = targets[k] ? r_msg2_main(targets[k], "layer", 0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(other) && other == windowLayer) dup = true;
        }
        if (dup) continue;
        const int placed = snow_place_flakes(windowLayer, density, cgImage, colorHex, sizePercent);
        if (placed == 0) {
            log_user("[SNOW] target %d refused the snow.\n", t);
            continue;
        }
        covered++;
        flakes += placed;
        log_user("[SNOW] target %d: %d flake%s in %s of %ld%% size\n", t, placed,
                 placed == 1 ? "" : "s", colorHex ? colorHex : "(default colour)", sizePercent);
    }
    if (flakes == 0) {
        log_user("[SNOW] Nothing could be drawn on this build.\n");
        return false;
    }

    log_user("[SNOW] Snow is falling on %d window%s, %d flake%s.\n", covered,
             covered == 1 ? "" : "s", flakes, flakes == 1 ? "" : "s");
    return snowflakes_is_running_in_session();
}

bool snowflakes_stop_in_session(void)
{
    uint64_t windows[SNOW_MAX_WINDOWS];
    const int count = snow_windows(windows, SNOW_MAX_WINDOWS);
    bool ok = true, removed = false;
    for (int i = 0; i < count; i++) {
        uint64_t layer = snow_layer_named(r_msg2_main(windows[i], "layer", 0, 0, 0, 0));
        if (!r_is_objc_ptr(layer)) continue;
        r_msg2_main(layer, "removeFromSuperlayer", 0, 0, 0, 0);
        removed = true;
        if (!r_last_main_ok()) ok = false;
    }
    if (removed) log_user("[SNOW] The snow has stopped.\n");
    else printf("[SNOW] no snow layer was up\n");
    return ok;
}

void snowflakes_forget_remote_state(void)
{
    // The glyph is kept alive by the retained UIImage; releasing it here keeps the
    // owner variable meaningful and stops the bitmap outliving the process state.
    if (r_is_objc_ptr(g_snow_image_owner)) r_release(g_snow_image_owner);
    g_snow_image_owner = 0;
    g_snow_image = 0;
}

bool snowflakes_is_running_in_session(void)
{
    uint64_t windows[SNOW_MAX_WINDOWS];
    const int count = snow_windows(windows, SNOW_MAX_WINDOWS);
    for (int i = 0; i < count; i++)
        if (r_is_objc_ptr(snow_layer_named(r_msg2_main(windows[i], "layer", 0, 0, 0, 0))))
            return true;
    return false;
}

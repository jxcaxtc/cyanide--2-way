//
//  snowflakes.m
//  Cyanide
//
//  See snowflakes.h.
//
//  How it works, and why it is done this way:
//
//  A tweak here never draws anything itself -- it asks SpringBoard, over
//  RemoteCall, to build objects that SpringBoard then animates. Snow is a
//  CAEmitterLayer with one CAEmitterCell: CoreAnimation's render server moves
//  the flakes from then on, so the whole effect costs a couple of dozen
//  round trips once and nothing while it runs. That matters: every r_msg_main
//  hop is ~23 RemoteCall round trips (see remote_objc.h), and a live loop that
//  steps flakes one frame at a time would cost far more than the phone has.
//
//  The flake is not drawn either. UIKit already ships one: SF Symbol
//  "snowflake", tinted white with -imageWithTintColor:renderingMode:, and its
//  CGImage handed to the cell. Drawing our own would mean CGContext /
//  UIBezierPath work in SpringBoard, and every CG function that takes a struct
//  (CGContextFillEllipseInRect, and so on) is unreachable from here: r_dlsym_call
//  only fills x0-x7, so anything passed in FP registers (a CGRect is four
//  doubles) cannot be passed. Struct and float arguments only survive on the
//  r_msg2_main_raw path, which goes through NSInvocation and therefore honours
//  the ABI. Everything below sticks to that: floats and structs go through the
//  raw path, pointers and integers through the ordinary one.
//
//  Placement: the layer is added to the window's own layer, above its other
//  sublayers, so the snow covers the icons, not just the wallpaper. A CALayer
//  never takes part in hit-testing, so the screen stays usable while it falls.
//  autoresizingMask keeps it the size of the window when the phone rotates.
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
#define SNOW_MAX_WINDOWS 8
// The flake SF Symbol is rasterised at whatever size Apple ships; scale is
// worked out from the image itself, so this is only the size we want on screen.
#define SNOW_FLAKE_POINTS 22.0
// Flakes a second, per percent of density.
#define SNOW_FLAKES_PER_PERCENT 0.25
// Rotation must not leave a window-sized hole: CALayerWidthSizable | CALayerHeightSizable.
#define SNOW_AUTORESIZE 18

typedef struct { double x, y, w, h; } SnowRect;    // CGRect
typedef struct { double x, y; } SnowPoint;         // CGPoint
typedef struct { double w, h; } SnowSize;          // CGSize

static uint64_t g_snow_image;                      // CGImageRef, retained by us
static double g_snow_image_width;                  // its raster width in pixels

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

static bool snow_set_point(uint64_t obj, const char *sel, double x, double y)
{
    SnowPoint point = {x, y};
    r_msg2_main_raw(obj, sel, &point, sizeof(point), NULL, 0, NULL, 0, NULL, 0);
    return r_last_main_ok();
}

static bool snow_set_size(uint64_t obj, const char *sel, double w, double h)
{
    SnowSize size = {w, h};
    r_msg2_main_raw(obj, sel, &size, sizeof(size), NULL, 0, NULL, 0, NULL, 0);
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

static bool snow_window_is_lock(uint64_t window)
{
    return snow_is_kind_of(window, r_class("SBCoverSheetWindow"));
}

// ============================================================================
// MARK: - The flake
// ============================================================================

// UIKit's own snowflake, in white. Returns the CGImage (0 when this build has no
// such symbol, and then there is no snow rather than a wrong-looking one) and
// hands back the raster width the on-screen size has to be worked out from.
static uint64_t snow_flake_image(double *widthPx)
{
    if (widthPx) *widthPx = 0;
    if (g_snow_image) {
        if (widthPx) *widthPx = g_snow_image_width;
        return g_snow_image;
    }

    static const char *const candidates[] = { "snowflake", "cloud.snow", "wind.snow" };
    uint64_t image = 0;
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]) && !r_is_objc_ptr(image); i++) {
        uint64_t name = r_nsstr_retained(candidates[i]);
        if (!r_is_objc_ptr(name)) continue;
        image = r_msg2_main(r_class("UIImage"), "systemImageNamed:", name, 0, 0, 0);
        r_release(name);
    }
    if (!r_is_objc_ptr(image)) {
        printf("[SNOW] no snowflake symbol on this build\n");
        return 0;
    }

    uint64_t white = r_msg2_main(r_class("UIColor"), "whiteColor", 0, 0, 0, 0);
    if (!r_is_objc_ptr(white)) return 0;
    uint64_t mode = 1;    // UIImageRenderingModeAlwaysOriginal: keep the tint
    uint64_t tinted = r_msg2_main_raw(image, "imageWithTintColor:renderingMode:",
                                      &white, sizeof(white), &mode, sizeof(mode),
                                      NULL, 0, NULL, 0);
    if (!r_is_objc_ptr(tinted)) return 0;

    uint64_t cgImage = r_msg2_main(tinted, "CGImage", 0, 0, 0, 0);
    if (!cgImage) return 0;
    // -CGImage hands out a borrowed reference and the image itself is
    // autoreleased, so keep our own: the cells outlive this call by minutes.
    if (!r_dlsym_call(R_TIMEOUT, "CGImageRetain", cgImage, 0, 0, 0, 0, 0, 0, 0)) {
        printf("[SNOW] CGImageRetain failed\n");
        return 0;
    }

    SnowSize size = {0};
    r_msg2_main_struct_ret(tinted, "size", &size, sizeof(size),
                           NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    if (!(size.w >= 4 && size.w <= 4096)) size.w = 0;

    g_snow_image = cgImage;
    g_snow_image_width = size.w;
    if (widthPx) *widthPx = size.w;
    return cgImage;
}

// ============================================================================
// MARK: - Cell and layer
// ============================================================================

static bool snow_make_cell(uint64_t cgImage, double scale, uint64_t *outCell)
{
    uint64_t cell = r_msg2_main(r_class("CAEmitterCell"), "emitterCell", 0, 0, 0, 0);
    if (!r_is_objc_ptr(cell)) {
        printf("[SNOW] no CAEmitterCell\n");
        return false;
    }
    bool ok = snow_set_object(cell, "setContents:", cgImage);
    ok = snow_set_float(cell, "setBirthRate:", 1.0f) && ok;
    // Long enough to cross the tallest screen, with room for the slower flakes.
    ok = snow_set_float(cell, "setLifetime:", 14.0f) && ok;
    ok = snow_set_float(cell, "setLifetimeRange:", 6.0f) && ok;
    // Downward drift plus gravity: emissionLongitude 90 degrees is straight down
    // in a layer whose y grows downwards.
    ok = snow_set_float(cell, "setEmissionLongitude:", (float)M_PI_2) && ok;
    ok = snow_set_float(cell, "setEmissionRange:", 0.28f) && ok;
    ok = snow_set_float(cell, "setVelocity:", 26.0f) && ok;
    ok = snow_set_float(cell, "setVelocityRange:", 18.0f) && ok;
    ok = snow_set_float(cell, "setYAcceleration:", 26.0f) && ok;
    ok = snow_set_float(cell, "setScale:", (float)scale) && ok;
    ok = snow_set_float(cell, "setScaleRange:", (float)(scale * 0.55)) && ok;
    ok = snow_set_float(cell, "setSpin:", 0.5f) && ok;
    ok = snow_set_float(cell, "setSpinRange:", 1.0f) && ok;
    // Fade in and out instead of popping at the edges of the screen.
    ok = snow_set_float(cell, "setAlphaRange:", 0.30f) && ok;
    ok = snow_set_float(cell, "setAlphaSpeed:", -0.06f) && ok;
    if (!ok) {
        printf("[SNOW] the flake could not be configured\n");
        return false;
    }
    *outCell = cell;
    return true;
}

// A window's layer, turned into a snow field. `from` is an existing layer of
// ours; it is updated in place so repeated applies do not make the snow flicker.
static bool snow_attach(uint64_t window, long density, double scale,
                        uint64_t cgImage, uint64_t *existing)
{
    uint64_t windowLayer = r_msg2_main(window, "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(windowLayer)) return false;

    SnowRect bounds = {0};
    r_msg2_main_struct_ret(window, "bounds", &bounds, sizeof(bounds),
                           NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    if (!(bounds.w >= 80 && bounds.h >= 80)) {
        printf("[SNOW] window too small: %.0fx%.0f\n", bounds.w, bounds.h);
        return false;
    }

    const float birthRate = (float)(SNOW_FLAKES_PER_PERCENT * density);

    uint64_t layer = *existing;
    if (r_is_objc_ptr(layer)) {
        bool ok = snow_set_float(layer, "setBirthRate:", birthRate);
        uint64_t cells = r_msg2_main(layer, "emitterCells", 0, 0, 0, 0);
        if (ok && r_is_objc_ptr(cells) && r_msg2_main(cells, "count", 0, 0, 0, 0) > 0) {
            uint64_t cell = r_msg2_main(cells, "objectAtIndex:", 0, 0, 0, 0);
            if (r_is_objc_ptr(cell)) {
                ok = snow_set_float(cell, "setScale:", (float)scale) &&
                     snow_set_float(cell, "setScaleRange:", (float)(scale * 0.55));
            }
        }
        if (ok) return true;
        r_msg2_main(layer, "removeFromSuperlayer", 0, 0, 0, 0);
        *existing = 0;
        layer = 0;
    }

    if (!cgImage) return false;
    uint64_t cell = 0;
    if (!snow_make_cell(cgImage, scale, &cell)) return false;

    layer = r_msg2_main(r_class("CAEmitterLayer"), "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(layer)) {
        printf("[SNOW] no CAEmitterLayer\n");
        return false;
    }

    bool ok = snow_set_string(layer, "setName:", SNOW_LAYER_NAME);
    ok = snow_set_rect(layer, "setFrame:", bounds.x, bounds.y, bounds.w, bounds.h) && ok;
    ok = snow_set_string(layer, "setEmitterShape:", "line") && ok;
    ok = snow_set_string(layer, "setEmitterMode:", "surface") && ok;
    // A line across the top edge: emitterPosition is the centre of that line.
    ok = snow_set_point(layer, "setEmitterPosition:", bounds.w / 2.0, -24.0) && ok;
    ok = snow_set_size(layer, "setEmitterSize:", bounds.w * 1.2, 2.0) && ok;
    ok = snow_set_float(layer, "setBirthRate:", birthRate) && ok;
    r_msg2_main(layer, "setAutoresizingMask:", SNOW_AUTORESIZE, 0, 0, 0);

    uint64_t cells = r_msg2_main(r_class("NSArray"), "arrayWithObject:", cell, 0, 0, 0);
    ok = r_is_objc_ptr(cells) && snow_set_object(layer, "setEmitterCells:", cells) && ok;
    if (!ok) {
        printf("[SNOW] the snow field could not be configured\n");
        return false;
    }

    r_msg2_main(windowLayer, "addSublayer:", layer, 0, 0, 0);
    if (!r_last_main_ok()) {
        printf("[SNOW] the snow field could not be added to the window\n");
        return false;
    }
    *existing = layer;
    return true;
}

// ============================================================================
// MARK: - Finding our layer again
// ============================================================================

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

// The Home Screen window on iOS 27: anchor on an icon list and ask which window
// it lives in. Reliable where hunting for SBHomeScreenView is not -- that view
// sits deeper than two levels on some builds, and a wrong window would put the
// snow behind the icons where nobody sees it.
static uint64_t snow_home_window_from_icons(void)
{
    uint64_t lists[8] = {0};
    const int n = sb_collect_views_in_windows_main(r_class("SBIconListView"), lists, 8);
    for (int i = 0; i < n; i++) {
        uint64_t window = r_msg2_main(lists[i], "window", 0, 0, 0, 0);
        if (r_is_objc_ptr(window)) return window;
    }
    return 0;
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

bool snowflakes_apply_in_session(long density, long sizePercent, bool onLockScreen)
{
    if (density < SNOWFLAKES_DENSITY_MIN || density > SNOWFLAKES_DENSITY_MAX)
        density = SNOWFLAKES_DENSITY_DEFAULT;
    if (sizePercent < SNOWFLAKES_SIZE_MIN || sizePercent > SNOWFLAKES_SIZE_MAX)
        sizePercent = SNOWFLAKES_SIZE_DEFAULT;

    double widthPx = 0;
    uint64_t cgImage = snow_flake_image(&widthPx);
    if (!cgImage) {
        log_user("[SNOW] This build has no snowflake symbol, so there is no snow.\n");
        return false;
    }
    // Cell scale is relative to the symbol's own raster, so the size on screen
    // is worked out from that, not guessed.
    double scale = 0.6;
    if (widthPx > 0) {
        const double wanted = SNOW_FLAKE_POINTS * (sizePercent / 100.0) * snow_screen_scale();
        const double exact = wanted / widthPx;
        if (exact >= 0.02 && exact <= 4) scale = exact;
    }

    uint64_t windows[SNOW_MAX_WINDOWS];
    const int count = snow_windows(windows, SNOW_MAX_WINDOWS);
    if (count == 0) {
        log_user("[SNOW] No window to put the snow on.\n");
        return false;
    }

    const uint64_t anchored = snow_home_window_from_icons();
    int covered = 0;
    for (int i = 0; i < count; i++) {
        const bool home = windows[i] == anchored || snow_window_is_home(windows[i]);
        const bool lock = onLockScreen && snow_window_is_lock(windows[i]);
        if (!home && !lock) continue;
        uint64_t layer = snow_layer_named(r_msg2_main(windows[i], "layer", 0, 0, 0, 0));
        const bool ok = snow_attach(windows[i], density, scale, cgImage, &layer);
        log_user("[SNOW] window %d (%s): %s\n", i, home ? "home" : "lock",
                 ok ? "snow attached" : "could not attach");
        if (ok) covered++;
    }

    if (covered == 0 && count > 0) {
        // No Home Screen window answered: put the snow on the biggest window so
        // it still lands where the user is looking instead of doing nothing.
        uint64_t fallback = snow_largest_window(windows, count);
        uint64_t layer = fallback ? snow_layer_named(r_msg2_main(fallback, "layer", 0, 0, 0, 0)) : 0;
        if (r_is_objc_ptr(fallback) && snow_attach(fallback, density, scale, cgImage, &layer)) {
            covered = 1;
            log_user("[SNOW] No Home Screen window answered; snow is on the largest window.\n");
        }
    }

    if (covered == 0) {
        log_user("[SNOW] The snow could not be added on this iOS build.\n");
        return false;
    }
    log_user("[SNOW] Snow is falling on %d window%s.\n", covered, covered == 1 ? "" : "s");
    return true;
}

bool snowflakes_stop_in_session(void)
{
    uint64_t windows[SNOW_MAX_WINDOWS];
    const int count = snow_windows(windows, SNOW_MAX_WINDOWS);
    bool ok = true, removed = false;
    for (int i = 0; i < count; i++) {
        uint64_t layer = snow_layer_named(r_msg2_main(windows[i], "layer", 0, 0, 0, 0));
        if (!r_is_objc_ptr(layer)) continue;
        // Stop emitting first: a removed layer can still be held by the render
        // server for a moment, and it would keep making flakes until it is not.
        r_msg2_main(layer, "setEmitterCells:", 0, 0, 0, 0);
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

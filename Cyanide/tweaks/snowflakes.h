//
//  snowflakes.h
//  Cyanide
//
//  Snow falling over the screen: one CAEmitterLayer per window, added to the
//  window's own layer above everything else it draws. Nothing runs afterwards:
//  CoreAnimation's render server animates the flakes, so the tweak costs no
//  RemoteCall round trips once applied. A respring drops it, like the rest.
//

#ifndef snowflakes_h
#define snowflakes_h

#import <stdbool.h>

// How many flakes a second, in percent of the shipped amount (10 to 100).
enum { SNOWFLAKES_DENSITY_MIN = 10, SNOWFLAKES_DENSITY_MAX = 100 };
// The widest flake, in percent of its usual size (40 to 200).
enum { SNOWFLAKES_SIZE_MIN = 40, SNOWFLAKES_SIZE_MAX = 200 };

#define SNOWFLAKES_DENSITY_DEFAULT 60
#define SNOWFLAKES_SIZE_DEFAULT 100
// Ice blue: white flakes disappear against a bright wallpaper, so the default
// keeps the snow visible and still looks like snow.
#define SNOWFLAKES_COLOR_DEFAULT "#BFE9FF"

// Both need an open SpringBoard session, like every other tweak here.
// `colorHex` is "#RRGGBB" (or "#RGB"); anything unparsable falls back to white.
// `onLockScreen` adds the same snow to the cover sheet window.
bool snowflakes_apply_in_session(long density, long sizePercent, const char *colorHex, bool onLockScreen);
bool snowflakes_stop_in_session(void);

// SpringBoard is going away: forget the handles without touching it. The snow
// itself goes with the process.
void snowflakes_forget_remote_state(void);

// Whether a window that is up right now still carries the layer.
bool snowflakes_is_running_in_session(void);

#endif /* snowflakes_h */

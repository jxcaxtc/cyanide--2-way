//
//  circleicons.h
//  Cyanide
//
//  Circle Icons: round, or rounder, app and folder icons on the home screen and in the Dock.
//  Applied once; nothing runs afterwards.
//

#ifndef circleicons_h
#define circleicons_h

#import <stdbool.h>

// How round, in percent: 100 is a circle, an icon's usual shape is about 52.
// Icons are drawn with their corners cut, so they can't have less than usual.
enum { CIRCLE_ICONS_ROUNDNESS_MIN = 60, CIRCLE_ICONS_ROUNDNESS_MAX = 100 };

// Both need an open SpringBoard session.
bool circleicons_apply_in_session(long roundness);
bool circleicons_stop_in_session(void);

#endif /* circleicons_h */

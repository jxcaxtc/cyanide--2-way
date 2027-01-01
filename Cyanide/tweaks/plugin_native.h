//
//  plugin_native.h
//  Cyanide
//
//  Native plugin bundles: kind = "native" in a .cyplug, whose .m/.h sources are
//  compiled into the app at build time. There is no compiler on the phone, so a
//  native bundle can never be built on device; what it can do is stop needing a
//  hand edit of the Xcode project. scripts/plugin_native_gen.py scans
//  plugins/native/<id>/ and regenerates Cyanide/tweaks/PluginNativeGenerated.m,
//  which #includes each source and publishes the record table this header
//  declares. The app then lists those plugins on the QuickLoader page and runs
//  them through the normal Apply Tweaks session.
//
//  A plugin source looks like this (class name comes from bundle.json's
//  "native": { "class": "..." }):
//
//      #import <Foundation/Foundation.h>
//      @interface MyIconsThing : NSObject
//      @end
//      @implementation MyIconsThing
//      + (bool)apply  { /* SpringBoard session is open; return whether it took */ return true; }
//      + (bool)revert { /* undo it */ return true; }
//      + (bool)isRunning { return false; }   // optional
//      @end
//
//  Because every source ends up in one translation unit, helpers must be
//  `static` and uniquely named.
//

#ifndef plugin_native_h
#define plugin_native_h

#import <stdbool.h>
// The protocol below adopts NSObject, so its declaration has to be here: callers
// may include this header before Foundation (plugin_native.m does).
#import <Foundation/Foundation.h>

// What a compiled-in native plugin has to answer. -apply and -revert run with an
// open SpringBoard RemoteCall session (the same one every other tweak uses), so
// they may call the r_*/session APIs in remote_objc.h / sb_walk.h.
@protocol CyanideNativePlugin <NSObject>
+ (bool)apply;
+ (bool)revert;
@optional
+ (bool)isRunning;
@end

typedef struct {
    const char *identifier;   // bundle id, e.g. "com.you.gravity"
    const char *name;         // shown in the QuickLoader page
    const char *version;      // free text, shown for reference
    const char *className;    // the @implementation this bundle ships
} CyanideNativePluginRecord;

// Published by the generated table; zero records when plugins/native is empty.
int plugin_native_record_count(void);
const CyanideNativePluginRecord *plugin_native_record_at(int index);

// Host side, implemented in plugin_native.m.
int plugin_native_count(void);
const CyanideNativePluginRecord *plugin_native_at(int index);

bool plugin_native_plugin_enabled(const char *identifier);
void plugin_native_set_enabled(const char *identifier, bool enabled);
bool plugin_native_plugin_running(const char *identifier);

// Both need an open SpringBoard session.
bool plugin_native_apply_one(const char *identifier);
bool plugin_native_revert_one(const char *identifier);
// The whole set, as an Apply Tweaks step: enabled plugins are applied, plugins
// that are no longer enabled are reverted. False when any of them failed.
bool plugin_native_apply_enabled_in_session(void);

// SpringBoard is going away: forget the bookkeeping without touching it.
void plugin_native_forget_remote_state(void);

#endif /* plugin_native_h */

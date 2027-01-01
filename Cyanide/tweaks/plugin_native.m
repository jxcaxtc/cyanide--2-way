//
//  plugin_native.m
//  Cyanide
//
//  See plugin_native.h. This half is hand-written and does not change when
//  plugins come and go: it resolves each record's class by name, keeps the
//  per-plugin switches in NSUserDefaults, and reports what actually ran.
//
//  The switches live outside the tweak table on purpose: a native plugin is not
//  a Cyanide feature, so it must not need a new key constant and a new row in
//  SettingsViewController.m every time one is added. One aggregate key
//  (kSettingsNativePluginsEnabled) drives them all through Apply Tweaks, and the
//  per-plugin state is "NativePluginEnabled:<id>" / "NativePluginRunning:<id>".
//

#import "plugin_native.h"

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <string.h>

// SettingsViewController.m owns this; nothing else has to know the string.
extern NSString *const kSettingsNativePluginsEnabled;

static NSString *plugin_native_key(const char *prefix, const char *identifier)
{
    if (!identifier) return nil;
    return [NSString stringWithFormat:@"%s:%s", prefix, identifier];
}

int plugin_native_count(void)
{
    return plugin_native_record_count();
}

const CyanideNativePluginRecord *plugin_native_at(int index)
{
    return plugin_native_record_at(index);
}

bool plugin_native_plugin_enabled(const char *identifier)
{
    NSString *key = plugin_native_key("NativePluginEnabled", identifier);
    if (key.length == 0) return false;
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}

void plugin_native_set_enabled(const char *identifier, bool enabled)
{
    NSString *key = plugin_native_key("NativePluginEnabled", identifier);
    if (key.length == 0) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:enabled ? YES : NO forKey:key];
    [d synchronize];
}

bool plugin_native_plugin_running(const char *identifier)
{
    NSString *key = plugin_native_key("NativePluginRunning", identifier);
    if (key.length == 0) return false;
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}

static void plugin_native_mark_running(const char *identifier, bool running)
{
    NSString *key = plugin_native_key("NativePluginRunning", identifier);
    if (key.length == 0) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (running) [d setBool:YES forKey:key];
    else [d removeObjectForKey:key];
    [d synchronize];
}

// Resolve "+apply" / "+revert" / "+isRunning" on the record's class. A class
// that is missing or does not answer the protocol is a build mistake, not a
// runtime one: say so once, plainly, instead of crashing SpringBoard.
static BOOL plugin_native_send(const char *identifier,
                               const char *className,
                               SEL selector,
                               bool *outResult)
{
    if (outResult) *outResult = false;
    if (!className || !selector) return NO;
    Class cls = objc_getClass(className);
    if (!cls) {
        printf("[NATIVEPLUGIN] %s: class %s is not in this build\n",
               identifier ? identifier : "?", className);
        return NO;
    }
    if (!class_conformsToProtocol(cls, @protocol(CyanideNativePlugin)) &&
        ![(id)cls conformsToProtocol:@protocol(CyanideNativePlugin)]) {
        printf("[NATIVEPLUGIN] %s: class %s does not conform to CyanideNativePlugin\n",
               identifier ? identifier : "?", className);
        return NO;
    }
    if (!class_respondsToSelector(cls, selector)) return NO;
    bool (*call)(id, SEL) = (bool (*)(id, SEL))(void *)objc_msgSend;
    if (outResult) *outResult = call((id)cls, selector) ? true : false;
    return YES;
}

static SEL plugin_native_apply_selector(void) { return sel_registerName("apply"); }
static SEL plugin_native_revert_selector(void) { return sel_registerName("revert"); }
static SEL plugin_native_running_selector(void) { return sel_registerName("isRunning"); }

bool plugin_native_apply_one(const char *identifier)
{
    const CyanideNativePluginRecord *record = NULL;
    const int total = plugin_native_count();
    for (int i = 0; i < total; i++) {
        const CyanideNativePluginRecord *candidate = plugin_native_at(i);
        if (!candidate || !candidate->identifier || !identifier) continue;
        if (strcmp(candidate->identifier, identifier) == 0) { record = candidate; break; }
    }
    if (!record) {
        printf("[NATIVEPLUGIN] %s is not in this build\n", identifier ? identifier : "?");
        return false;
    }

    bool ok = false;
    if (!plugin_native_send(record->identifier, record->className,
                            plugin_native_apply_selector(), &ok)) {
        return false;
    }
    plugin_native_mark_running(record->identifier, ok);
    printf("[NATIVEPLUGIN] %s apply result=%d\n", record->identifier, ok ? 1 : 0);
    return ok;
}

bool plugin_native_revert_one(const char *identifier)
{
    const CyanideNativePluginRecord *record = NULL;
    const int total = plugin_native_count();
    for (int i = 0; i < total; i++) {
        const CyanideNativePluginRecord *candidate = plugin_native_at(i);
        if (!candidate || !candidate->identifier || !identifier) continue;
        if (strcmp(candidate->identifier, identifier) == 0) { record = candidate; break; }
    }
    if (!record) return false;

    bool ok = false;
    if (!plugin_native_send(record->identifier, record->className,
                            plugin_native_revert_selector(), &ok)) {
        return false;
    }
    // A revert that could not reach SpringBoard leaves the plugin in whatever
    // state it was in, so the bookkeeping only clears on success.
    if (ok) plugin_native_mark_running(record->identifier, false);
    printf("[NATIVEPLUGIN] %s revert result=%d\n", record->identifier, ok ? 1 : 0);
    return ok;
}

static bool plugin_native_really_running(const CyanideNativePluginRecord *record)
{
    bool reported = false;
    if (plugin_native_send(record->identifier, record->className,
                           plugin_native_running_selector(), &reported)) {
        return reported;
    }
    return plugin_native_plugin_running(record->identifier);
}

bool plugin_native_apply_enabled_in_session(void)
{
    const int total = plugin_native_count();
    if (total == 0) return true;

    bool allOk = true;
    int applied = 0, reverted = 0;
    for (int i = 0; i < total; i++) {
        const CyanideNativePluginRecord *record = plugin_native_at(i);
        if (!record || !record->identifier) continue;

        const bool wantEnabled = plugin_native_plugin_enabled(record->identifier);
        const bool running = plugin_native_really_running(record);

        if (wantEnabled && !running) {
            bool ok = plugin_native_apply_one(record->identifier);
            if (ok) applied++;
            else allOk = false;
        } else if (!wantEnabled && running) {
            bool ok = plugin_native_revert_one(record->identifier);
            if (ok) reverted++;
            else allOk = false;
        }
    }
    if (applied || reverted) {
        printf("[NATIVEPLUGIN] %d applied, %d reverted, %d built in\n", applied, reverted, total);
    }
    return allOk;
}

void plugin_native_forget_remote_state(void)
{
    // SpringBoard is going away with everything the plugins put in it. Only the
    // "what did we put there" bookkeeping has to go, or a fresh SpringBoard would
    // think the work is still done and skip it.
    const int total = plugin_native_count();
    for (int i = 0; i < total; i++) {
        const CyanideNativePluginRecord *record = plugin_native_at(i);
        if (!record || !record->identifier) continue;
        plugin_native_mark_running(record->identifier, false);
    }
}

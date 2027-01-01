//
//  plugin_bundle.h
//  Cyanide
//
//  Plugin bundles: one .cyplug (a plain ZIP) picked from Files, validated
//  against the rules in PLUGIN-BUNDLE-FORMAT.md, and imported locally.
//
//  Two kinds, and only one of them can run on this device:
//
//    "script"  main.js goes into the QuickLoader slot through
//              quickloader_save_repo_tweak(), so it runs immediately.
//    "native"  src/*.m and src/*.h are stored for a rebuild of the App. They are
//              never compiled or loaded here: iOS has no compiler, and a
//              compiled tweak would need this App's entitlements anyway. The
//              import records the bundle and tells the user to rebuild.
//

#ifndef plugin_bundle_h
#define plugin_bundle_h

#import <Foundation/Foundation.h>

// Refused before anything is written. Small on purpose: a plugin is text.
extern const uint64_t kPluginBundleMaxArchiveBytes;   // compressed .cyplug
extern const NSUInteger kPluginBundleMaxEntryCount;    // files in one bundle
extern const NSUInteger kPluginBundleMaxScriptBytes;   // main.js
extern const NSUInteger kPluginBundleMaxSourceBytes;   // one src/*.m|.h

// Extracts, validates and registers one bundle. Must run off the main thread.
// On success returns YES and, when outInfo is not NULL, a summary:
//   { id, name, version, kind, path, needsBuild, installed }
// `installed` is NO for a native bundle: nothing was applied, a rebuild is owed.
BOOL plugin_bundle_import(NSURL *archiveURL,
                          NSDictionary * _Nullable * _Nullable outInfo,
                          NSError **error);

// Registered bundles, newest first. Each: { id, name, version, kind, path, date }.
NSArray<NSDictionary *> *plugin_bundle_installed(void);

// Unregisters and deletes one bundle by id (its QuickLoader slot is cleared
// separately by the caller when it was the active script). NO when not found.
BOOL plugin_bundle_remove(NSString *bundleID);

#endif /* plugin_bundle_h */

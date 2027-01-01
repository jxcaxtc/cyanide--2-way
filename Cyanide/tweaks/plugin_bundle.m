//
//  plugin_bundle.m
//  Cyanide
//
//  See plugin_bundle.h and PLUGIN-BUNDLE-FORMAT.md. Every rule here is one of
//  the rules written down there; if this file and that document disagree, the
//  document is right and this file is the bug.
//
//  Order matters: budget, extract, then validate, then (script only) hand the
//  entry to QuickLoader, then move the staged tree into place. Nothing the
//  bundle says can make us run native code: the "native" branch only stores
//  files and records that a rebuild is owed.
//

#import "plugin_bundle.h"

#import "QuickLoader.h"
#import "../SBLArchiveExtractor.h"
#import "../LogTextView.h"

#import <CommonCrypto/CommonDigest.h>

const uint64_t kPluginBundleMaxArchiveBytes = 8ull * 1024 * 1024;
const NSUInteger kPluginBundleMaxEntryCount = 256;
const NSUInteger kPluginBundleMaxScriptBytes = 512 * 1024;
const NSUInteger kPluginBundleMaxSourceBytes = 512 * 1024;

static NSString * const kPluginBundleErrorDomain = @"CyanidePluginBundle";
static NSString * const kPluginBundleRegistryKey = @"PluginBundlesRegistry";
static NSString * const kPluginBundleManifestName = @"bundle.json";
enum { kPluginBundleMaxDepth = 4, kPluginBundleMaxIDLength = 96, kPluginBundleMaxNameLength = 48 };

// Files a bundle may never carry: compiled code cannot be loaded by this App
// (no compiler, no matching entitlements), and a signed binary from elsewhere
// is exactly the thing an "import" must not pretend to install.
// An .m/.h bundle is sources, not code: allowed in, but nothing in it is ever
// run until the app is rebuilt with those sources compiled in.
static BOOL pb_native_class_name_valid(NSString *name)
{
    if (name.length == 0 || name.length > 128) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"];
    return [name rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
           ![[NSCharacterSet decimalDigitCharacterSet] characterIsMember:[name characterAtIndex:0]] &&
           ![name hasPrefix:@"_"] && ![name containsString:@"__"];
}

static BOOL pb_forbidden_extension(NSString *ext)
{
    static NSSet<NSString *> *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [NSSet setWithArray:@[
            @"dylib", @"so", @"a", @"o", @"framework", @"deb", @"ipa", @"app",
            @"xcarchive", @"dsym", @"macho", @"arm64", @"arm64e", @"bundle", @"plist",
        ]];
    });
    return [bad containsObject:ext.lowercaseString];
}

static void pb_fail(NSError **error, NSInteger code, NSString *format, ...)
{
    if (!error) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    *error = [NSError errorWithDomain:kPluginBundleErrorDomain
                                 code:code
                             userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *pb_documents(void)
{
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

static NSString *pb_bundles_root(void)
{
    return [pb_documents() stringByAppendingPathComponent:@"PluginBundles"];
}

// Trimmed string, or nil when the value is not a usable string of that size.
static NSString *pb_string(id value, NSUInteger maxLength, BOOL allowEmpty)
{
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!allowEmpty && trimmed.length == 0) return nil;
    if (trimmed.length > maxLength) return nil;
    return trimmed;
}

static BOOL pb_ascii_alnum(unichar c)
{
    return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
}

// Reverse-DNS: at least two labels of [a-z0-9-], each starting and ending with
// a letter or digit, lower case only. Deliberately narrow: the id is a path
// component and a UserDefaults dictionary key.
static BOOL pb_id_valid(NSString *bundleID)
{
    if (bundleID.length < 3 || bundleID.length > kPluginBundleMaxIDLength) return NO;
    NSArray<NSString *> *labels = [bundleID componentsSeparatedByString:@"."];
    if (labels.count < 2) return NO;
    for (NSString *label in labels) {
        if (label.length == 0 || label.length > 32) return NO;
        unichar first = [label characterAtIndex:0];
        unichar last = [label characterAtIndex:label.length - 1];
        if (!((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9'))) return NO;
        if (!((last >= 'a' && last <= 'z') || (last >= '0' && last <= '9'))) return NO;
        for (NSUInteger i = 0; i < label.length; i++) {
            unichar c = [label characterAtIndex:i];
            if (!(pb_ascii_alnum(c) || c == '-')) return NO;
        }
    }
    return YES;
}

// MAJOR.MINOR or MAJOR.MINOR.PATCH, digits only.
static BOOL pb_version_valid(NSString *version)
{
    if (version.length == 0 || version.length > 24) return NO;
    NSArray<NSString *> *parts = [version componentsSeparatedByString:@"."];
    if (parts.count < 2 || parts.count > 3) return NO;
    for (NSString *part in parts) {
        if (part.length == 0 || part.length > 6) return NO;
        for (NSUInteger i = 0; i < part.length; i++) {
            unichar c = [part characterAtIndex:i];
            if (c < '0' || c > '9') return NO;
        }
    }
    return YES;
}

// Relative, single-component-safe path: no scheme, no "..", no leading "/", no
// empty components, no characters that need escaping on this filesystem.
static BOOL pb_relative_path_valid(NSString *path)
{
    if (path.length == 0 || path.length > 160) return NO;
    if ([path hasPrefix:@"/"] || [path containsString:@"\\"] || [path containsString:@":"]) return NO;
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if (component.length == 0 || [component isEqualToString:@"."] || [component isEqualToString:@".."]) return NO;
        if (component.length > 96) return NO;
        for (NSUInteger i = 0; i < component.length; i++) {
            unichar c = [component characterAtIndex:i];
            BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                      c == '.' || c == '_' || c == '-';
            if (!ok) return NO;
        }
    }
    return YES;
}

static NSString *pb_sha256(NSData *data)
{
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

#pragma mark - Registry

NSArray<NSDictionary *> *plugin_bundle_installed(void)
{
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:kPluginBundleRegistryKey];
    if (![stored isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (id item in (NSArray *)stored) {
        if ([item isKindOfClass:NSDictionary.class]) [out addObject:item];
    }
    return out;
}

static BOOL pb_registry_write(NSArray<NSDictionary *> *entries)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:entries forKey:kPluginBundleRegistryKey];
    return [d synchronize];
}

static NSDictionary *pb_registry_entry(NSString *bundleID)
{
    for (NSDictionary *entry in plugin_bundle_installed()) {
        if ([entry[@"id"] isEqualToString:bundleID]) return entry;
    }
    return nil;
}

BOOL plugin_bundle_remove(NSString *bundleID)
{
    NSString *safeID = pb_string(bundleID, kPluginBundleMaxIDLength, NO);
    if (!safeID) return NO;
    NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
    NSDictionary *found = nil;
    for (NSDictionary *entry in plugin_bundle_installed()) {
        if ([entry[@"id"] isEqualToString:safeID]) found = entry;
        else [kept addObject:entry];
    }
    if (!found) return NO;
    NSString *path = found[@"path"];
    if ([path isKindOfClass:NSString.class] && [path hasPrefix:pb_bundles_root()]) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }
    pb_registry_write(kept);
    return YES;
}

#pragma mark - Validation

// Every file under the staged tree: path rules, symlinks, count and depth. The
// extractor already refuses traversal at the ZIP layer; this is the second
// opinion, and the one that also covers a folder-shaped bundle.
static BOOL pb_check_tree(NSString *root, NSString **manifestPath, NSError **error)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *base = [NSURL fileURLWithPath:root isDirectory:YES];
    NSDirectoryEnumerator<NSURL *> *walk = [fm enumeratorAtURL:base
                                    includingPropertiesForKeys:@[ NSURLIsSymbolicLinkKey, NSURLFileSizeKey, NSURLIsDirectoryKey ]
                                                       options:0
                                                  errorHandler:^BOOL(NSURL *url, NSError *walkError) {
        (void)url; (void)walkError;
        return NO;
    }];

    NSUInteger files = 0;
    for (NSURL *item in walk) {
        NSString *absolute = item.path;
        NSString *relative = nil;
        if (absolute.length > root.length && [absolute hasPrefix:root]) {
            relative = [absolute substringFromIndex:root.length];
            while ([relative hasPrefix:@"/"]) relative = [relative substringFromIndex:1];
        }
        if (relative.length == 0) continue;

        NSDictionary *values = [item resourceValuesForKeys:@[ NSURLIsSymbolicLinkKey, NSURLIsDirectoryKey, NSURLFileSizeKey ]
                                                     error:NULL];
        if ([values[NSURLIsSymbolicLinkKey] boolValue]) {
            pb_fail(error, 21, @"%@ is a symbolic link; bundles may not link out of themselves.", relative);
            return NO;
        }
        BOOL isDirectory = [values[NSURLIsDirectoryKey] boolValue];
        if (relative.pathComponents.count > kPluginBundleMaxDepth) {
            pb_fail(error, 22, @"%@ is nested deeper than %d folders.", relative, kPluginBundleMaxDepth);
            return NO;
        }
        if (!pb_relative_path_valid(relative)) {
            pb_fail(error, 23, @"%@ is not a plain relative path (letters, digits, dot, dash and underscore only).", relative);
            return NO;
        }
        if (isDirectory) continue;

        files++;
        if (files > kPluginBundleMaxEntryCount) {
            pb_fail(error, 24, @"A bundle may hold at most %lu files.", (unsigned long)kPluginBundleMaxEntryCount);
            return NO;
        }
        if (pb_forbidden_extension(relative.pathExtension)) {
            pb_fail(error, 25,
                    @"%@ is compiled code. This App cannot load a binary it did not build itself: "
                    @"a tweak has to be compiled into Cyanide, so ship .m/.h sources and rebuild.",
                    relative.lastPathComponent);
            return NO;
        }
        unsigned long long size = [values[NSURLFileSizeKey] unsignedLongLongValue];
        if (size == 0) {
            pb_fail(error, 26, @"%@ is empty.", relative);
            return NO;
        }
        BOOL isScript = [relative.lastPathComponent isEqualToString:@"main.js"];
        unsigned long long cap = isScript ? kPluginBundleMaxScriptBytes : 2ull * 1024 * 1024;
        if (size > cap) {
            pb_fail(error, 27, @"%@ is %llu bytes; the limit for that file is %llu.", relative, size, cap);
            return NO;
        }
    }

    // bundle.json sits at the root, or inside the single folder a zip made by
    // "Compress" on a folder always carries.
    NSString *candidate = [root stringByAppendingPathComponent:kPluginBundleManifestName];
    if ([fm fileExistsAtPath:candidate]) {
        if (manifestPath) *manifestPath = candidate;
        return YES;
    }
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:root error:NULL];
    if (children.count == 1) {
        NSString *only = children.firstObject;
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:[root stringByAppendingPathComponent:only] isDirectory:&isDir] && isDir) {
            NSString *nested = [[root stringByAppendingPathComponent:only]
                                stringByAppendingPathComponent:kPluginBundleManifestName];
            if ([fm fileExistsAtPath:nested]) {
                if (manifestPath) *manifestPath = nested;
                return YES;
            }
        }
    }
    pb_fail(error, 20, @"No %@ at the top of the archive. Every bundle starts with one.",
            kPluginBundleManifestName);
    return NO;
}

static BOOL pb_manifest_valid(NSDictionary *manifest, NSString *root, NSString **entryOut, NSError **error)
{
    NSNumber *spec = [manifest[@"spec"] isKindOfClass:NSNumber.class] ? manifest[@"spec"] : nil;
    if (!spec || spec.integerValue != 1) {
        pb_fail(error, 30, @"bundle.json needs \"spec\": 1 (this App reads format 1 only).");
        return NO;
    }
    NSString *bundleID = pb_string(manifest[@"id"], kPluginBundleMaxIDLength, NO);
    if (!bundleID || !pb_id_valid(bundleID)) {
        pb_fail(error, 31, @"bundle.json needs a lower-case reverse-DNS \"id\", e.g. \"com.you.snow\".");
        return NO;
    }
    if (!pb_string(manifest[@"name"], kPluginBundleMaxNameLength, NO)) {
        pb_fail(error, 32, @"bundle.json needs a \"name\" of 1-%lu characters.", (unsigned long)kPluginBundleMaxNameLength);
        return NO;
    }
    NSString *version = pb_string(manifest[@"version"], 24, NO);
    if (!version || !pb_version_valid(version)) {
        pb_fail(error, 33, @"bundle.json needs a \"version\" like 1.0 or 1.2.3.");
        return NO;
    }
    NSString *kind = pb_string(manifest[@"kind"], 16, NO);
    if (![kind isEqualToString:@"script"] && ![kind isEqualToString:@"native"]) {
        pb_fail(error, 34, @"\"kind\" must be \"script\" or \"native\".");
        return NO;
    }

    if ([kind isEqualToString:@"script"]) {
        NSString *entry = pb_string(manifest[@"entry"], 160, NO) ?: @"main.js";
        if (!pb_relative_path_valid(entry) || ![entry.pathExtension.lowercaseString isEqualToString:@"js"]) {
            pb_fail(error, 35, @"\"entry\" must be a relative .js path inside the bundle.");
            return NO;
        }
        NSString *absolute = [root stringByAppendingPathComponent:entry];
        if (![[NSFileManager defaultManager] fileExistsAtPath:absolute]) {
            pb_fail(error, 36, @"\"entry\" points at %@, which the archive does not contain.", entry);
            return NO;
        }
        if (entryOut) *entryOut = entry;
    }

    // Native bundles carry sources, never a binary, and have to say which class
    // scripts/plugin_native_gen.py should publish. Checking it here means a
    // bundle that cannot ever be compiled in is refused at import, not after a
    // rebuild and a puzzled look.
    if ([kind isEqualToString:@"native"]) {
        id native = manifest[@"native"];
        if (![native isKindOfClass:NSDictionary.class]) {
            pb_fail(&failure, 48, @"A native bundle needs \"native\": { \"class\": \"MyPluginClass\" } in bundle.json.");
            return failure;
        }
        NSString *klass = pb_string(native[@"class"], 128, NO);
        if (!klass || !pb_native_class_name_valid(klass)) {
            pb_fail(&failure, 49, @"\"native.class\" must be a plain Objective-C class name, e.g. CyanideGravityPlugin.");
            return failure;
        }
        NSArray *sources = native[@"sources"];
        if (sources != nil && ![sources isKindOfClass:NSArray.class]) {
            pb_fail(&failure, 50, @"\"native.sources\" must be an array of .m paths, or left out to use src/*.m.");
            return failure;
        }
    }

    // Optional declared hashes: when present they are mandatory for the files
    // they name, and anything else in the archive is refused (strict mode).
    id declared = manifest[@"files"];
    if (declared != nil) {
        if (![declared isKindOfClass:NSArray.class]) {
            pb_fail(error, 37, @"\"files\" must be an array of { \"path\", \"sha256\" }.");
            return NO;
        }
        NSMutableSet<NSString *> *listed = [NSMutableSet set];
        for (id item in (NSArray *)declared) {
            if (![item isKindOfClass:NSDictionary.class]) {
                pb_fail(error, 38, @"\"files\" holds something that is not an object.");
                return NO;
            }
            NSString *path = pb_string(item[@"path"], 160, NO);
            NSString *hash = pb_string(item[@"sha256"], 64, NO);
            if (!path || !pb_relative_path_valid(path) || hash.length != 64) {
                pb_fail(error, 39, @"Each \"files\" entry needs a relative \"path\" and a 64-character \"sha256\".");
                return NO;
            }
            NSString *absolute = [root stringByAppendingPathComponent:path];
            NSData *data = [NSData dataWithContentsOfFile:absolute];
            if (!data) {
                pb_fail(error, 40, @"\"files\" lists %@, which the archive does not contain.", path);
                return NO;
            }
            NSString *actual = pb_sha256(data);
            if (![actual isEqualToString:hash.lowercaseString]) {
                pb_fail(error, 41, @"%@ does not match its declared sha256 (%@ != %@).", path, actual, hash.lowercaseString);
                return NO;
            }
            [listed addObject:path];
        }
        [listed addObject:kPluginBundleManifestName];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *base = [NSURL fileURLWithPath:root isDirectory:YES];
        for (NSURL *item in [fm enumeratorAtURL:base includingPropertiesForKeys:nil options:0 errorHandler:nil]) {
            NSString *relative = item.path.length > root.length ? [item.path substringFromIndex:root.length] : @"";
            while ([relative hasPrefix:@"/"]) relative = [relative substringFromIndex:1];
            if (relative.length == 0) continue;
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:item.path isDirectory:&isDir] && isDir) continue;
            if (![listed containsObject:relative]) {
                pb_fail(error, 42, @"%@ is not listed in \"files\"; a bundle with declared hashes may not carry extras.", relative);
                return NO;
            }
        }
    }
    return YES;
}

#pragma mark - Import

// Validation phase, split out of plugin_bundle_import so every refusal can
// return early. ARC forbids a goto that jumps over the initialisation of a
// strong variable, which is exactly what one goto-cleanup block does - so the
// refusal paths are plain early returns instead.
static NSError *pb_inspect(NSString *staging,
                           NSDictionary **outManifest,
                           NSString **outContentRoot,
                           NSString **outBundleID,
                           NSString **outKind,
                           NSString **outEntryPath,
                           NSString **outScript)
{
    NSError *failure = nil;
    NSString *manifestPath = nil;
    if (!pb_check_tree(staging, &manifestPath, &failure)) {
        return failure ?: [NSError errorWithDomain:kPluginBundleErrorDomain
                                             code:19
                                         userInfo:@{NSLocalizedDescriptionKey:
                                                        @"No bundle.json at the top of the archive."}];
    }

    NSData *manifestData = [NSData dataWithContentsOfFile:manifestPath];
    if (!manifestData || manifestData.length > 64 * 1024) {
        pb_fail(&failure, 19, @"bundle.json is missing or larger than 64 KiB.");
        return failure;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        pb_fail(&failure, 18, @"bundle.json is not a JSON object.");
        return failure;
    }
    NSDictionary *manifest = (NSDictionary *)parsed;

    // Validation runs against the folder that actually holds the manifest.
    NSString *contentRoot = manifestPath.stringByDeletingLastPathComponent;
    NSString *entryPath = nil;
    if (!pb_manifest_valid(manifest, contentRoot, &entryPath, &failure)) return failure;

    NSString *bundleID = pb_string(manifest[@"id"], kPluginBundleMaxIDLength, NO);
    NSString *kind = pb_string(manifest[@"kind"], 16, NO);
    if (bundleID.length == 0 || kind.length == 0) {
        pb_fail(&failure, 20, @"bundle.json has no usable \"id\" or \"kind\".");
        return failure;
    }

    // A script is read before the tree moves, so a bad script leaves nothing
    // behind.
    NSString *script = nil;
    if ([kind isEqualToString:@"script"]) {
        NSData *scriptData = [NSData dataWithContentsOfFile:
                              [contentRoot stringByAppendingPathComponent:entryPath]];
        if (!scriptData || scriptData.length > kPluginBundleMaxScriptBytes) {
            pb_fail(&failure, 44, @"%@ could not be read or is larger than %lu KiB.",
                    entryPath, (unsigned long)(kPluginBundleMaxScriptBytes / 1024));
            return failure;
        }
        script = [[NSString alloc] initWithData:scriptData encoding:NSUTF8StringEncoding];
        if (script.length == 0) {
            pb_fail(&failure, 45, @"%@ is not UTF-8 text.", entryPath);
            return failure;
        }
    }

    if (outManifest) *outManifest = manifest;
    if (outContentRoot) *outContentRoot = contentRoot;
    if (outBundleID) *outBundleID = bundleID;
    if (outKind) *outKind = kind;
    if (outEntryPath) *outEntryPath = entryPath;
    if (outScript) *outScript = script;
    return nil;
}

// One refusal exit: report the reason and drop the staging directory, so a
// refused bundle leaves nothing behind.
static BOOL pb_give_up(NSError **error, NSError *failure, NSFileManager *fm, NSString *staging)
{
    if (error) {
        if (failure) *error = failure;
        else pb_fail(error, 99, @"The bundle was refused.");
    }
    [fm removeItemAtPath:staging error:NULL];
    return NO;
}

BOOL plugin_bundle_import(NSURL *archiveURL, NSDictionary **outInfo, NSError **error)
{
    if (outInfo) *outInfo = nil;
    if (!archiveURL || !archiveURL.isFileURL) {
        pb_fail(error, 10, @"Pick a local .cyplug file.");
        return NO;
    }
    NSString *extension = archiveURL.pathExtension.lowercaseString;
    if (![extension isEqualToString:@"cyplug"] && ![extension isEqualToString:@"zip"]) {
        pb_fail(error, 11, @"Only .cyplug (or .zip) bundles can be imported.");
        return NO;
    }
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:archiveURL.path error:NULL];
    unsigned long long archiveBytes = [attributes[NSFileSize] unsignedLongLongValue];
    if (archiveBytes == 0) {
        pb_fail(error, 12, @"The selected file is empty.");
        return NO;
    }
    if (archiveBytes > kPluginBundleMaxArchiveBytes) {
        pb_fail(error, 13, @"The bundle is %llu bytes; the limit is %llu.",
                archiveBytes, kPluginBundleMaxArchiveBytes);
        return NO;
    }

    NSString *root = pb_bundles_root();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *ioError = nil;
    if (![fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:&ioError]) {
        pb_fail(error, 14, @"Could not create %@: %@", root, ioError.localizedDescription);
        return NO;
    }

    // The extractor owns this directory and removes it on failure.
    NSString *staging = [root stringByAppendingPathComponent:
                         [NSString stringWithFormat:@".import-%@", NSUUID.UUID.UUIDString]];
    NSError *extractError = nil;
    if (!SBLExtractArchiveToDirectory(archiveURL, staging, &extractError)) {
        pb_fail(error, 15, @"The archive could not be read: %@",
                extractError.localizedDescription ?: @"not a ZIP Cyanide understands");
        return NO;
    }

    NSDictionary *manifest = nil;
    NSString *contentRoot = nil;
    NSString *bundleID = nil;
    NSString *kind = nil;
    NSString *entryPath = nil;
    NSString *script = nil;
    NSError *failure = pb_inspect(staging, &manifest, &contentRoot, &bundleID, &kind, &entryPath, &script);
    if (failure) return pb_give_up(error, failure, fm, staging);

    BOOL isScript = [kind isEqualToString:@"script"];

    // Installing over a different bundle with the same id is a decision, not a
    // side effect: it needs "replace": true in the manifest.
    NSDictionary *existing = pb_registry_entry(bundleID);
    if (existing && ![(NSNumber *)manifest[@"replace"] boolValue]) {
        pb_fail(&failure, 43,
                @"%@ %@ is already installed. Give the new one another id, or set \"replace\": true.",
                manifest[@"name"], existing[@"version"] ?: @"?");
        return pb_give_up(error, failure, fm, staging);
    }

    NSString *destination = [root stringByAppendingPathComponent:bundleID];
    if ([fm fileExistsAtPath:destination]) {
        [fm removeItemAtPath:destination error:NULL];
    }
    if (![fm moveItemAtPath:contentRoot toPath:destination error:&ioError]) {
        pb_fail(&failure, 46, @"Could not install into %@: %@",
                destination, ioError.localizedDescription);
        return pb_give_up(error, failure, fm, staging);
    }
    [fm removeItemAtPath:staging error:NULL];

    NSMutableArray<NSDictionary *> *registry = [NSMutableArray array];
    for (NSDictionary *entry in plugin_bundle_installed()) {
        if (![entry[@"id"] isEqualToString:bundleID]) [registry addObject:entry];
    }
    NSMutableDictionary *record = [@{
        @"id": bundleID,
        @"name": manifest[@"name"],
        @"version": manifest[@"version"],
        @"kind": kind,
        @"path": destination,
        @"date": @([[NSDate date] timeIntervalSince1970]),
    } mutableCopy];
    if (manifest[@"author"]) record[@"author"] = manifest[@"author"];
    [registry insertObject:record atIndex:0];
    pb_registry_write(registry);

    if (isScript) {
        // Same slot QuickLoader uses for a picked .js or a repo tweak, so the
        // bundle runs with the existing Apply Tweaks flow and its parameters
        // come from the //@param: lines like any other script.
        NSString *owner = [NSString stringWithFormat:@"bundle://%@", bundleID];
        if (!quickloader_save_repo_tweak(owner, bundleID, manifest[@"name"], script, @{})) {
            plugin_bundle_remove(bundleID);
            pb_fail(error, 47, @"QuickLoader refused the script (it may be empty).");
            return NO;
        }
        log_user("[BUNDLE] %s %s installed as a script; Run Apply Tweaks to use it.\n",
                 [manifest[@"name"] UTF8String], [manifest[@"version"] UTF8String]);
    } else {
        log_user("[BUNDLE] %s %s stored as native sources in %s - not compiled, not loaded.\n",
                 [manifest[@"name"] UTF8String], [manifest[@"version"] UTF8String],
                 destination.UTF8String);
    }

    if (outInfo) {
        *outInfo = @{
            @"id": bundleID,
            @"name": manifest[@"name"],
            @"version": manifest[@"version"],
            @"kind": kind,
            @"path": destination,
            @"needsBuild": @(!isScript),
            @"installed": @(isScript),
        };
    }
    return YES;
}

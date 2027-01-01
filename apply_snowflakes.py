#!/usr/bin/env python3
"""把 Snowflakes 接进 Cyanide 源码：5 处改动，逐条断言，改不到就报错退出。"""
import sys, io, os

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "Cyanide")
SVC_H = os.path.join(ROOT, "SettingsViewController.h")
SVC_M = os.path.join(ROOT, "SettingsViewController.m")
CAT = os.path.join(ROOT, "installer", "PackageCatalog.m")

def read(p):
    with io.open(p, encoding="utf-8") as f:
        return f.read()

def write(p, s):
    with io.open(p, "w", encoding="utf-8") as f:
        f.write(s)

def sub(text, old, new, tag, count=1):
    n = text.count(old)
    if n != count:
        sys.exit("FAIL %s: 期望 %d 处匹配，实际 %d 处\n--- 锚点 ---\n%s" % (tag, count, n, old[:400]))
    return text.replace(old, new)

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "Cyanide")
if os.path.exists(os.path.join(ROOT, "tweaks", "plugin_bundle.m")) and \
        "kSettingsSnowflakesEnabled" in read(os.path.join(ROOT, "SettingsViewController.h")):
    sys.exit("这份源码已经接过雪花了；这个脚本只对干净的上游源码跑一次。")

# ---------------------------------------------------------------- 1. .h
h = read(SVC_H)
h = sub(h,
        'extern NSString * const kSettingsCircleIconsRoundness;\n',
        'extern NSString * const kSettingsCircleIconsRoundness;\n'
        'extern NSString * const kSettingsSnowflakesEnabled;\n'
        'extern NSString * const kSettingsSnowflakesDensity;\n'
        'extern NSString * const kSettingsSnowflakesSize;\n'
        'extern NSString * const kSettingsSnowflakesOnLockScreen;\n',
        "SettingsViewController.h 的 extern 声明")
write(SVC_H, h)

# 设置页要用的枚举值
h = sub(h, '    SectionCircleIcons,\n    SectionCount,\n',
        '    SectionCircleIcons,\n    SectionSnowflakes,\n    SectionCount,\n',
        "SettingsSection 枚举")
write(SVC_H, h)

# ---------------------------------------------------------------- 2. .m
m = read(SVC_M)

m = sub(m,
        '#import "tweaks/circleicons.h"\n',
        '#import "tweaks/circleicons.h"\n#import "tweaks/snowflakes.h"\n',
        "import")

m = sub(m,
        'NSString * const kSettingsCircleIconsRoundness = @"CircleIconsRoundness";\n',
        'NSString * const kSettingsCircleIconsRoundness = @"CircleIconsRoundness";\n'
        'NSString * const kSettingsSnowflakesEnabled = @"SnowflakesEnabled";\n'
        'NSString * const kSettingsSnowflakesDensity = @"SnowflakesDensity";\n'
        'NSString * const kSettingsSnowflakesSize = @"SnowflakesSize";\n'
        'NSString * const kSettingsSnowflakesOnLockScreen = @"SnowflakesOnLockScreen";\n',
        "键常量定义")

# stop / forget / apply / running，放在 Circle Icons 那几个函数后面
STOP_ANCHOR = (
    'static bool settings_stop_circleicons_registered(BOOL springboardWillDie)\n'
    '{\n'
    '    return springboardWillDie ? false : circleicons_stop_in_session();\n'
    '}\n'
)
STOP_NEW = STOP_ANCHOR + '''
static bool settings_stop_snowflakes_registered(BOOL springboardWillDie)
{
    if (springboardWillDie) {
        snowflakes_forget_remote_state();
        return false;
    }
    return snowflakes_stop_in_session();
}

static BOOL settings_snowflakes_running(void)
{
    return snowflakes_is_running_in_session() ? YES : NO;
}
'''
m = sub(m, STOP_ANCHOR, STOP_NEW, "stop 函数")

APPLY_ANCHOR = (
    'static bool settings_apply_circleicons(NSUserDefaults *d)\n'
    '{\n'
    '    bool ok = circleicons_apply_in_session([d integerForKey:kSettingsCircleIconsRoundness]);\n'
    '    settings_mark_tweak_applied(kSettingsCircleIconsEnabled, ok && [d boolForKey:kSettingsCircleIconsEnabled]);\n'
    '    return ok;\n'
    '}\n'
)
APPLY_NEW = APPLY_ANCHOR + '''
// The defaults are the tweak's own, so a build without a settings page still
// snows: only the four keys are read here.
static bool settings_apply_snowflakes(NSUserDefaults *d)
{
    const long density = [d objectForKey:kSettingsSnowflakesDensity]
        ? [d integerForKey:kSettingsSnowflakesDensity] : SNOWFLAKES_DENSITY_DEFAULT;
    const long sizePercent = [d objectForKey:kSettingsSnowflakesSize]
        ? [d integerForKey:kSettingsSnowflakesSize] : SNOWFLAKES_SIZE_DEFAULT;
    bool ok = snowflakes_apply_in_session(density, sizePercent,
                                         [d boolForKey:kSettingsSnowflakesOnLockScreen]);
    settings_mark_tweak_applied(kSettingsSnowflakesEnabled, ok && [d boolForKey:kSettingsSnowflakesEnabled]);
    return ok;
}
'''
m = sub(m, APPLY_ANCHOR, APPLY_NEW, "apply 函数")

# 清理表
CLEAN_ANCHOR = ('        { kSettingsCircleIconsEnabled, "Circle Icons", NULL, '
                'settings_stop_circleicons_registered, NULL, NULL, NO, NO },\n')
CLEAN_NEW = CLEAN_ANCHOR + (
    '        // BOTH NO: the layer lives in SpringBoard on its own, animating on the\n'
    '        // render server. Closing Cyanide leaves the snow falling; Disable or\n'
    '        // Clean Up still find the layer by name and take it off.\n'
    '        { kSettingsSnowflakesEnabled, "Snowflakes", NULL, settings_stop_snowflakes_registered,\n'
    '          snowflakes_forget_remote_state, settings_snowflakes_running, NO, NO },\n')
m = sub(m, CLEAN_ANCHOR, CLEAN_NEW, "清理表一行")

# 实时开关：插在 carrieralias 那段之前
LIVE_ANCHOR = '    if (settings_key_is_carrieralias(key)) {\n'
LIVE_NEW = '''    if ([key isEqualToString:kSettingsSnowflakesEnabled] ||
        [key isEqualToString:kSettingsSnowflakesDensity] ||
        [key isEqualToString:kSettingsSnowflakesSize] ||
        [key isEqualToString:kSettingsSnowflakesOnLockScreen]) {
        // Snow the settings no longer describe is not what SpringBoard has now.
        settings_mark_tweak_applied(kSettingsSnowflakesEnabled, NO);
        settings_notify_package_queue_changed_async();
        if (!g_springboard_rc_ready) return;
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            @synchronized (settings_rc_lock()) {
                if (settings_cleanup_in_progress() || !g_springboard_rc_ready) return;
                const BOOL on = [d boolForKey:kSettingsSnowflakesEnabled];
                bool ok = on ? settings_apply_snowflakes(d) : settings_stop_snowflakes_registered(NO);
                printf("[SETTINGS] live Snowflakes %s result=%d\\n", on ? "apply" : "stop", ok);
            }
            settings_notify_package_queue_changed_async();
        });
        return;
    }

''' + LIVE_ANCHOR
m = sub(m, LIVE_ANCHOR, LIVE_NEW, "实时开关分支")

# RUN：① 声明
m = sub(m,
        '            BOOL runCircleIcons = settings_enabled_tweak_should_run(d, kSettingsCircleIconsEnabled, springBoardPendingOnly);\n',
        '            BOOL runCircleIcons = settings_enabled_tweak_should_run(d, kSettingsCircleIconsEnabled, springBoardPendingOnly);\n'
        '            BOOL runSnowflakes = settings_enabled_tweak_should_run(d, kSettingsSnowflakesEnabled, springBoardPendingOnly);\n',
        "RUN ① 声明")

# ② needsSpringBoardWork
m = sub(m,
        'runCylinder || runCircleIcons || runCarrierAlias',
        'runCylinder || runCircleIcons || runSnowflakes || runCarrierAlias',
        "RUN ② needsSpringBoardWork")

# ③ total++
m = sub(m,
        '            if (runCircleIcons) total++;\n',
        '            if (runCircleIcons) total++;\n            if (runSnowflakes) total++;\n',
        "RUN ③ total")

# ④ enabledTweaks
m = sub(m,
        '            if (runCircleIcons) [enabledTweaks addObject:@"circle icons"];\n',
        '            if (runCircleIcons) [enabledTweaks addObject:@"circle icons"];\n'
        '            if (runSnowflakes) [enabledTweaks addObject:@"snowflakes"];\n',
        "RUN ④ enabledTweaks")

# ⑤ 执行：接在 Cylinder 那段之后（每天花一次 RemoteCall，放在最后不干扰其它步骤）
RUN_ANCHOR = (
    '                    // After everything that moves icons: Cylinder reads where they\n'
    '                    // are, and icons that move later get no effect.\n'
    '                    if (runCylinder) {\n'
    '                        settings_progress(&step, total, "Adding page effects");\n'
    '                        bool ok = settings_apply_cylinder(d);\n'
    '                        printf("[SETTINGS] Cylinder result=%d\\n", ok);\n'
    '                        if (!ok) [runWarnings addObject:@"Cylinder"];\n'
    '                    } else if ((runSBC || runLayoutExtras || restoreLayoutExtras) &&\n'
    '                               !settings_refit_cylinder(d)) {\n'
    '                        [runWarnings addObject:@"Cylinder"];\n'
    '                    }\n'
)
RUN_NEW = RUN_ANCHOR + '''
                    if ((sessionLost = settings_run_session_lost_locked())) {
                        runCompletionMessage = sessionLost;
                        return;
                    }
                    // Last: the snow doesn't touch the layout, it just sits on top
                    // of whatever the steps above finished building.
                    if (runSnowflakes) {
                        settings_progress(&step, total, "Letting it snow");
                        bool ok = settings_apply_snowflakes(d);
                        printf("[SETTINGS] Snowflakes result=%d\\n", ok);
                        if (!ok) [runWarnings addObject:@"Snowflakes"];
                    }
'''
# 上面这一段本身以 sessionLost 块开头，所以先把它从原锚点里摘掉，避免重复
if RUN_NEW.count('if ((sessionLost = settings_run_session_lost_locked()))') != 1:
    sys.exit("FAIL 执行段: 拼接出错")
m = sub(m, RUN_ANCHOR, RUN_NEW, "RUN ⑤ 执行段")


# ---------------------------------------------------------------- 2b. 设置页
# 一行一个滑杆/开关，行描述是纯字典，渲染走现有 cell。
ROWS_ANCHOR = (
    '- (NSArray<NSDictionary *> *)circleIconsRows\n'
    '{\n'
    '    return @[\n'
    '        @{ @"kind": @"slider",\n'
    '           @"key": kSettingsCircleIconsRoundness,\n'
    '           @"title": @"Roundness",\n'
    '           @"min": @(CIRCLE_ICONS_ROUNDNESS_MIN),\n'
    '           @"max": @(CIRCLE_ICONS_ROUNDNESS_MAX),\n'
    '           @"step": @5,\n'
    '           @"unit": @"%",\n'
    '           @"default": @(CIRCLE_ICONS_ROUNDNESS_MAX) },\n'
    '    ];\n'
    '}\n'
)
ROWS_NEW = ROWS_ANCHOR + '''
- (NSArray<NSDictionary *> *)snowflakesRows
{
    return @[
        @{ @"kind": @"toggle", @"key": kSettingsSnowflakesEnabled, @"title": @"Enable" },
        @{ @"kind": @"slider",
           @"key": kSettingsSnowflakesDensity,
           @"title": @"Density",
           @"min": @(SNOWFLAKES_DENSITY_MIN),
           @"max": @(SNOWFLAKES_DENSITY_MAX),
           @"step": @5,
           @"unit": @"%",
           @"default": @(SNOWFLAKES_DENSITY_DEFAULT) },
        @{ @"kind": @"slider",
           @"key": kSettingsSnowflakesSize,
           @"title": @"Flake size",
           @"min": @(SNOWFLAKES_SIZE_MIN),
           @"max": @(SNOWFLAKES_SIZE_MAX),
           @"step": @10,
           @"unit": @"%",
           @"default": @(SNOWFLAKES_SIZE_DEFAULT) },
        @{ @"kind": @"toggle", @"key": kSettingsSnowflakesOnLockScreen, @"title": @"Also on the Lock Screen" },
    ];
}
'''
m = sub(m, ROWS_ANCHOR, ROWS_NEW, "设置页行定义")

m = sub(m,
        '        case SectionCircleIcons: return self.circleIconsRows;\n',
        '        case SectionCircleIcons: return self.circleIconsRows;\n'
        '        case SectionSnowflakes: return self.snowflakesRows;\n',
        "rowsForSection")

BUNDLE_ANCHOR = ('        @{ @"title": @"Circle Icons",       @"icon": @"circle.grid.3x3.fill",'
                 '                @"color": [UIColor systemTealColor],   @"section": @(SectionCircleIcons) },\n')
BUNDLE_NEW = BUNDLE_ANCHOR + ('        @{ @"title": @"Snowflakes",       @"icon": @"snowflake",'
                              '                          @"color": [UIColor systemTealColor],   @"section": @(SectionSnowflakes) },\n')
m = sub(m, BUNDLE_ANCHOR, BUNDLE_NEW, "Tweaks 根列表一行")

DESC_ANCHOR = ('    if (s == SectionCircleIcons) {\n'
               '        return CyanideLocalized(@"At the highest value icons are circles. Lower values keep more of their usual shape; '
               'icons can\'t be squarer than usual. Run Cyanide after changing it.");\n'
               '    }\n')
DESC_NEW = DESC_ANCHOR + '''
    if (s == SectionSnowflakes) {
        return CyanideLocalized(@"Snow falls over the Home Screen: flakes drift down, sway, spin and fade. It is one layer in SpringBoard, animated by CoreAnimation, so nothing keeps running while it snows. Run Cyanide after changing these; a respring takes the snow away until the next run.");
    }
'''
m = sub(m, DESC_ANCHOR, DESC_NEW, "设置页说明文字")

# 注册默认值：没设过就按插件默认跑。
DEFAULT_ANCHOR = '        kSettingsCircleIconsRoundness: @(CIRCLE_ICONS_ROUNDNESS_MAX),\n'
DEFAULT_NEW = DEFAULT_ANCHOR + (
    '        kSettingsSnowflakesEnabled: @NO,\n'
    '        kSettingsSnowflakesDensity: @(SNOWFLAKES_DENSITY_DEFAULT),\n'
    '        kSettingsSnowflakesSize: @(SNOWFLAKES_SIZE_DEFAULT),\n'
    '        kSettingsSnowflakesOnLockScreen: @NO,\n')
m = sub(m, DEFAULT_ANCHOR, DEFAULT_NEW, "注册默认值")

# 一次性 SpringBoard 补丁：雪留在 SpringBoard 里，Cyanide 关了也还在，
# 所以和 Circle Icons 一样归到「按 pid 记账」这一组。
ONESHOT_ANCHOR = '            kSettingsCircleIconsEnabled,\n            kSettingsSnowBoardLiteEnabled,\n'
ONESHOT_NEW = ('            kSettingsCircleIconsEnabled,\n'
               '            kSettingsSnowflakesEnabled,\n'
               '            kSettingsSnowBoardLiteEnabled,\n')
m = sub(m, ONESHOT_ANCHOR, ONESHOT_NEW, "springboard oneshot 键")

write(SVC_M, m)

# ---------------------------------------------------------------- 3. PackageCatalog
c = read(CAT)
PKG_ANCHOR = '        circleIcons.settingsSection = kSecCircleIcons;\n'
PKG_NEW = PKG_ANCHOR + '''
        Package *snowflakes = [[Package alloc] initWithIdentifier:@"com.darksword.snowflakes"
                                             name:@"Snowflakes"
                                 shortDescription:@"Snow falling over the screen"
                                  longDescription:@"Snow falls over the Home Screen, and over the Lock Screen if you turn that on. Flakes drift down, sway, spin and fade.\\n\\nIt is one step: SpringBoard builds a single emitter layer and CoreAnimation's render server animates it, so nothing keeps running and nothing costs anything while the snow falls. A respring takes it away until the next run."
                                          version:@"1.0"
                                           author:@"Cyanide"
                                         category:@"SpringBoard"
                                       symbolName:@"snowflake"
                                             kind:PackageInstallKindToggle
                                       enabledKey:kSettingsSnowflakesEnabled
                                            isNew:YES];
        // Flakes are bigger and heavier on a Lock Screen that already has a clock
        // and a date on it, so that half stays off until asked for.
        snowflakes.settingsSection = NSIntegerMax;
'''
c = sub(c, PKG_ANCHOR, PKG_NEW, "PackageCatalog 包定义")

c = sub(c, '            circleIcons,\n', '            circleIcons,\n            snowflakes,\n', "PackageCatalog 数组")

write(CAT, c)

# ---------------------------------------------------------------- 5. 插件包导入 UI
m = sub(m,
        '#import "tweaks/snowflakes.h"\n',
        '#import "tweaks/snowflakes.h"\n#import "tweaks/plugin_bundle.h"\n',
        "plugin_bundle import")

m = sub(m,
        '    [rows addObject:@{ @"kind": @"button", @"action": @"quickloader-run-js", @"title": @"Select .js File" }];\n',
        '    [rows addObject:@{ @"kind": @"button", @"action": @"quickloader-run-js", @"title": @"Select .js File" }];\n'
        '    [rows addObject:@{ @"kind": @"button", @"action": @"quickloader-import-bundle", @"title": @"Import Plugin Bundle (.cyplug)" }];\n',
        "QuickLoader 段加一行按钮")

m = sub(m,
        '            [self presentViewController:dp animated:YES completion:nil];\n'
        '            return;\n'
        '        } else if ([action isEqualToString:@"quickloader-open-sources"]) {\n',
        '            [self presentViewController:dp animated:YES completion:nil];\n'
        '            return;\n'
        '        } else if ([action isEqualToString:@"quickloader-import-bundle"]) {\n'
        '            [self presentPluginBundleImporter];\n'
        '            return;\n'
        '        } else if ([action isEqualToString:@"quickloader-open-sources"]) {\n',
        "按钮分发")

IMPORTER_METHODS = '''
- (void)presentPluginBundleImporter
{
    UIAlertController *hint = [UIAlertController
        alertControllerWithTitle:@"Import Plugin Bundle"
                         message:@"Pick a .cyplug file: a ZIP with bundle.json at the top.\n\n"
                                 @"A script bundle goes straight into QuickLoader and runs on the next Apply Tweaks. "
                                 @"A native bundle only stores its .m/.h sources — Cyanide builds its tweaks into the app, "
                                 @"so those have to be compiled before they can run."
                  preferredStyle:UIAlertControllerStyleAlert];
    [hint addAction:[UIAlertAction actionWithTitle:@"Continue" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        (void)a;
        NSArray<UTType *> *types = @[
            UTTypeZIP,
            [UTType typeWithFilenameExtension:@"cyplug"] ?: UTTypeData,
        ];
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
        settings_set_picker_mode(picker, @"pluginbundle");
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    [hint addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:hint animated:YES completion:nil];
}

// Extraction and validation run off the main thread; the sandbox copy keeps the
// security-scoped access the picker callback opened, so the URL stays readable.
- (void)handlePluginBundleImport:(NSURL *)url
{
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSDictionary *info = nil;
        BOOL ok = plugin_bundle_import(url, &info, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.tableView reloadData];
            NSString *message = nil;
            if (!ok) {
                message = error.localizedDescription ?: @"The bundle could not be imported.";
            } else if ([info[@"needsBuild"] boolValue]) {
                message = [NSString stringWithFormat:
                           @"%@ %@ is stored in Documents/PluginBundles/%@.\n\n"
                           @"Its sources are not compiled and nothing is running: Cyanide's tweaks are built into the app. "
                           @"Rebuild with SNOWFLAKES.md (or scripts/build_portable.sh) to get it in.",
                           info[@"name"], info[@"version"], info[@"id"]];
            } else {
                message = [NSString stringWithFormat:
                           @"%@ %@ is loaded into QuickLoader. Run Apply Tweaks to use it.",
                           info[@"name"], info[@"version"]];
            }
            UIAlertController *ac = [UIAlertController
                alertControllerWithTitle:(ok ? @"Bundle Imported" : @"Bundle Refused")
                                 message:message
                          preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:ac animated:YES completion:nil];
        });
    });
}

'''
m = sub(m,
        '- (void)presentPasscodeBackupExporter\n{\n',
        IMPORTER_METHODS + '- (void)presentPasscodeBackupExporter\n{\n',
        "导入器与处理函数")

m = sub(m,
        '    // =========================================================================\n'
        '    // QuickLoader (JS text filter)\n',
        '    if ([mode isEqualToString:@"pluginbundle"]) {\n'
        '        [self handlePluginBundleImport:url];\n'
        '        return;\n'
        '    }\n\n'
        '    // =========================================================================\n'
        '    // QuickLoader (JS text filter)\n',
        "picker 回调分支")
write(SVC_M, m)


# ---------------------------------------------------------------- 4. 中文包
# 仓库约定：界面上出现的英文文案都要在 zh-Hans 里有一行；zh 包允许比 de 包多。
ZH = os.path.join(ROOT, "Localization-zh-Hans.plist")
z = read(ZH)
z = sub(z,
        '\t\t<key>Roundness</key>\n\t\t<string>圆度</string>\n',
        '\t\t<key>Roundness</key>\n\t\t<string>圆度</string>\n'
        '\t\t<key>Snowflakes</key>\n\t\t<string>雪花</string>\n'
        '\t\t<key>Import Plugin Bundle (.cyplug)</key>\n\t\t<string>导入插件包（.cyplug）</string>\n'
        '\t\t<key>Import Plugin Bundle</key>\n\t\t<string>导入插件包</string>\n'
        '\t\t<key>Bundle Imported</key>\n\t\t<string>插件包已导入</string>\n'
        '\t\t<key>Bundle Refused</key>\n\t\t<string>插件包被拒绝</string>\n'
        '\t\t<key>Density</key>\n\t\t<string>密度</string>\n'
        '\t\t<key>Flake size</key>\n\t\t<string>雪花大小</string>\n'
        '\t\t<key>Also on the Lock Screen</key>\n\t\t<string>锁屏也下雪</string>\n'
        '\t\t<key>Snow falls over the Home Screen: flakes drift down, sway, spin and fade. '
        'It is one layer in SpringBoard, animated by CoreAnimation, so nothing keeps running while it snows. '
        'Run Cyanide after changing these; a respring takes the snow away until the next run.</key>\n'
        '\t\t<string>雪落在主屏上：雪花飘下、摇摆、旋转、淡出。它就是 SpringBoard 里的一个图层，'
        '由 CoreAnimation 驱动，所以下雪期间没有任何东西在跑。改完参数要再 Run 一次 Cyanide；'
        'respring 会把雪收走，直到下次 Run。</string>\n',
        "中文语言包")
write(ZH, z)

print("OK：源码接入完成")

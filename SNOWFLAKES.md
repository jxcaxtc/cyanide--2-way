# 内置雪花：这一版改了什么、怎么编、怎么用

这个源码包已经**把雪花插件做进 App 里**了，不需要你在手机上导入任何东西：
编译、安装、打开 Cyanide，在 Installer 里装「Snowflakes」，Run 一次，主屏就开始下雪。

改动一共 4 个已有文件 + 2 个新文件，另外加了 1 个可选的构建脚本。

---

## 一、改了什么

| 文件 | 改动 |
| --- | --- |
| `Cyanide/tweaks/snowflakes.h` | **新增**。入口声明和参数范围（密度 10–100、大小 40–200）。 |
| `Cyanide/tweaks/snowflakes.m` | **新增**。插件本体：找窗口、每片雪一个 `CALayer` + `CABasicAnimation` 下落、SF Symbol 只当 Alpha 蒙版、按名字找回、apply/stop/forget/is_running。 |
| `Cyanide/SettingsViewController.h` | `SettingsSection` 加 `SectionSnowflakes`；4 个 `extern` 键。 |
| `Cyanide/SettingsViewController.m` | 6 处：import、键常量、apply/stop/is_running 三个函数、清理表一行、实时开关分支、RUN 流水线五小步、设置页行定义 + 段标题 + 说明文字、注册默认值、SpringBoard 一次性补丁键。 |
| `Cyanide/installer/PackageCatalog.m` | Installer 里多一个 `Snowflakes` 包（`com.darksword.snowflakes`，图标 `snowflake`，开关即装/卸）。 |
| `Cyanide/Localization-zh-Hans.plist` | 5 条中文（雪花 / 密度 / 雪花大小 / 锁屏也下雪 / 说明段落）。只加在中文包，英文包按原样裸回退。 |
| `tests/snowflakes/test_snowflakes.py` | **新增**。8 条静态断言（走查 `r_*` 声明、入口签名、浮点/结构体只走 raw 路径、没有常驻循环、按名字找 layer、颜色取自图层而非 tint 后的图片、雪片挂在具名容器下）。 |
| `scripts/build_portable.sh` | **新增，可选**。不依赖 `PlistBuddy` / `ditto` / `ldid` 的构建脚本，见第三节。 |
| `apply_snowflakes.py` | **新增**。上面所有改动的可复现脚本：逐条带锚点断言，改不到就报错退出。也是给你 review 的清单。 |
| `snowflakes-code-changes.diff` | 4 个已有文件的统一 diff，145 行新增。 |

**不需要动 `project.pbxproj`。** 这个工程是 `objectVersion = 77` + `PBXFileSystemSynchronizedRootGroup`，
`Cyanide/` 文件夹里的 `.m` 会自动进编译目标（例外清单里只有 `Info.plist`）。
所以把 `snowflakes.m` 放进 `Cyanide/tweaks/` 就等于加进 target。

---

## 二、为什么必须是原生插件（而不是 JS）

JS 桥（`QuickLoader.m` / `RepoTweaks.m` 里的 `context[@"r_msg2_main"]`）只把参数转成
`uint64_t` 塞进 x0–x7。而雪花要定位就得设 `bounds` / `position` / `emitterPosition`，
这些是 `CGRect` / `CGPoint`，按 ABI 走 d0–d3 浮点寄存器，硬塞整数寄存器只会读到垃圾。
原生这边有 `r_msg2_main_raw`（走 `NSInvocation`，按 ABI 摆参数），才有戏。

插件里的六个薄封装全部走 raw：

```c
snow_set_float / snow_set_point / snow_set_size / snow_set_rect / snow_set_object / snow_set_string
```

`snowflakes.m` 里任何跨屏挪雪花的地方都不存在：动画交给 CoreAnimation 的 render server，
应用一次以后零 RemoteCall。这点很关键——`remote_objc.h` 自己注释了每个 `r_msg_main`
上空约 23 次往返，逐帧挪雪花的写法会把链跑死。

状态不存本地：layer 起名 `CyanideSnowV1`，停雪时按名字扫各窗口的 sublayers。
Cyanide 被杀掉再打开也能关得掉。

---

## 三、怎么编译

### 路线 A：有 Mac（推荐，也是仓库官方路线）

```bash
./build.sh                 # arm64e / Release / 无签名 → build/Cyanide-<version>.ipa
```

然后用 AltStore / SideStore / TrollStore / Sideloadly 自签安装。

### 路线 B：没有 Xcode 的 GUI，但有 xcodebuild 兼容的编译器

`scripts/build.sh` 里有三处只有 macOS 才有的东西：`/usr/libexec/PlistBuddy`（读版本、写构建时间）
以及 `ditto` / `ldid`（只在 VPhone 分支用）。我加了 `scripts/build_portable.sh`，
把 PlistBuddy 换成 `python3 plistlib`、打包换成 `zip`、VPhone 分支不要，
剩下的 xcodebuild 参数与官方脚本完全一致：

```bash
./scripts/build_portable.sh
XCODEBUILD=<你的编译器> ./scripts/build_portable.sh     # 如果它不叫 xcodebuild
```

产物同样是 `build/Cyanide-<version>.ipa`（无签名，交给签名工具）。这个脚本我做过语法检查，
plist 读写逻辑也用假 Info.plist 验过，但**没有在真实编译器上跑过一次完整构建**。

### 路线 C：在手机上用 Nyxian（nyxian.app）编译——这条路走不通

我查了 Nyxian（emexlab/Nyxian，就是那个"iPhone 上的 IDE"）：它是自建的一套工具链，
带自己的 bootloader、microkernel 和 IDE，工程是在 App 里新建的，编译走它自己的
clang/ld/codesign 流程。它**不读 `.xcodeproj`**，也没有 `xcodebuild`，所以
`./build.sh` 和 `./scripts/build_portable.sh` 在它里面都跑不起来。

更要命的是这个 App 不是普通 App：
- 151 个 `.m` + 30 个 `.c/.mm` + 2 个 Swift 文件，`arm64e`，`objectVersion = 77` 的同步文件夹工程；
- 一堆私有框架（`SpringBoardHome`、`FrontBoard` 等）和 `task_for_pid` / ANE 内核原语；
- 需要特定 entitlements 才能拿到内核读写——Nyxian 给不了；
- Nyxian 官网的功能表里"Native iOS tweak development"还标着 **Coming**。

结论：**Nyxian 目前编不了这个工程**，这不是我加个适配层能补的，缺的是 `xcodebuild` 工程模型、
私有 SDK 与 entitlements 三样东西。要在设备上编，唯一现实的做法还是回路线 A/B。

（如果你手头的"编译器"不是 Nyxian 而是别的跨平台工具，只要它提供 `xcodebuild` 兼容命令，
路线 B 直接能用；把它名字告诉我，我把脚本里的参数按它的怪癖调一下。）

---

## 四、装上以后怎么用

1. 安装 IPA，打开 Cyanide，按你平时的流程跑一次链（拿内核读写）。
2. **Installer** 标签 → `SpringBoard` 分类 → **Snowflakes** → 安装。
3. 回主界面点 **Run**。日志里会有：
   ```
   [SETTINGS] Snowflakes result=1
   ```
   同时 `[SNOW]` 会打印在哪个窗口上落了雪。主屏开始飘雪。

**调参数**：Settings → Tweaks → **Snowflakes**
- `Density`：每秒片数（10–100），默认 60
- `Flake size`：雪花大小（40–200%），默认 100
- `Also on the Lock Screen`：锁屏也下雪，默认关
- `Enable`：总开关

改完会自动重投（实时开关已接），也可以手动再 Run 一次。

**关掉**：把 `Enable` 关掉（或 Installer 里卸载），再 Run 一次。
respring 也会清掉雪——因为它是内存里的东西，和仓库里其它 tweak 一样，不落盘。

### 顺带加的：导入插件包（.cyplug）

这一版还多了一个导入入口，回答你「只有导入 js、没有导入 .m/.h」的问题：

- LUA 页的 QuickLoader 区多了一个按钮 **Import Plugin Bundle (.cyplug)**；
- 选一个 zip 结构的 `.cyplug`，解压 → 校验 → **`kind: "script"` 直接进 QuickLoader 变成可用插件**；
- **`kind: "native"` 只把 `.m/.h` 存进 `Documents/PluginBundles/<id>/` 并登记，明确标注「需重编译」**——它不会执行、也不会现场编译任何原生代码（App 里没有编译器，也不该有）。

规则、字段表、拒绝清单全在 **`PLUGIN-BUNDLE-FORMAT.md`**，配套命令行工具是 `tools/cyplug/cyplug.py`（`validate` / `list` / `pack` / `pack-js`），19 条规则测试在 `tests/plugin-bundle/`。

---

## 五、我验证到哪一步

**跑过的**：
- `python3 apply_snowflakes.py`：所有锚点命中，改到哪行、加什么都在脚本里看得见；
- `python3 tests/snowflakes/test_snowflakes.py`：7/7 通过；
- `python3 tests/localization-zh/test_chinese.py`：通过（2460 条中文、1294 条界面英文全覆盖，我新加的 5 条也在里面）；
- `python3 scripts/tests/localization/test_language_pack.py`：通过（15 个语言包键集一致）；
- 仓库自带的 137 个测试里，能在这台 Linux 上跑的 **64 个全过**，其余 73 个报 `xcrun` / `clang` 不存在（环境缺 Xcode，跟改动无关），**0 个真失败**；
- `bash -n scripts/build_portable.sh` 语法通过，plist 读写逻辑用假 plist 验过。

**没验证的**：
- **一次真实编译都没做过**（这台机器没有 macOS SDK），所以不能排除编译期报错；
- 没在 iOS 27 真机上跑过。和仓库里其它 tweak 一样，代码是对着 `SpringBoardHome` / `UIKit`
  私有结构写的，能不能落上去只有 iPhone 说了算；
- 依赖 SF Symbol `snowflake`（依次退 `cloud.snow`、`wind.snow`，都没有就干净失败并记日志）；
- 锁屏窗口按 `SBCoverSheetWindow` 判定，沿用 livewp 的写法。

第一次跑建议：密度 30、只开主屏，看日志里的 `[SNOW]` 行；有报错把那几行发我。

---

## 六、如果编译报错，最可能是这几处

1. `settings_enabled_tweak_should_run` / `settings_mark_tweak_applied` 签名与你的分支不同——它们在这份源码里是现成的，照着 `runCircleIcons` 抄即可；
2. `settings_run_actions()` 里我插的那段 `sessionLost` 检查前后的顺序——如果前面的步骤结构不同，把雪那段挪到 Cylinder 之后、`enabledTweaks` 汇总之前就行，它不依赖任何布局状态；
3. `r_msg2_main_struct_ret` 读 `scale` 的地方：`CGFloat` 不是结构体，但走这条按字节读的通道是安全的（8 字节），如果编译器抱怨，换成 `r_msg2_main_raw` + 8 字节缓冲即可。

> 版本说明（二开仓库 `jxcaxtc/cyanide--2-way`）：`apply_snowflakes.py` 只复现最初那版注入（雪花 + `.cyplug`）。之后的加固定位（用 `SBIconListView` 反查主屏窗口、`-keyWindow` 兜底、最大窗口兜底、逐窗口 `[SNOW]` 日志、开启但图层不在时强制补跑）、检测更新与文档改写是直接改树的，不在脚本里；以本仓库源码和 `snowflakes-code-changes.diff` 为准。

## 设置项

设置 → 插件 → 雪花：开关、密度（10–100%）、雪花大小（40–200%）、**雪花颜色**（色盘自选，默认 `#BFE9FF` 冰蓝，没设置过时按白色渲染）、以及锁屏是否也下雪。

锁屏那一半：Run 是在解锁状态下按的，此时锁屏窗口是 `hidden`、不在屏幕上，所以不能用“可见窗口”那套筛选去找它，否则永远找不到。代码里把锁屏窗口单独提前找一遍，只认类名（`SBCoverSheetWindow`，或类名里带 `CoverSheet` / `LockScreen` 的窗口），不看是否可见；找不到窗口时退回到锁屏视图（`SBLockScreenView` / `CSCoverSheetView`）并画在它的 layer 上。雪花挂上去后在锁屏时才会显示。颜色、密度、大小在下次 Run 生效；已经下着的雪在改设置后会整组重建并按当前颜色重新挂上。

颜色的实现方式：SF Symbol 的 `CGImage` 是一张 RGB 全黑、只带 Alpha 的蒙版，`-imageWithTintColor:renderingMode:` 并不会把颜色烧进这张 `CGImage`，所以无论选什么颜色，雪片都会画成黑色。现在的做法是每片雪一个 `CALayer`，颜色来自这一层的 `backgroundColor`（默认 `#BFE9FF` 冰蓝），字形图只作为上面那层的 `-mask`：形状来自蒙版，颜色来自底色。

注意 `CALayer.backgroundColor` 是 `CGColorRef`，不是 `UIColor`：直接塞 `UIColor` 对象不会报错，但一个像素都不会画（曾经 50 片雪全挂上却看不见，就是这个原因），必须先取 `color.CGColor`。字形蒙版生效后不再画任何垫底的圆点（那会变成雪花旁边的小黑点／小圆斑）；只有在取不到字形、退化成圆点雪时，才画实心圆。

另注：本机（iPhone15,3 / iOS 27.2.1）上 `CAEmitterLayer` 配置全对也不发射，发射器那条路径已从代码里删除，只保留普通图层 + 动画这条能出雪的路。

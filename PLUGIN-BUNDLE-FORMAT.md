# 插件包格式：`.cyplug`

这份文档就是规则本身。`Cyanide/tweaks/plugin_bundle.m` 是它的实现，
`tools/cyplug/cyplug.py` 是同一套规则的参考实现（打包 / 校验都能在电脑上先跑一遍）。
两者与本文冲突时，以本文为准。

一句话：**`.cyplug` 就是一个 ZIP，根上放 `bundle.json`。**
`kind: "script"` 的包进去就能用；`kind: "native"` 的包是 `.m`/`.h` 源码，
手机上没有编译器，所以它的生效方式只有一种：把源码放进仓库 `plugins/native/<id>/`，
重新编译，`scripts/plugin_native_gen.py` 会把它编进 App，QuickLoader 页面上就多出
一行「应用 <名字>」。这条路已经打通，不需要手改 Xcode 工程。

---

## 一、目录长什么样

```
snow.cyplug  (ZIP)
├── bundle.json          必需，UTF-8 JSON，≤ 64 KiB
├── main.js              kind = "script" 时必需（或用 entry 指定别的 .js）
├── assets/…             可选，脚本要用的图片等（单文件 ≤ 2 MiB）
└── src/snowflakes.m      kind = "native" 时必需，至少一个 .m
    src/snowflakes.h     可选
```

**用「文件」App 的“压缩”直接压一个文件夹也行**：如果根上没有 `bundle.json`，
但整个包里只有一层文件夹，导入器会进去找一次。再深就不认了。

---

## 二、`bundle.json` 字段

| 字段 | 必填 | 规则 |
| --- | --- | --- |
| `spec` | ✔ | 必须是数字 `1`。以后要改格式就加 2，旧 App 会直接拒绝新包，不会瞎猜。 |
| `id` | ✔ | 反向域名，全小写：至少两段、每段 `[a-z0-9-]` 且首尾是字母数字、每段 ≤ 32 字符、总长 ≤ 96。**它同时是安装目录名和注册表键**，所以卡得很死。 |
| `name` | ✔ | 1–48 字符，显示用。 |
| `version` | ✔ | `1.0` 或 `1.2.3`，每段纯数字，≤ 6 位。 |
| `kind` | ✔ | `"script"` 或 `"native"`，没有第三种。 |
| `entry` | script 时必填 | 相对路径，扩展名必须是 `.js`，默认 `main.js`。 |
| `replace` | 可选 | `true` 才允许覆盖已装的同一个 `id`；否则拒绝，**不会**默默顶掉别人。 |
| `files` | 可选 | `[{"path": "main.js", "sha256": "…64 位十六进制…"}, …]`。一旦写了，就是严格模式：列出的文件必须逐个对上哈希，**没列的文件一律拒绝**。 |
| `author` `description` `minAppVersion` | 可选 | 文本，≤ 512 字符。目前只记录、不显示，也不做版本门控。 |

最小可用例子：

```json
{
  "spec": 1,
  "id": "com.you.snowflakes",
  "name": "Snowflakes",
  "version": "1.0",
  "kind": "script",
  "entry": "main.js"
}
```

---

## 三、硬规则（不满足就整包拒绝，什么都不留）

| # | 规则 | 为什么 |
| --- | --- | --- |
| R1 | 扩展名只能是 `.cyplug` 或 `.zip`；归档 ≤ **8 MiB** | 插件是文本，不该有体积可言；解压预算也小。 |
| R2 | 根上必须有 `bundle.json`（或整个包只有一层文件夹、里面是它） | 没有清单就没有 id 和 kind，宁可拒绝。 |
| R3 | 解压后 ≤ **256** 个文件，目录深度 ≤ **4**，`bundle.json` ≤ 64 KiB | 挡住解压炸弹和小动作。 |
| R4 | 路径必须相对：不许 `/` 开头、不许 `..`、不许 `:`、不许反斜杠；每个组件只允许 `[A-Za-z0-9._-]`、≤ 96 字符 | 这层校验在解压器之外再做一遍。 |
| R5 | **不许符号链接** | 不许链接到包外。 |
| R6 | 单文件上限：`main.js` **512 KiB**，其它文件 **2 MiB**；空文件也算错 | — |
| R7 | **不许携带编译产物**：`.dylib .so .a .o .framework .deb .ipa .app .xcarchive .dSYM .macho .arm64 .arm64e .bundle .plist` | 这个 App 只加载自己编译进主体的代码；外来二进制需要同款签名和 entitlements，导入器不会假装能装。 |
| R8 | `kind = "script"`：`entry` 必须存在、必须是 UTF-8、必须能读成非空字符串 | 否则 QuickLoader 拿到空脚本会静默什么都不做。 |
| R9 | `kind = "native"`：`.m`/`.h` 只允许放在包里（建议 `src/`），导入时**不会被执行、不会被编译**，只登记 + 告诉你放进 `plugins/native/<id>/` 重编译；重编译后由 `scripts/plugin_native_gen.py` 编进 App | iOS 上没有编译器；这是边界，不是偷懒。 |
| R13 | `kind = "native"` 必须有 `"native": { "class": "类名" }`，`class` 是合法 Objective-C 类名；`native.sources` 若写了，每一项必须是包里存在的 `.m` | 编不进去的包在导入时就该被拒，而不是等一次重编译之后才发现。 |
| R10 | `id` 已存在且没写 `"replace": true` → 拒绝 | 覆盖安装是一个决定，不是副作用。 |
| R11 | 任何一步失败：解压目录整体删除，注册表不动 | 不留半个包。 |
| R12 | 安装位置固定 `Documents/PluginBundles/<id>/`，注册表是 `NSUserDefaults` 的 `PluginBundlesRegistry` | 用户在「文件」App 里能看到、能删。 |

---

## 四、装进去之后发生什么

**`kind: "script"`**
1. 校验通过 → 把 `entry` 交给 QuickLoader，槽位归属写成 `bundle://<id>`；
2. 参数照旧来自脚本里的 `//@param:slider|Var|标签|默认值` 行，导入器不额外定义；
3. 回主界面按 **Apply Tweaks**（或 QuickLoader 段里的 Activate / Re-run），就跑了。

**`kind: "native"`**
1. 文件落在 `Documents/PluginBundles/<id>/src/`；
2. 弹窗明确说“没有编译、没有运行”；
3. 要生效，只能把它按 `SNOWFLAKES.md` 的接入方式并进 `Cyanide/tweaks/`，重新编译 App。

---

## 五、在电脑上先验一遍（推荐）

`tools/cyplug/cyplug.py` 是同一套规则的参考实现，装包之前跑一次能省掉手机上的试错：

```bash
python3 tools/cyplug/cyplug.py validate snow.cyplug      # 只校验，列出每个文件
python3 tools/cyplug/cyplug.py list snow.cyplug          # 打印清单摘要
python3 tools/cyplug/cyplug.py pack ./my-plugin out.cyplug   # 由文件夹打包（会算 sha256）
python3 tools/cyplug/cyplug.py pack-js --js snowflakes.js \
        --id com.you.snowflakes --name Snowflakes --version 1.0 out.cyplug
```

仓库里的 `examples/snowflakes-1.0.cyplug` 就是上面第二条命令打出来的
（`kind: script`，装上即可用）；`examples/hello-native-1.0.cyplug`
是 `kind: native` 的样子（只有源码，导入后提示重编译）。

`tests/plugin-bundle/test_plugin_bundle.py` 用这些命令把 R1–R12 逐条跑了一遍：
好的包必须过，坏的包必须被逐条理由拒绝。

---

## 六、为什么不是“把 .m 编译一下”

如果哪天你问「能不能导入 `.m` 直接跑」，答案是这条链上断在三个地方，缺一不可：

1. **没有编译器**：iOS 里没有 clang，App 也不带 SDK；
2. **没有签名**：即使编出 `.dylib`，SpringBoard 也不会加载一个不是本 App 签名、没有对应 entitlements 的库；
3. **tweak 的机制是远程调用**：Cyanide 的插件不是注入的代码，而是这个 App 通过 RemoteCall 远程指挥 SpringBoard
   （见 `SNOWFLAKES.md` 第一节）。所以“插件”天然属于 App 主体，属于编译期。

因此规则就定成这样：**能立刻跑的写成脚本，`.m`/`.h` 打包进来当作“待编译源码”**，
导入器负责把它们摆好、校验好、说清楚下一步，而不是假装装上了。

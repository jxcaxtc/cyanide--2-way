# plugins/native —— 编进 App 的原生插件

这里每个文件夹是一个 `kind: "native"` 的插件包，长得和 `.cyplug` 里的一样：

```
plugins/native/com.you.gravity/
    bundle.json          id / name / version / kind "native"
                         "native": { "class": "CyanideGravityPlugin",
                                     "sources": ["src/gravity.m"] }
    src/gravity.m        你的实现
    src/gravity.h        可选
```

文件夹名必须等于 `bundle.json` 里的 `id`。没有编译器在手机上，所以原生插件不是
“装上就生效”，而是**编进 App**：`scripts/plugin_native_gen.py` 把它们收进
`Cyanide/tweaks/PluginNativeGenerated.m`，那个文件里 `#include` 每个源码、并发布
一张记录表；Cyanide 启动后 QuickLoader 页面上就有「应用 <名字>」的一行，点它等于走一次
Apply Tweaks。

## 一个插件长什么样

```objc
#import <Foundation/Foundation.h>
#import <stdio.h>

@interface CyanideGravityPlugin : NSObject
@end

@implementation CyanideGravityPlugin

+ (bool)apply            // SpringBoard 会话是开着的，remote_objc.h / sb_walk.h 都能用
{
    return true;
}

+ (bool)revert            // 把 apply 做的事收回去；返回是否收干净
{
    return true;
}

+ (bool)isRunning         // 可选；不写就由宿主记“上次 apply 成功了”
{
    return false;
}

@end
```

类名要和 `bundle.json` 的 `native.class` 一字不差。

**注意**：所有源码被 `#include` 进同一个编译单元，所以辅助函数一律写 `static`，名字加
自己的前缀，否则两个插件会撞符号。

## 怎么加一个

1. 把包拷进来：`cp -r <解压出来的包> plugins/native/<id>/`（文件夹名 = id）。
2. `python3 scripts/plugin_native_gen.py`，或者直接构建，`scripts/build_portable.sh`
   和 CI 都会先跑这一步。
3. 编译、装、打开 Cyanide → QuickLoader → 点「应用 <名字>」。
4. 不想要了：删掉那个文件夹，再跑一次生成器（表会缩回去），重新编译。

`plugins/native/com.cyanide.example/` 是最小样例，只打一行日志，留着用来确认这条链路是通的；
删掉它不影响任何别的功能。

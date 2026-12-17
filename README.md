# PoppyFPSUnlock

给 Unity 游戏解除 30 帧锁的 dylib 工程，目标应用 **Poppy Playtime Chapter 5**（`com.mobentertainment.PoppyPlaytimeChapter5`）。

编译好的成品在 `dist/FPSUnlock.dylib`（由 CI 自动构建并提交回来），可以直接丢进 LiveContainer。

## 它做三件事

1. **Hook CADisplayLink**：`setPreferredFramesPerSecond:`、`setFrameInterval:`、`setPreferredFrameRateRange:` 全部强制为 120 / 1 / (120,120,120)。
2. **扫 Unity 符号并 Hook**：在 `UnityFramework` 的 Mach-O 符号表里模糊匹配 `targetFrameRate` 和 `vSyncCount`，命中的函数一律改成 120 / 0。
3. **延迟重设**：启动后 3s / 8s / 15s / 30s 各再压一次，防止游戏在 splash 之后自己改回 30。

## ⚠️ 一个必须知道的限制

`CADisableMinimumFrameDurationOnPhone` **没法在运行时补**。系统在进程启动前就读它，dylib 执行时已经晚了。想真正跑 120Hz，必须先把键写进 IPA 的 Info.plist 再重签：

```bash
python3 patch_info_plist.py 原版.ipa 已打补丁.ipa
```

不改这个键，系统层面会把你压在 60Hz 上限，dylib 只能把 30 提到 60。

## 编译

**方式一：GitHub Actions（不用 Mac）**

仓库已带 `.github/workflows/build.yml`，push 就自动编译。它不装 Theos，直接用 clang + LLVM 的 `ld64.lld` 交叉编译：

```
clang -target arm64-apple-ios15.0 -isysroot iPhoneOS16.5.sdk \
  -dynamiclib -fobjc-arc \
  -framework Foundation -framework UIKit -lobjc \
  -undefined dynamic_lookup -fuse-ld=lld \
  FPSUnlock.m -o FPSUnlock.dylib
```

编完会把 dylib 提交到 `dist/FPSUnlock.dylib`，同时作为 artifact 上传。

**方式二：本地 Theos（macOS 或已配好工具链的 Linux）**

```bash
export THEOS=$HOME/theos
make package FINALPACKAGE=1
```

Makefile 在 Linux 上会自动加 `-fuse-ld=$(command -v ld64.lld)`，因为 Linux 没有 Apple 的 ld64。

## 源码为什么是 .m 而不是 Tweak.x

没用 Logos 的 `%ctor` / `%hook`，改用 `__attribute__((constructor))` + 直接调 `MSHookMessageEx`。好处是不依赖 Theos 的 Logos 预处理器，任何 clang 都能编；`MSHookMessageEx` / `MSHookFunction` 这两个符号声明成 extern，链接时 `-undefined dynamic_lookup` 放行，运行时由 ElleKit 提供。

## 丢进 LiveContainer

1. 「文件」App → LiveContainer 主容器 → `Tweaks` 目录，放入 `FPSUnlock.dylib`。
2. LC 的「模块」页找到它，**长按 → 签名**（不签名不加载）。
3. 长按游戏 → 设置 → 模块文件夹，指向该目录。
4. **彻底杀掉游戏后台再开**。

## 排查

Console 里过滤 `[FPSUnlock]`：

- `已挂 setPreferredFramesPerSecond:` → 最外层成功
- `符号 Hook 结果：targetFrameRate N 处` → N>0 说明 Unity 层也中了
- `目标帧率 120，Bundle: com.mobentertainment.PoppyPlaytimeChapter5` → 确认注入成功、Bundle ID 没搞错

全是 0 说明这版 Unity 把符号 strip 了，只能改走 IL2CPP `global-metadata.dat` 那条路。

## 已知干扰项

iOS 系统层面还有独立的限帧行为：下拉通知、调音量、退后台再回来，都可能把 ProMotion 临时压到 30Hz。这跟游戏自己的锁是两回事。把源码顶部 `DEBUG_OVERLAY` 改成 `1` 会多一个实时 FPS 悬浮窗，先分清是游戏锁还是系统锁。

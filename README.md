# PoppyFPSUnlock

给 Unity 游戏解除 30 帧锁的 Theos Tweak 工程，目标应用是 **Poppy Playtime Chapter 5**（`com.mobentertainment.PoppyPlaytimeChapter5`）。

## 它做三件事

1. **Hook CADisplayLink**：`setPreferredFramesPerSecond:`、`setFrameInterval:`、`setPreferredFrameRateRange:` 全部强制成 120 / 1 / (120,120,120)。
2. **扫 Unity 符号并 Hook**：在 `UnityFramework` 的 Mach-O 符号表里模糊匹配 `targetFrameRate` 和 `vSyncCount`，命中的函数一律改成 120 / 0。IL2CPP 混淆名也能吃到，因为用的是包含匹配不是全等。
3. **延迟重设**：启动后 3s / 8s / 15s / 30s 各再压一次，防止游戏在 splash 之后自己把帧率改回 30。

## ⚠️ 一个必须知道的限制

`CADisableMinimumFrameDurationOnPhone` 这个键**没法在运行时补**。系统在进程启动前就读它，tweak 执行的时候已经晚了。所以想真正跑到 120Hz，必须先用 `patch_info_plist.py` 把键写进 IPA 的 Info.plist，再重签安装：

```bash
python3 patch_info_plist.py 原版.ipa 已打补丁.ipa
```

不改这个键的话，Dock 层会把你压在 60Hz 上限，tweak 只能把 30 提到 60。

## 编译

**本地（macOS / Linux + Theos）**

```bash
export THEOS=$HOME/theos
make package FINALPACKAGE=1
```

产物：
- `.theos/obj/iphone/FPSUnlock.dylib`（要的就是这个）
- `packages/com.yonghao.fpsunlock_0.1.0_iphoneos-arm64.deb`

**云端（没有 Mac）**

仓库里已经带了 `.github/workflows/build.yml`，推上 GitHub 后 Actions 会自动装 Theos、拉最新 iPhoneOS SDK、编译、并把 `FPSUnlock.dylib` 作为 artifact 上传。下载 artifact 解压就能拿到 dylib。

## 丢进 LiveContainer

1. 打开 LiveContainer → 桌面找到「文件」App → LC 主容器 → `Tweaks` 目录，把 `FPSUnlock.dylib` 放进去。
2. 回 LC 的「模块」页，找到 `FPSUnlock.dylib`，**长按 → 签名**（不签名不会加载）。
3. 长按游戏图标 → 设置 → 模块文件夹，指向放 dylib 的那个目录。
4. **彻底从后台杀掉游戏再开**（旧进程不会重新吃 dylib）。

## 排查

用 Console.app 或 LC 里的 ConsoleLogs，过滤 `[FPSUnlock]`：

- `已挂 setPreferredFramesPerSecond:` → CADisplayLink 层成功了
- `符号 Hook 结果：targetFrameRate N 处` → N > 0 说明 Unity 层也中了
- 全都是 0 → 符号名不在这两个关键字里，说明这个版本编译时把符号去掉了（strip），得换 IL2CPP 元数据（global-metadata.dat）那条路，比 dylib Hook 难得多

## 已知的干扰项

iOS 系统层面还有独立的限帧行为：下拉通知、调音量、退后台再回来，都可能把 ProMotion 临时压到 30Hz。这跟游戏自己的锁是两回事，测试时可以把 `DEBUG_OVERLAY` 改成 `1` 编一个带实时 FPS 悬浮窗的版本，先确认是游戏锁还是系统锁。

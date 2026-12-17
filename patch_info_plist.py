#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
给已经解密/签名的游戏 IPA 补两个 Info.plist 键：
  CADisableMinimumFrameDurationOnPhone = true    -> 允许 iPhone 上跑到 120Hz
  UIApplicationSceneManifest 不动               -> 保持原样

为什么必须静态改包而不是运行时 Hook：
系统在进程起来之前就会读这两个键，tweak 跑起来的时候已经晚了，
运行时改 infoDictionary 只是改内存镜像，对 CADisplayLink 上限没有任何作用。

用法：
    python3 patch_info_plist.py 原始.ipa 输出.ipa
"""

import os
import plistlib
import shutil
import sys
import tempfile
import zipfile

TARGET_KEYS = {
    "CADisableMinimumFrameDurationOnPhone": True,
}


def patch(plist_path: str) -> dict:
    with open(plist_path, "rb") as f:
        info = plistlib.load(f)

    changed = {}
    for k, v in TARGET_KEYS.items():
        if info.get(k) != v:
            info[k] = v
            changed[k] = v

    with open(plist_path, "wb") as f:
        plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)

    return changed


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(1)

    src, dst = sys.argv[1], sys.argv[2]
    if not os.path.isfile(src):
        sys.exit(f"找不到输入文件：{src}")

    tmp = tempfile.mkdtemp()
    try:
        # 1) 解包到临时目录
        with zipfile.ZipFile(src) as z:
            z.extractall(tmp)

        payload = os.path.join(tmp, "Payload")
        apps = [d for d in os.listdir(payload) if d.endswith(".app")]
        if not apps:
            sys.exit("IPA 里没找到 Payload/*.app")
        app_dir = os.path.join(payload, apps[0])
        info_path = os.path.join(app_dir, "Info.plist")

        # 2) 改键值
        changed = patch(info_path)
        if changed:
            print("已写入：", ", ".join(changed.keys()))
        else:
            print("键值已存在，无需修改")

        # 3) 重新打包。注意必须用 store 压缩方式，部分安装器不接受 deflate 的 IPA
        with zipfile.ZipFile(dst, "w", zipfile.ZIP_STORED) as z:
            for root, _, files in os.walk(tmp):
                for fn in files:
                    full = os.path.join(root, fn)
                    arc = os.path.relpath(full, tmp)
                    z.write(full, arc)

        print(f"输出：{dst}")
        print("提醒：重打包后签名失效，必须用 LiveContainer / SideStore 重新签名再装。")

    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()

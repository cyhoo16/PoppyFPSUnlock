TARGET = iphone:clang:latest:15.0

# LiveContainer 是 arm64 环境；arm64e 需要新版 clang，云端工具链不稳就先只用 arm64。
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FPSUnlock
FPSUnlock_FILES = Tweak.x
FPSUnlock_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

# Linux 上没有 Apple 的 ld64，用 LLVM 的 ld64.lld 代替。
# 只在 Linux 生效，macOS 上保持原生链接器。
ifeq ($(shell uname),Linux)
FPSUnlock_LDFLAGS = -fuse-ld=$(shell command -v ld64.lld)
endif

include $(THEOS_MAKE_PATH)/tweak.mk

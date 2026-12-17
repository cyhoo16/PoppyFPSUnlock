TARGET = iphone:clang:latest:15.0

# LiveContainer 是 arm64 环境；arm64e 需要新版 clang，本地工具链不稳就先只用 arm64。
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FPSUnlock
FPSUnlock_FILES = FPSUnlock.m
FPSUnlock_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

# Linux 上没有 Apple 的 ld64，用 LLVM 的 ld64.lld 代替。
ifeq ($(shell uname),Linux)
FPSUnlock_LDFLAGS = -fuse-ld=$(shell command -v ld64.lld)
endif

include $(THEOS_MAKE_PATH)/tweak.mk

# 顺带放一份 ellekit 兼容的过滤配置，LC 不读它，但装在越狱设备上会用
after-install::
	@echo "dylib: $(THEOS_OBJ_DIR)/$(TWEAK_NAME).dylib"

TARGET = iphone:clang:latest:15.0

# LiveContainer 是 arm64 环境；arm64e 需要新版 clang，云端工具链不稳就先只用 arm64。
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FPSUnlock
FPSUnlock_FILES = Tweak.x
FPSUnlock_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

# 构建后顺手把 deb 里的 dylib 拷出来，方便直接丢进 LiveContainer
after-install::
	@echo "== 打包完成，dylib 在 .theos/obj/iphone/*/FPSUnlock.dylib =="

TARGET = iphone:clang:latest:15.0

# LiveContainer 是 arm64 环境；arm64e 留作可选，mainline clang 支持不全时去掉它。
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FPSUnlock
FPSUnlock_FILES = Tweak.x
FPSUnlock_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

# 构建后顺手把 deb 里的 dylib 拷出来，方便直接丢进 LiveContainer
after-install::
	@echo "== 打包完成，dylib 在 .theos/obj/iphone/*/FPSUnlock.dylib =="

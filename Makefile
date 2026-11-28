# LyricFlowLite —— 锁屏歌词精简重写版
# 目标：iOS 17 原生播放器 + 悬浮锁屏歌词层

INSTALL_TARGET_PROCESSES = SpringBoard

# 支持 arm64 与 arm64e（Dopamine 在 arm64e 设备上也以 arm64 运行）
ARCHS = arm64 arm64e

# iOS 15+（iOS 17 锁屏结构）
# 显式用 theos/sdks 的 16.5 SDK（含 Preferences 私有框架 tbd），避免 theos 选 Xcode 公开 SDK（缺私有框架）
TARGET = iphone:clang:16.5:15.0

# Dopamine Rootless 安装到 /var/jb
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LyricFlowLite

LyricFlowLite_FILES = Tweak.x \
	LFPreferences.m \
	LFLyricParser.m \
	LFLyricFetcher.m \
	LFLockScreenOverlay.m

LyricFlowLite_CFLAGS = -fobjc-arc -Wno-unguarded-availability

# MediaRemote 通过 dlopen/dlsym 动态加载（见 Tweak.x），无需链接私有框架
# 公开 SDK 即可编译

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LyricFlowLitePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk

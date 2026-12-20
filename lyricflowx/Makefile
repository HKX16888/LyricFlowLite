# LyricFlowX —— 照 1.4.1 的歌词实现重写（无插件播放器，保留系统原生播放器）
INSTALL_TARGET_PROCESSES = SpringBoard

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LyricFlowX

LyricFlowX_FILES = Tweak.x \
	LFPreferences.m \
	LFLyricParser.m \
	LFLyricFetcher.m \
	LFLyricRow.m \
	LFLyricListView.m \
	LFPalette.m

LyricFlowX_FRAMEWORKS = UIKit QuartzCore
LyricFlowX_CFLAGS = -fobjc-arc -Wno-unguarded-availability

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LyricFlowXPrefs LyricFlowCapture
include $(THEOS_MAKE_PATH)/aggregate.mk

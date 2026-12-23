# MusicPitch 0.4.0 —— Apple Music 内「升调 / 降调」（变调不变速）
#
# 拆成两个独立 dylib，彻底隔离 UI 与音频：
#   MusicPitchUI.dylib     只注入 Music（Bundles com.apple.Music），链接 UIKit/QuartzCore，
#                          只显示悬浮按钮和调音面板，不含任何音频代码。
#   MusicPitchDaemon.dylib 只注入 audiomxd / mediaserverd，纯 C，只链接 AudioToolbox，
#                          不链接 Foundation / UIKit / ObjC，避免 UIKit 进入系统音频服务
#                          导致卡死黑屏（0.3.0 的问题）。启动时不安装任何 hook，音调非 0 才装。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MusicPitchUI MusicPitchDaemon

MusicPitchUI_FILES = UI.x
MusicPitchUI_FRAMEWORKS = Foundation UIKit QuartzCore
MusicPitchUI_CFLAGS = -fobjc-arc -fblocks -Wno-unguarded-availability -Wno-deprecated-declarations

MusicPitchDaemon_FILES = Daemon.c
MusicPitchDaemon_FRAMEWORKS = AudioToolbox
MusicPitchDaemon_CFLAGS = -fblocks -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	killall -9 Music >/dev/null 2>&1 || true
	killall -9 audiomxd >/dev/null 2>&1 || true
	killall -9 mediaserverd >/dev/null 2>&1 || true

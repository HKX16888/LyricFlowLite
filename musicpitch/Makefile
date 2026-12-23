# MusicPitch —— Apple Music 音乐升调/降调（变调不变速）
# 在 mediaserverd 的 AudioUnitRender('mcmx' 系统混音) 上用 AUNewTimePitch 做实时变调，
# Music App 内提供可拖动悬浮按钮 + 调音面板，通过 notifyd 全局状态跨进程传半音数。
# UIKit/QuartzCore 用 weak_framework 弱链接：mediaserverd 不加载 UIKit，只有 Music 进程用 UI。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MusicPitch

MusicPitch_FILES = Tweak.x
MusicPitch_FRAMEWORKS = Foundation AudioToolbox
MusicPitch_LDFLAGS = -weak_framework UIKit -weak_framework QuartzCore
MusicPitch_CFLAGS = -fobjc-arc -fblocks -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	killall -9 Music >/dev/null 2>&1 || true
	killall -9 mediaserverd >/dev/null 2>&1 || true

# MusicPitch 0.3.0 —— Apple Music 内「升调 / 降调」（变调不变速）
# 音频：只在系统音频服务进程 audiomxd（iOS 17+）/ mediaserverd（iOS 15/16）里
#       hook AudioUnitRender，对最外层输出总线做纯 C 实时 WSOLA 变调；
#       Music 进程不安装任何音频 hook，只挂悬浮按钮和调音面板。
# UIKit/QuartzCore 用 weak_framework 弱链接：音频守护进程不加载 UIKit，只有 Music 用 UI。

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
	killall -9 audiomxd >/dev/null 2>&1 || true
	killall -9 mediaserverd >/dev/null 2>&1 || true

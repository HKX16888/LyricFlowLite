# Camera27PaletteHost —— 只保留 danny Camera27Port 的调色盘
# 宿主小 tweak：强制关闭新版 Chrome / 液态玻璃 / 专业控制 / 直方图 / EXIF，
# 在原生 iOS 16 相机界面上加一个「调色」悬浮按钮，弹出 danny 的 C27StylePadView。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Camera27PaletteHost

Camera27PaletteHost_FILES = Tweak.x
Camera27PaletteHost_FRAMEWORKS = UIKit CoreGraphics
Camera27PaletteHost_CFLAGS = -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

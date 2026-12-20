# Camera27PaletteHost —— 独立精简的调色盘（自带风格引擎与配方资源）
# 0.3.0：不再依赖 danny 的安装包；自制 iOS 18 风格调色盘 UI，入口在右上角。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Camera27PaletteHost

Camera27PaletteHost_FILES = Tweak.x LFPalette18View.m
Camera27PaletteHost_FRAMEWORKS = UIKit CoreGraphics QuartzCore AVFoundation
Camera27PaletteHost_CFLAGS = -fobjc-arc -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

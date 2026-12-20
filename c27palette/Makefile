# Camera27PaletteHost —— 独立精简的调色盘（自带风格引擎与配方资源）
# 0.4.1：修复 0.4.0 启动闪退（ivar 类型检查）；0.4.0：修复打开黑屏；入口改为 iOS 18 同款小点阵图标并顶替原生摄影风格按钮位置（不挡实况）。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Camera27PaletteHost

Camera27PaletteHost_FILES = Tweak.x LFPalette18View.m
Camera27PaletteHost_FRAMEWORKS = UIKit CoreGraphics QuartzCore AVFoundation
Camera27PaletteHost_CFLAGS = -fobjc-arc -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

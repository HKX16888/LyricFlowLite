# Camera27PaletteHost —— 独立精简的调色盘（自带风格引擎与配方资源）
# 0.7.0：入口与原生实况按钮对齐 / 打开关闭与切换风格动画 / 拍后把风格烘焙进照片（修复不生效）
# 0.6.0：界面按 iOS 18 原生调色盘排版；0.5.0：入口固定/取景恢复/快门转发；0.4.1：修闪退；0.4.0：修打开黑屏。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Camera27PaletteHost

Camera27PaletteHost_FILES = Tweak.x LFPalette18View.m
Camera27PaletteHost_FRAMEWORKS = UIKit CoreGraphics QuartzCore AVFoundation ImageIO
Camera27PaletteHost_CFLAGS = -fobjc-arc -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

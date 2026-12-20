# Camera27PaletteHost —— 只保留 danny Camera27Port 的调色盘
# 0.2.0：宿主小 tweak，强制关闭新版 Chrome / 液态玻璃 / 专业控制 / 直方图 / EXIF，
# 隐藏 danny 的实时预览层以修复 iOS 17 画面畸变，提供自绘 iOS 18 风格调色盘界面，
# 入口优先插入原生相机上滑二级菜单的滤镜按钮旁（没有则悬浮按钮兜底）。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Camera27PaletteHost

Camera27PaletteHost_FILES = Tweak.x LFPalette18View.m
Camera27PaletteHost_FRAMEWORKS = UIKit CoreGraphics QuartzCore
Camera27PaletteHost_CFLAGS = -fobjc-arc -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

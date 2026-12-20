# Camera27PaletteHost —— 独立精简的调色盘（自带风格引擎与配方资源）
# 0.8.1：安全版：关闭写盘 Metal 烘焙/预热，先保证拍照不闪退且能存照片（保留实时预览/调色盘/快门修复）
# 0.8.0：取景窗实时变色（自挂抽帧→FrameBus→Metal预览层，aspect-fill防畸变）+ 屏蔽引擎Camera hook防闪退 + 调色盘内快门直调拍照 + 写盘烘焙缩尺寸降显存
# 0.7.1：修拍后闪退/相册无照片：写盘烘焙加崩溃自保护+分步日志+异常捕获，打开调色盘后台预热 Metal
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

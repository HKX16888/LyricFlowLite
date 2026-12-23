# MusicPitch 0.2.0 —— 独立本地音乐播放器（参考 TimePitch）
# 用 AVAudioEngine + AVAudioUnitTimePitch 做实时升调/降调、变速，
# 只播放用户导入的本地音频文件；不注入 Music App / 音频守护进程，完全离线。
# 独立 App 打包为 rootless deb，安装到 /var/jb/Applications/MusicPitch.app。

ARCHS = arm64 arm64e

TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = MusicPitch

MusicPitch_FILES = main.m
MusicPitch_FRAMEWORKS = UIKit Foundation AVFoundation UniformTypeIdentifiers
MusicPitch_CFLAGS = -fobjc-arc -fblocks -Wno-unguarded-availability -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/application.mk

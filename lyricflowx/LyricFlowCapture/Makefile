TARGET = iphone:clang:16.5:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LyricFlowCapture

LyricFlowCapture_FILES = LyricFlowCapture.xm
LyricFlowCapture_FRAMEWORKS = Foundation MediaPlayer
LyricFlowCapture_CFLAGS = -fobjc-arc -Wno-unguarded-availability

include $(THEOS_MAKE_PATH)/tweak.mk

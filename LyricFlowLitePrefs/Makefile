TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = LyricFlowLitePrefs

LyricFlowLitePrefs_FILES = LFPRootListController.m
LyricFlowLitePrefs_INSTALL_PATH = /Library/PreferenceBundles
LyricFlowLitePrefs_FRAMEWORKS = UIKit
LyricFlowLitePrefs_PRIVATE_FRAMEWORKS = Preferences
LyricFlowLitePrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

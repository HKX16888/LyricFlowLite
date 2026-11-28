TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = LyricFlowXPrefs

LyricFlowXPrefs_FILES = LFPRootListController.m
LyricFlowXPrefs_INSTALL_PATH = /Library/PreferenceBundles
LyricFlowXPrefs_FRAMEWORKS = UIKit
LyricFlowXPrefs_PRIVATE_FRAMEWORKS = Preferences
LyricFlowXPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

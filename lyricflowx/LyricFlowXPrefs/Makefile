TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

# 注意：BUNDLE_NAME 必须和 layout/Library/PreferenceLoader/Preferences/LyricFlowX.plist
# 里的 <key>bundle</key> 完全一致，否则装出来的目录名和设置入口指的名字对不上，
# 点进「LyricFlowX 锁屏歌词」会加载不到面板（或悄悄加载到旧 LyricFlowLite 的面板）。
BUNDLE_NAME = LyricFlowXPrefs

LyricFlowXPrefs_FILES = LFPRootListController.m LFPChoiceListView.m LFPRefCell.m \
	LFPNowPlayingController.m ../LFLyricFetcher.m ../LFLyricParser.m ../LFPreferences.m
LyricFlowXPrefs_INSTALL_PATH = /Library/PreferenceBundles
LyricFlowXPrefs_FRAMEWORKS = UIKit
LyricFlowXPrefs_PRIVATE_FRAMEWORKS = Preferences
LyricFlowXPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

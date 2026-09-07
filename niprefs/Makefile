include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NotificationIslandPersistPrefs

NotificationIslandPersistPrefs_FILES = NIPRootListController.m NIPAppListController.m
NotificationIslandPersistPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotificationIslandPersistPrefs_FRAMEWORKS = UIKit
NotificationIslandPersistPrefs_CFLAGS = -fobjc-arc
# 不链接 Preferences（theos/sdks 16.5 SDK 的 tbd 搜索路径实测失灵）——PS 类在设置 App 进程
# 运行时天然存在，-U 标记为动态查找，dyld 加载时自动解析
NotificationIslandPersistPrefs_LDFLAGS = -Wl,-U,_OBJC_CLASS_$_PSListController -Wl,-U,_OBJC_METACLASS_$_PSListController -Wl,-U,_OBJC_CLASS_$_PSSpecifier -Wl,-U,_OBJC_METACLASS_$_PSSpecifier

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/NotificationIslandPersistPrefs.plist$(ECHO_END)

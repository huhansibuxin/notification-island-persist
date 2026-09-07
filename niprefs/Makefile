include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NotificationIslandPersistPrefs

NotificationIslandPersistPrefs_FILES = NIPRootListController.m NIPAppListController.m
NotificationIslandPersistPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotificationIslandPersistPrefs_FRAMEWORKS = UIKit
# libSandy：设置进程沙盒内申请 prefs plist 读写扩展用（Crane 同款，官方 install_to_theos.sh 装）
NotificationIslandPersistPrefs_LIBRARIES = sandy
NotificationIslandPersistPrefs_CFLAGS = -fobjc-arc
# 不链接 Preferences（theos/sdks 16.5 SDK 实测找不到该 framework tbd）——prefs bundle 只在
# 设置 App 进程里运行，PS 类全部运行时可用，dynamic_lookup 让所有符号延迟到 dyld 加载时解析
NotificationIslandPersistPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/NotificationIslandPersistPrefs.plist$(ECHO_END)

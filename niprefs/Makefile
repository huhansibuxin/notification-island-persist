include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NotificationIslandPersistPrefs

NotificationIslandPersistPrefs_FILES = NIPRootListController.m
NotificationIslandPersistPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotificationIslandPersistPrefs_FRAMEWORKS = UIKit
# AltList：App 多选子页的 ATLApplicationListMultiSelectionController 由它提供
# （Choicy 同款：bundle 二进制链接 AltList.framework，加载进设置进程时顺带把 ATL 类带进来）
NotificationIslandPersistPrefs_EXTRA_FRAMEWORKS = AltList
NotificationIslandPersistPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
# 16.5 社区 SDK 没有 Preferences.tbd：Preferences/AltList 的链接符号全部运行时解析
# （v1.2.25 已验证的路子；settings 进程里这些符号天然存在）
NotificationIslandPersistPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/NotificationIslandPersistPrefs.plist$(ECHO_END)

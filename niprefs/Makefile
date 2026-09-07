include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NotificationIslandPersistPrefs

NotificationIslandPersistPrefs_FILES = NIPRootListController.m NIPAppListController.m
NotificationIslandPersistPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotificationIslandPersistPrefs_FRAMEWORKS = UIKit
NotificationIslandPersistPrefs_CFLAGS = -fobjc-arc
# 不链接 Preferences（theos/sdks 16.5 SDK 实测找不到该 framework tbd）——prefs bundle 只在
# 设置 App 进程里运行，PS 类全部运行时可用，dynamic_lookup 让所有符号延迟到 dyld 加载时解析
NotificationIslandPersistPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/NotificationIslandPersistPrefs.plist$(ECHO_END)
# v1.2.25 修复：roothide 设备上设置 App 加载 prefs bundle 需要 .jbroot 标记做 jbroot 路径映射，
# 缺它入口整个不显示（实测：SystemBox/CPUthermal/DaemonDisabler 的 bundle 全带，我们没带→设置里没有入口）。
# rootless 设备上该符号链接无意义但也无害，两个 scheme 统一打上，CI 一份 layout 通吃。
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceBundles/NotificationIslandPersistPrefs.bundle && ln -sf / $(THEOS_STAGING_DIR)/Library/PreferenceBundles/NotificationIslandPersistPrefs.bundle/.jbroot$(ECHO_END)

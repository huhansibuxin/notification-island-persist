export TARGET = iphone:clang:latest:16.0
export ARCHS = arm64e

INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
# v1.2.135 起 CI 只构建 roothide，不再出 rootless。
# 必须用 ?= 条件赋值——make 里普通赋值会覆盖环境变量，CI 传的 roothide 会被打回 rootless。
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

TWEAK_NAME = NotificationIslandPersist

NotificationIslandPersist_FILES = Tweak.xm
# NIP_EXTRA_CFLAGS：CI 的 pure flavor 注入 -DNIP_PURE，编译期剥离全部日志代码；
# log flavor 不注入（变量为空），保持 v1.2.130 原样。
NotificationIslandPersist_CFLAGS = -fobjc-arc $(NIP_EXTRA_CFLAGS)
NotificationIslandPersist_FRAMEWORKS = UIKit
# 安全网：把警告当普通信息，避免 theos 默认 -Werror 因小警告挂掉 CI
ERROR_ON_WARNINGS = 0

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
# 设置页 prefs bundle（Choicy 同款结构：PreferenceBundles + entry 级 bundle 键 + AltList 链接）
SUBPROJECTS += niprefs
include $(THEOS_MAKE_PATH)/aggregate.mk

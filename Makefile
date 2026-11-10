export TARGET = iphone:clang:latest:16.0
export ARCHS = arm64e

INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
# scheme 由 CI/环境变量决定（rootless 默认，roothide 构建时 CI 传 roothide）；
# 必须用 ?= 条件赋值——make 里普通赋值会覆盖环境变量，roothide job 会被打回 rootless
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

TWEAK_NAME = NotificationIslandPersist

NotificationIslandPersist_FILES = Tweak.xm
NotificationIslandPersist_CFLAGS = -fobjc-arc
NotificationIslandPersist_FRAMEWORKS = UIKit QuartzCore
# 安全网：把警告当普通信息，避免 theos 默认 -Werror 因小警告挂掉 CI
ERROR_ON_WARNINGS = 0

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
# 设置页 prefs bundle（Choicy 同款结构：PreferenceBundles + entry 级 bundle 键 + AltList 链接）
SUBPROJECTS += niprefs
include $(THEOS_MAKE_PATH)/aggregate.mk

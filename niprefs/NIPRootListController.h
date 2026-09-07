#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSSwitchTableCell.h>
#import <notify.h>

// libSandy（com.opa334.libsandy，依赖见 control）：设置 App 是沙盒进程，直接读写
// /var/mobile/Library/Preferences 下的 plist 会被沙盒拦掉。进设置页先申请 profile
// （layout/Library/libSandy/NotificationIslandPersist.plist）拿到读写扩展，Crane 同款机制。
// 函数原型与上游 libSandy.h 一致，符号由 Makefile 的 _LIBRARIES = sandy 链接解析。
extern int libSandy_applyProfile(const char *profileName);

// 进设置页任何读写前先调用（幂等，dispatch_once）
extern void NIPApplySandyProfile(void);

@interface NIPRootListController : PSListController
@end

@interface NIPAppListController : PSListController
@end

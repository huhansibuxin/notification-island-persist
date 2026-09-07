#import "NIPRootListController.h"

// 主列表控制器：页面 specifier 全部由 Resources/Root.plist 静态声明
// （开关走 defaults 域 + PostNotification 的官方机制，无需自定义读写；
//   App 多选子页由 ATLApplicationListMultiSelectionController 提供，AltList.framework 链接进本 bundle）。
// v1.2.25 教训：不要直访 _specifiers ivar（崩溃），也不需要重载 specifiers——纯 plist 驱动即可。
@implementation NIPRootListController
@end

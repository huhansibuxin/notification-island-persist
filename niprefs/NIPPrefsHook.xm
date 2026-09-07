#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>
#import <dlfcn.h>

// v1.2.36 实时生效（照抄 Choicy CHPListController 的机制，老板指定"只用 Choicy 的方法"）：
// Choicy 把所有写值收口到 setPreferenceValue:specifier:（文件直写 + 主动 post Darwin 通知），
// 多选页/普通开关共用一条链。我们用 Logos hook PSListController 的同一钩子达成同款效果：
//   %orig（框架/ATL 经 cfprefsd 写值）→ CFPreferencesAppSynchronize 强制落盘 → notify_post
// SB 侧 tweak 收到通知直读 jbroot 里的 plist 文件（v1.2.35 已就绪）→ 白名单/开关即时更新。
// 域过滤：只有 specifier.defaults == 我们的域才动作，其他插件/系统页零影响。
// Root 页 PSSwitchCell 与 ATL 多选 App 开关的保存都走这个标准钩子（设备实锤：
// ATL 把 enabledApps 写进了 defaults 域），一处 hook 全页通吃，不解析不依赖 AltList 内部。
#define NIP_PREFS_DOMAIN "com.huhansibuxin.notificationislandpersist"
#define NIP_PREFS_NOTIFY "com.huhansibuxin.notificationislandpersist.prefschanged"

%hook PSListController
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    %orig;
    @try {
        NSString *defaults = [specifier.properties objectForKey:@"defaults"];
        if (![defaults isEqualToString:@NIP_PREFS_DOMAIN]) return;
        // 强制 cfprefsd 把本域内存态 flush 到磁盘（解决"切完开关文件滞后"的时序问题），
        // 再发 Darwin 通知让 SB 直读文件——事件驱动，零轮询
        CFPreferencesAppSynchronize((__bridge CFStringRef)@NIP_PREFS_DOMAIN);
        notify_post(NIP_PREFS_NOTIFY);
    } @catch (id e) {}
}
%end

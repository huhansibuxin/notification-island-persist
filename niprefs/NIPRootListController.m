// NIPRootListController.m — 通知常驻岛设置主页
// 结构照搬 daemondisabler-roothide 的 ddRootListController 模式：
// specifiers 程序化生成，开关 set/get 读写 plist，写完 notify_post 通知 tweak 热加载。
#import "NIPRootListController.h"

#define NIP_PREFS_PATH  @"/var/mobile/Library/Preferences/com.huhansibuxin.notificationislandpersist.plist"
#define NIP_NOTIFY_NAME "com.huhansibuxin.notificationislandpersist.prefschanged"

@implementation NIPRootListController

void NIPApplySandyProfile(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ libSandy_applyProfile("NotificationIslandPersist"); });
}

- (NSArray *)specifiers {
    // _specifiers 是 PSListController 的受保护 ivar——直接访问会产生链接期硬符号
    // （_OBJC_IVAR_$_PSListController._specifiers），bundle 用 dynamic_lookup 时改走 KVC 零链接依赖
    NSMutableArray *s = [self valueForKey:@"_specifiers"];
    if (!s) {
        s = [NSMutableArray new];

        PSSpecifier *g1 = [PSSpecifier preferenceSpecifierNamed:@"功能" target:self set:NULL get:NULL detail:NULL cell:PSGroupCell edit:NULL];
        [g1 setProperty:@"总开关关闭后所有药丸立即下屏，打开后新通知恢复上岛" forKey:@"footerText"];
        [s addObject:g1];

        PSSpecifier *master = [PSSpecifier preferenceSpecifierNamed:@"常驻总开关" target:self
            set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:)
            detail:NULL cell:PSSwitchCell edit:NULL];
        [master setProperty:@"enabled" forKey:@"key"];
        [s addObject:master];

        PSSpecifier *logging = [PSSpecifier preferenceSpecifierNamed:@"调试日志" target:self
            set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:)
            detail:NULL cell:PSSwitchCell edit:NULL];
        [logging setProperty:@"logging" forKey:@"key"];
        [logging setProperty:@"默认关。开关后写 /var/mobile/Library/Logs/NotifIslandPersist.log，排查问题用" forKey:@"footerText"];
        [s addObject:logging];

        PSSpecifier *g2 = [PSSpecifier preferenceSpecifierNamed:@"通知来源" target:self set:NULL get:NULL detail:NULL cell:PSGroupCell edit:NULL];
        [g2 setProperty:@"开关打开 = 该 App 的通知会上岛常驻；关闭 = 不上岛。微信 / QQ 默认常驻，其余 App 默认不常驻" forKey:@"footerText"];
        [s addObject:g2];

        PSSpecifier *apps = [PSSpecifier preferenceSpecifierNamed:@"常驻 App 选择" target:self
            set:NULL get:NULL detail:[NIPAppListController class] cell:PSLinkCell edit:NULL];
        [s addObject:apps];

        [self setValue:s forKey:@"_specifiers"];
    }
    return [self valueForKey:@"_specifiers"];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NIPApplySandyProfile(); // 沙盒扩展申请（幂等）
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:NIP_PREFS_PATH] ?: @{};
    id v = prefs[key];
    if (v == nil) return [key isEqualToString:@"enabled"] ? @YES : @NO; // 总开关默认开，其余默认关
    return v;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NIPApplySandyProfile(); // 沙盒扩展申请（幂等）
    NSString *key = [specifier propertyForKey:@"key"];
    NSMutableDictionary *prefs = [[NSDictionary dictionaryWithContentsOfFile:NIP_PREFS_PATH] mutableCopy] ?: [NSMutableDictionary new];
    if (value) prefs[key] = value; else [prefs removeObjectForKey:key];
    [prefs writeToFile:NIP_PREFS_PATH atomically:YES];
    notify_post(NIP_NOTIFY_NAME); // tweak 侧 Darwin 通知热加载（CFNotificationCenterGetDarwinNotifyCenter）
}

@end

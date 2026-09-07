// NIPAppListController.m — 常驻 App 选择页
// 枚举已装 App（LSApplicationWorkspace，NSClassFromString 取类避免链接私有框架），
// 每个 App 一个开关：打开=常驻，关闭=不常驻。key = "app.<bundleIdentifier>"。
// 默认值逻辑与 tweak 侧 WIReadPrefs 保持一致：微信/QQ 默认开，其余默认关。
#import "NIPRootListController.h"
#import <UIKit/UIKit.h>
#import <notify.h>
#import <objc/message.h>

#define NIP_PREFS_PATH  @"/var/mobile/Library/Preferences/com.huhansibuxin.notificationislandpersist.plist"
#define NIP_NOTIFY_NAME "com.huhansibuxin.notificationislandpersist.prefschanged"

// LSApplicationProxy / LSApplicationWorkspace 最小声明（运行时 NSClassFromString 取类）
@interface LSAppProxyStub : NSObject
- (NSString *)bundleIdentifier;
- (NSString *)localizedName;
- (NSString *)displayName;
- (NSString *)applicationType;
@end

static NSArray *NIPEnumerateUserApps(void) {
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!wsClass) return nil;
    id ws = ((id (*)(id, SEL))objc_msgSend)(wsClass, @selector(defaultWorkspace));
    if (!ws) return nil;
    NSArray *all = ((NSArray *(*)(id, SEL))objc_msgSend)(ws, @selector(allInstalledApplications));
    if (!all) return nil;

    NSMutableArray *rows = [NSMutableArray new]; // @(bid, name) 用字典数组
    for (id proxy in all) {
        @try {
            NSString *type = [(LSAppProxyStub *)proxy applicationType];
            if (![type isEqualToString:@"User"]) continue; // 只列用户 App
            NSString *bid = [(LSAppProxyStub *)proxy bundleIdentifier];
            if (!bid.length) continue;
            NSString *name = [(LSAppProxyStub *)proxy localizedName] ?: [(LSAppProxyStub *)proxy displayName] ?: bid;
            [rows addObject:@{ @"bid": bid, @"name": name }];
        } @catch (id e) {}
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] compare:(NSString *)b[@"name"] options:NSCaseInsensitiveSearch | NSNumericSearch];
    }];
    return rows;
}

@implementation NIPAppListController

- (NSArray *)specifiers {
    // _specifiers 直接访问会产生链接期硬符号，bundle dynamic_lookup 模式下改走 KVC
    NSMutableArray *s = [self valueForKey:@"_specifiers"];
    if (!s) {
        s = [NSMutableArray new];
        PSSpecifier *g = [PSSpecifier preferenceSpecifierNamed:@"App 开关" target:self set:NULL get:NULL detail:NULL cell:PSGroupCell edit:NULL];
        [g setProperty:@"打开=常驻，关闭=不常驻。微信 / QQ 默认开" forKey:@"footerText"];
        [s addObject:g];

        NSArray *rows = NIPEnumerateUserApps();
        if (!rows.count) {
            PSSpecifier *err = [PSSpecifier preferenceSpecifierNamed:@"枚举已装 App 失败" target:self set:NULL get:NULL detail:NULL cell:PSTitleValueCell edit:NULL];
            [s addObject:err];
        } else {
            for (NSDictionary *row in rows) {
                NSString *key = [@"app." stringByAppendingString:row[@"bid"]];
                PSSpecifier *sp = [PSSpecifier preferenceSpecifierNamed:row[@"name"] target:self
                    set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:)
                    detail:NULL cell:PSSwitchCell edit:NULL];
                [sp setProperty:key forKey:@"key"];
                [s addObject:sp];
            }
        }
        [self setValue:s forKey:@"_specifiers"];
    }
    return [self valueForKey:@"_specifiers"];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NIPApplySandyProfile(); // 沙盒扩展申请（幂等）
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:NIP_PREFS_PATH] ?: @{};
    id v = prefs[key];
    if (v == nil) { // 未开关过的默认值：微信/QQ 常驻，其余不常驻
        return ([key isEqualToString:@"app.com.tencent.xin"] || [key isEqualToString:@"app.com.tencent.mqq"]) ? @YES : @NO;
    }
    return v;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NIPApplySandyProfile(); // 沙盒扩展申请（幂等）
    NSString *key = [specifier propertyForKey:@"key"];
    NSMutableDictionary *prefs = [[NSDictionary dictionaryWithContentsOfFile:NIP_PREFS_PATH] mutableCopy] ?: [NSMutableDictionary new];
    if (value) prefs[key] = value; else [prefs removeObjectForKey:key];
    [prefs writeToFile:NIP_PREFS_PATH atomically:YES];
    notify_post(NIP_NOTIFY_NAME);
}

@end

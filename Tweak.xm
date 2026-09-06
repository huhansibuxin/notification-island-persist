// NotificationIslandPersist v1.2.1
// 所有通知在原生灵动岛显示结束后，续命为常驻小药丸（左 App 图标 + 右未读计数）；点击跳 App；
// 打开对应 App 即下屏（KVO frontmostApplication）。注入目标：com.apple.springboard
//
// ============================ 路线（v1.0.4 实测坐实，勿改）============================
// 直接实例化 SpringBoard 自带的原生原型 activity 元素：
//   SBPrototypeAdvancedActivityElementViewProvider（类级别协议齐全，框架必然认可）
// 实测布局枚举值：pref=2 min=1 max=3；药丸呈现 = setLayoutMode mode=2 reason=1；
//   收起 = mode=0 reason=4；展开卡 = mode=3 reason=3。
// 注册入口 = SBSystemApertureViewController.registerElement:（viewDidLoad 捕获实例）。
//
// ⚠️ v1.2.0 挂死事故（2026-09-06 实测，勿重蹈）：
//   v1.2.0 装载后 SB 启动挂死被 watchdog 杀，无限循环进不去桌面。崩溃报告证明：
//   主线程 62 帧全在系统 shared cache、运行期功能代码（图标/视图/注册）从未执行 →
//   凶手锁定在"加载期差异"。v1.2.1 修复：①%ctor 极简化（KVO 装配挪到 captured+15s）；
//   ②恢复 FBScene hook（删 hook 也是加载期差异）；③注册加 SB-ready 闸门。
//   教训：给 SpringBoard 常驻 tweak 的 %ctor 只做字典初始化，一切系统类查询/装配延后。
//
// v1.2.x 功能差异（相对 v1.1.0，均为运行期行为）：
//   1. 图标：三参 +UIApplication _applicationIconImageForBundleIdentifier:format:scale:
//      （DYN 实证；两参版 responds NO 导致 v1.1.0 ICON FAILED）+ LSApplicationProxy 兜底 + 每App缓存
//   2. 点击跳 App：框架只发 event=0（v1.1.0 日志实测，event=1 从未出现），原生对 0 的默认行为是
//      展开大岛 → 拦截 event=0 直接 launch+invalidate，不 %orig
//   3. 药丸内容：leading/trailing/minimal 三个视图全换自己的紧凑视图（左图标右计数）
//   4. 打开 App 下屏：KVO SBApplicationController.frontmostApplication（事件驱动，禁轮询）
//
// 诊断日志：/var/mobile/Library/Logs/NotifIslandPersist.log
//   SSH 读： ssh root@192.168.3.156 'cat /rootfs/private/var/mobile/Library/Logs/NotifIslandPersist.log'

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>

#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
#pragma clang diagnostic ignored "-Wundeclared-selector"

// ---------- 诊断日志（固定真实路径，不依赖 /var/jb） ----------
static void WILog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    @try {
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSString *path = @"/var/mobile/Library/Logs/NotifIslandPersist.log";
        NSString *dir = [path stringByDeletingLastPathComponent];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (id e) {}
}

// ---------- 全局状态（per-App） ----------
static char kWIOursKey;   // 标记"我们创建的元素" + 存 bundleID

static id WIApertureVC = nil;                                          // SBSystemApertureViewController
static NSMutableDictionary<NSString *, id> *WIElements = nil;          // bid -> element
static NSMutableDictionary<NSString *, id> *WIAssertions = nil;        // bid -> assertion
static NSMutableDictionary<NSString *, NSNumber *> *WICounts = nil;    // bid -> 未读计数
static NSMutableDictionary<NSString *, UIView *> *WIPillViews = nil;   // bid -> 药丸视图
static NSString *const kWIDelayKey = @"NotifIslandPersistDelay";       // 延迟秒数，默认 6.0

static void WIMarkOurs(id el, NSString *bid) {
    objc_setAssociatedObject(el, &kWIOursKey, bid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static NSString *WIBidOf(id el) {
    return objc_getAssociatedObject(el, &kWIOursKey);
}

// ---------- 安全调用小工具 ----------
static id WITrySel(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if ([obj respondsToSelector:s]) {
        @try { return [obj performSelector:s]; } @catch (id e) { return nil; }
    }
    return nil;
}
static NSString *WIStrSel(id obj, NSString *selName) {
    id v = WITrySel(obj, selName);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

static void WIInvalidatePill(NSString *bid); // 前向声明

// ---------- 跳转 App + 清零 ----------
static void WILaunchApp(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return;
    id ctrl = WITrySel(NSClassFromString(@"SBApplicationController"), @"sharedInstance");
    if (!ctrl) { WILog(@"no SBApplicationController"); return; }
    SEL launchSel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if (![ctrl respondsToSelector:launchSel]) { WILog(@"no launchApplicationWithIdentifier:suspended:"); return; }
    @try {
        NSMethodSignature *sig = [ctrl methodSignatureForSelector:launchSel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:ctrl];
        [inv setSelector:launchSel];
        [inv setArgument:&bid atIndex:2];
        BOOL no = NO;
        [inv setArgument:&no atIndex:3];
        [inv invoke];
        WILog(@"launched %@", bid);
    } @catch (id e) { WILog(@"launch exception: %@", e); }
}

// ---------- App 图标获取（v1.2.0：按 DYN 实证路径重写 + 每App缓存，防日志/取图风暴） ----------
static NSMutableDictionary<NSString *, UIImage *> *WIIconCache = nil;
static UIImage *WIIconForBID(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return nil;
    UIImage *cached = WIIconCache[bid];
    if (cached) return cached;

    UIImage *img = nil;
    // 路径1（DYN 实证）：UIApplication +_applicationIconImageForBundleIdentifier:format:scale:
    //   （UIKitCore.h:22262；两参版 v1.1.0 实测 responds NO，故 ICON FAILED）
    Class uc = NSClassFromString(@"UIApplication");
    SEL s1 = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if (uc && [uc respondsToSelector:s1]) {
        @try {
            img = ((id (*)(id, SEL, id, id, id))objc_msgSend)(uc, s1, bid, nil, @2);
            if (![img isKindOfClass:[UIImage class]])
                img = ((id (*)(id, SEL, id, id, id))objc_msgSend)(uc, s1, bid, nil, @3);
        } @catch (id e) { img = nil; }
    }
    // 路径2（DYN 兜底同款）：LSApplicationProxy -> iconDataForVariant: -> imageWithData:
    if (!img) {
        @try {
            id proxy = WITrySel(NSClassFromString(@"LSApplicationProxy"), @"applicationProxyForIdentifier:") ?: WITrySel(NSClassFromString(@"LSApplicationProxy"), @"applicationProxyForBundleIdentifier:");
            if (proxy) {
                NSData *data = WITrySel(proxy, @"iconDataForVariant:") ?: WITrySel(proxy, @"bestIconData");
                if ([data isKindOfClass:[NSData class]]) img = [UIImage imageWithData:data];
            }
        } @catch (id e) {}
    }
    // 路径3：SBIconController.sharedInstance.iconModel -> applicationIconForIdentifier: -> generateIconImage
    if (!img) {
        id ic = WITrySel(NSClassFromString(@"SBIconController"), @"sharedInstance");
        id model = WITrySel(ic, @"iconModel");
        if (model) {
            SEL s2 = NSSelectorFromString(@"applicationIconForIdentifier:");
            if ([model respondsToSelector:s2]) {
                @try {
                    id appIcon = ((id (*)(id, SEL, id))objc_msgSend)(model, s2, bid);
                    img = WITrySel(appIcon, @"generateIconImage:") ?: WITrySel(appIcon, @"iconImage");
                } @catch (id e) {}
            }
        }
    }
    if ([img isKindOfClass:[UIImage class]]) {
        WIIconCache[bid] = img;
        WILog(@"ICON ok bid=%@ via cache-miss path", bid);
        return img;
    }
    // 只在首次失败打日志（防刷屏），成功后不再进这里
    static NSMutableSet *WIFailedBIDs = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ WIFailedBIDs = [NSMutableSet set]; });
    if (![WIFailedBIDs containsObject:bid]) {
        [WIFailedBIDs addObject:bid];
        WILog(@"ICON FAILED all paths bid=%@", bid);
    }
    return nil;
}

// ---------- 药丸视图（图标 + 计数；点击由框架 handleElementViewEvent 承接，勿加手势） ----------
static char kWILeadingKey;  // 元素 -> leading（图标）视图
static char kWITrailingKey; // 元素 -> trailing（计数）视图

// leading：来源 App 图标（32x32，无内容时蓝点占位）
static UIView *WIBuildIconView(NSString *bid) {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 32, 32)];
    container.backgroundColor = [UIColor clearColor];
    container.clipsToBounds = YES;
    UIImage *icon = WIIconForBID(bid);
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(4, 4, 24, 24)];
        iv.image = icon;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.layer.cornerRadius = 5.5;
        iv.clipsToBounds = YES;
        [container addSubview:iv];
    } else {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(11, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        [container addSubview:dot];
    }
    return container;
}

// trailing：未读计数（等宽数字，紧凑自适应）
static UIView *WIBuildCountView(NSString *bid) {
    NSInteger count = [WICounts[bid] integerValue];
    if (count < 1) count = 1;
    NSString *text = ([bid isEqualToString:@"unknown"]) ? @"●" : [NSString stringWithFormat:@"%ld", (long)count];
    CGFloat w = 20.0 + ([text length] > 2 ? 12.0 : 0.0);

    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, 32)];
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold];
    lb.text = text;
    lb.tag = 99;
    lb.textAlignment = NSTextAlignmentLeft;
    return lb;
}

// minimal：图标+计数一体（药丸主体）
static UIView *WIBuildPillView(NSString *bid) {
    NSInteger count = [WICounts[bid] integerValue];
    if (count < 1) count = 1;
    NSString *text = ([bid isEqualToString:@"unknown"]) ? @"●" : [NSString stringWithFormat:@"%ld", (long)count];
    CGFloat w = 60.0 + ([text length] > 2 ? 12.0 : 0.0);

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 32)];
    container.backgroundColor = [UIColor blackColor];
    container.layer.cornerRadius = 16;
    container.clipsToBounds = YES;
    container.userInteractionEnabled = YES;

    CGFloat x = 8;
    UIImage *icon = WIIconForBID(bid);
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(x, 6, 20, 20)];
        iv.image = icon;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.layer.cornerRadius = 5;
        iv.clipsToBounds = YES;
        iv.tag = 101;
        [container addSubview:iv];
    } else {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(x, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        dot.clipsToBounds = YES;
        dot.tag = 101;
        [container addSubview:dot];
    }
    x += 26;

    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(x, 0, w - x - 8, 32)];
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold];
    lb.text = text;
    lb.tag = 99;
    [container addSubview:lb];

    return container;
}

static void WIUpdatePill(NSString *bid) {
    UIView *v = WIPillViews[bid];
    if (!v) return;
    UILabel *lb = (UILabel *)[v viewWithTag:99];
    if (lb) lb.text = [NSString stringWithFormat:@"%ld", (long)[WICounts[bid] integerValue]];
}

// ---------- 前台 App 监听（v1.2.1：KVO 装配延迟到 SB 完全启动后；v1.2.0 在 %ctor 里装配
//             是 SB 启动挂死 watchdog 循环的加载期差异之一，已挪出 %ctor） ----------
static BOOL WIKVOArmed = NO;

@interface WIFrontAppWatcher : NSObject
@end
@implementation WIFrontAppWatcher
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)obj
                        change:(NSDictionary *)change context:(void *)ctx {
    id front = change[NSKeyValueChangeNewKey];
    if (![front isKindOfClass:[NSObject class]] || front == [NSNull null]) return;
    NSString *bid = WIStrSel(front, @"bundleIdentifier");
    if (![bid length]) return;
    WILog(@"FRONT changed bid=%@", bid);
    dispatch_async(dispatch_get_main_queue(), ^{ WIInvalidatePill(bid); });
}
@end
static WIFrontAppWatcher *WIFrontWatcher = nil;

static void WIArmFrontAppKVO(void) {
    if (WIKVOArmed) return;
    WIKVOArmed = YES;
    if (!WIFrontWatcher) WIFrontWatcher = [[WIFrontAppWatcher alloc] init];
    id ctrl = WITrySel(NSClassFromString(@"SBApplicationController"), @"sharedInstance");
    if (!ctrl) { WILog(@"KVO: no SBApplicationController"); WIKVOArmed = NO; return; }
    @try {
        [ctrl addObserver:WIFrontWatcher forKeyPath:@"frontmostApplication"
                  options:NSKeyValueObservingOptionNew context:NULL];
        WILog(@"KVO armed on frontmostApplication");
    } @catch (id e) { WILog(@"KVO arm exception: %@", e); WIKVOArmed = NO; }
}

// ---------- aperture controller ----------
static NSString *WIFrontmostBundleID(void) {
    id ctrl = WITrySel(NSClassFromString(@"SBApplicationController"), @"sharedInstance");
    id front = WITrySel(ctrl, @"frontmostApplication");
    return front ? WIStrSel(front, @"bundleIdentifier") : nil;
}

// ---------- 注册 / 更新 / 下屏 ----------
static void WIRegisterPill(NSString *bid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (!WIApertureVC) { WILog(@"WIRegister: no aperture VC, abort"); return; }
            if (WIAssertions[bid]) { WIUpdatePill(bid); return; } // 已有

            NSString *front = WIFrontmostBundleID();
            if (front && [front isEqualToString:bid]) {
                WILog(@"%@ is frontmost, skip pill", bid);
                return;
            }

            Class cls = NSClassFromString(@"SBPrototypeAdvancedActivityElementViewProvider");
            if (!cls) { WILog(@"native element class NOT found"); return; }
            id el = [[cls alloc] init];
            WIMarkOurs(el, bid);

            SEL regSel = NSSelectorFromString(@"registerElement:");
            if (![WIApertureVC respondsToSelector:regSel]) {
                WILog(@"controller does not respond to registerElement:");
                return;
            }
            id assertion = nil;
            @try { assertion = [WIApertureVC performSelector:regSel withObject:el]; }
            @catch (id e) { WILog(@"registerElement exception: %@", e); }

            if (assertion) {
                WIElements[bid] = el;
                WIAssertions[bid] = assertion;
                // 视图不在此预建：由 minimalView hook 统一创建并存 WIPillViews[bid]
                WILog(@"REGISTERED pill bid=%@ count=%@ assertionClass=%@",
                      bid, WICounts[bid], NSStringFromClass([assertion class]));
            } else {
                WILog(@"registerElement returned nil for bid=%@", bid);
            }
        } @catch (id e) { WILog(@"WIRegister exception: %@", e); }
    });
}

static void WIInvalidatePill(NSString *bid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id assertion = WIAssertions[bid];
        if (!assertion) return;
        SEL invSel = NSSelectorFromString(@"invalidateWithReason:layoutModeChangeReason:");
        if ([assertion respondsToSelector:invSel]) {
            @try {
                NSInteger changeReason = 0;
                ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(assertion, invSel, @"user opened app", changeReason);
            } @catch (id e) { WILog(@"invalidate exception: %@", e); }
        }
        [WIAssertions removeObjectForKey:bid];
        [WIElements removeObjectForKey:bid];
        [WIPillViews removeObjectForKey:bid];
        [WICounts removeObjectForKey:bid];
        WILog(@"INVALIDATED pill bid=%@", bid);
    });
}

// ---------- 从通知请求取信息 ----------
static NSString *WIBundleIDOfRequest(id request) {
    if (!request) return nil;
    // iOS16 上 NCNotificationRequest 没有 bundleIdentifier 方法；真实来源是 sectionIdentifier
    NSString *r = WIStrSel(request, @"sectionIdentifier");
    if ([r length]) return r;
    r = WIStrSel(request, @"bundleIdentifier");
    if ([r length]) return r;
    id content = WITrySel(request, @"content");
    if (content) {
        r = WIStrSel(content, @"bundleIdentifier");
        if ([r length]) return r;
    }
    return nil;
}

// =====================================================================
// Hook 原生原型 activity 元素类（v1.0.4 实测命中路径）
// =====================================================================
%hook SBPrototypeAdvancedActivityElementViewProvider

// 框架下发呈现模式：mode=2 药丸显示（v1.0.4 实测）
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    NSString *bid = WIBidOf(self);
    if (bid) WILog(@"NATIVE-EL setLayoutMode mode=%lld reason=%lld bid=%@", mode, reason, bid);
}

// 药丸（最小态）视图：图标 + 计数（直接返回自己的紧凑视图，v1.1.0 实测药丸由 leading+trailing 拼成）
- (id)minimalView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;

    UIView *v = WIPillViews[bid];
    if (!v) {
        v = WIBuildPillView(bid);
        WIPillViews[bid] = v;
    }
    WILog(@"NATIVE-EL minimalView provided bid=%@", bid);
    return v;
}

// 药丸左段：来源 App 图标（v1.2.0：直接返回自己视图，替换原生 star）
- (id)leadingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    UIView *v = objc_getAssociatedObject(self, &kWILeadingKey);
    if (!v) {
        v = WIBuildIconView(bid);
        objc_setAssociatedObject(self, &kWILeadingKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return v;
}

// 药丸右段：未读计数（v1.2.0：直接返回自己视图，替换原生 "Star Demo" 文字）
- (id)trailingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    UILabel *lb = objc_getAssociatedObject(self, &kWITrailingKey);
    if (!lb) {
        lb = (UILabel *)WIBuildCountView(bid);
        objc_setAssociatedObject(self, &kWITrailingKey, lb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    lb.text = ([bid isEqualToString:@"unknown"]) ? @"●" :
              [NSString stringWithFormat:@"%ld", (long)MAX(1, (long)[WICounts[bid] integerValue])];
    return lb;
}

// 唯一标识
- (id)elementIdentifier {
    NSString *bid = WIBidOf(self);
    if (bid) return [NSString stringWithFormat:@"com.notifisland.persist.%@", bid];
    return %orig;
}

// 锁屏也显示（常驻）
- (BOOL)_canShowWhileLocked {
    if (WIBidOf(self)) return YES;
    return %orig;
}

// 点击事件（v1.1.0 日志实测：框架只发 event=0，原生原型对 0 的默认行为是展开大岛）
// v1.2.0：拦截 event=0 → 跳 App + 下屏，return YES 不走 %orig（阻止展开）
- (BOOL)handleElementViewEvent:(long long)event {
    NSString *bid = WIBidOf(self);
    if (bid) {
        WILog(@"NATIVE-EL handleElementViewEvent=%lld bid=%@", event, bid);
        dispatch_async(dispatch_get_main_queue(), ^{
            WILaunchApp(bid);
            WIInvalidatePill(bid);
        });
        return YES;
    }
    return %orig(event);
}

// ---------- 抗抑制三件套（%new，抖音隐藏状态栏场景的关键） ----------
// 抖音隐藏状态栏 → 系统 chrome suppression → 元素被压。给元素类补上"忽略系统 chrome 抑制"，
// 框架的 _shouldSuppressElement:allowsSuppressionForSystemChromeSuppression: 会据此放行。
%new
- (BOOL)shouldIgnoreSystemChromeSuppression {
    return [WIBidOf(self) length] > 0;
}
%new
- (BOOL)shouldSuppressElementWhileOnCoversheet {
    return NO;
}
%new
- (BOOL)shouldSuppressElementWhilePresentingAppWithBundleId:(id)bid {
    return NO; // 任何 App 前台都不抑制我们的常驻药丸
}

%end

// ---------- Hook 通知到达（只读，不改原生显示） ----------
%hook SBNotificationBannerDestination

- (void)postNotificationRequest:(id)request {
    %orig;
    @try {
        NSString *bid = WIBundleIDOfRequest(request);
        if (!bid) bid = @"unknown"; // 所有通知都接管
        // 计数 +1（每 App 独立）
        NSInteger c = [WICounts[bid] integerValue] + 1;
        WICounts[bid] = @(c);
        WILog(@"NOTIF arrived bid=%@ count=%ld", bid, (long)c);

        if (WIAssertions[bid]) {
            dispatch_async(dispatch_get_main_queue(), ^{ WIUpdatePill(bid); });
            return;
        }

        // 关键时序：延迟等原生 alert 岛收起后再常驻（默认 6s）+ 等 SB 完全启动（v1.2.1 闸门）
        NSNumber *d = [[NSUserDefaults standardUserDefaults] objectForKey:kWIDelayKey];
        NSTimeInterval delay = d ? [d doubleValue] : 6.0;
        if (delay < 1.0) delay = 1.0;

        NSString *b = bid;
        __block int retries = 0;
        __block void (^wiTryRegister)(void) = nil;
        wiTryRegister = ^{
            if (WISBReady) {
                WIRegisterPill(b);
            } else if (retries++ < 12) {
                // SB 未就绪：再等 5s 重试（防启动早期注册干扰，watchdog 挂死防御）
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), wiTryRegister);
            } else {
                WILog(@"SB never became ready, drop pill bid=%@", b);
            }
        };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), wiTryRegister);
    } @catch (id e) {
        WILog(@"postNotificationRequest exception: %@", e);
    }
}

%end

// ---------- 捕获 SBSystemApertureViewController ----------
static BOOL WISBReady = NO; // SB 启动稳定闸门：captured 后 15s 置位，注册任务须等它

%hook SBSystemApertureViewController

- (void)viewDidLoad {
    %orig;
    WIApertureVC = self;
    WILog(@"captured SBSystemApertureViewController (class=%@)", NSStringFromClass([(id)self class]));
    // v1.2.1：SB 完全启动后才装配 KVO / 放行注册（v1.2.0 在 %ctor 极早期装配实测引发启动挂死）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WISBReady = YES;
        WILog(@"SB ready gate OPEN");
        WIArmFrontAppKVO();
    });
}

%end

// ---------- FBScene 激活（v1.2.1 恢复：v1.2.0 删除此 hook 属加载期差异，实测疑似引发
//             SB 启动挂死 watchdog 循环；命中与否不影响安全，命中即下屏） ----------
%hook FBScene

- (id)activateWithTransitionContext:(id)context {
    id ret = %orig;
    @try {
        NSString *bid = nil;
        id sceneID = WITrySel(self, @"sceneID");
        bid = WIStrSel(sceneID, @"bundleIdentifier");
        if (!bid.length) bid = WIStrSel(self, @"sb_bundleIdentifierWithFallback");
        if (!bid.length) {
            id ci = WITrySel(self, @"clientIdentity");
            bid = WIStrSel(ci, @"bundleIdentifier");
        }
        WILog(@"SCENE activated bid=%@", bid);
        if (bid.length) WIInvalidatePill(bid);
    } @catch (id e) { WILog(@"FBScene activate exception: %@", e); }
    return ret;
}

%end

%ctor {
    // v1.2.1：极简 %ctor——只初始化字典（v1.2.0 在此装配 KVO/创建 watcher 实测疑似挂死 SB）
    WIElements   = [NSMutableDictionary dictionary];
    WIAssertions = [NSMutableDictionary dictionary];
    WICounts     = [NSMutableDictionary dictionary];
    WIPillViews  = [NSMutableDictionary dictionary];
    WIIconCache  = [NSMutableDictionary dictionary];
    WILog(@"=== NotificationIslandPersist v1.2.1 loaded, springboard pid=%d ===", getpid());
}

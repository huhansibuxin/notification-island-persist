// NotificationIslandPersist v1.1.0
// 所有通知在原生灵动岛显示结束后，续命为常驻小药丸（App 图标 + 未读计数）；打开对应 App 即下屏。
// 注入目标：com.apple.springboard
//
// ============================ 路线（v1.0.4 实测坐实，勿改）============================
// 直接实例化 SpringBoard 自带的原生原型 activity 元素：
//   SBPrototypeAdvancedActivityElementViewProvider（类级别协议齐全，框架必然认可）
// v1.0.4 实测布局枚举值：pref=2 min=1 max=3；药丸呈现 = setLayoutMode mode=2 reason=1；
//   收起 = mode=0 reason=4；展开卡 = mode=3 reason=3。
// 注册入口 = SBSystemApertureViewController.registerElement:（viewDidLoad 捕获实例）。
//
// v1.1.0 变更：
//   1. 内容改为 App 图标 + 未读计数（按 App 各一个药丸，不再显示完整消息文本）
//   2. 抗抑制：%new 给元素类加 shouldIgnoreSystemChromeSuppression 等（抖音隐藏状态栏场景）
//   3. 打开 App 下屏：改 hook FBScene activateWithTransitionContext:（SBWorkspace 两个 hook
//      在 v1.0.4 日志中证明从未命中，已删）
//   4. 点击跳转：tap 时自己调 SBApplicationController launch（原生原型的 _activateApplication
//      是给 demo 配置的，实测跳不动）
//   5. 删冗余：fallback 自写元素类、Basic 类 hook、DUMP 诊断（v1.0.4 日志证明全部未命中）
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
static char kWIPillKey;   // 元素 -> 我们造的药丸视图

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

// ---------- App 图标获取（多路径，失败返回 nil 用占位） ----------
static UIImage *WIIconForBID(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return nil;
    // 路径1：UIApplication 私有类方法（UIKitCore.h:22261 确认存在）
    Class uc = NSClassFromString(@"UIApplication");
    SEL s1 = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:");
    if (uc && [uc respondsToSelector:s1]) {
        @try {
            id img = ((id (*)(id, SEL, id, id))objc_msgSend)(uc, s1, bid, nil);
            if ([img isKindOfClass:[UIImage class]]) {
                WILog(@"ICON via UIApplication path ok bid=%@", bid);
                return img;
            }
        } @catch (id e) {}
    }
    // 路径2：SBIconController → iconModel → applicationIconForIdentifier: → iconImage
    id ic = WITrySel(NSClassFromString(@"SBIconController"), @"sharedInstance");
    id model = WITrySel(ic, @"iconModel");
    if (model) {
        SEL s2 = NSSelectorFromString(@"applicationIconForIdentifier:");
        if ([model respondsToSelector:s2]) {
            @try {
                id appIcon = ((id (*)(id, SEL, id))objc_msgSend)(model, s2, bid);
                id img = WITrySel(appIcon, @"iconImage");
                if ([img isKindOfClass:[UIImage class]]) {
                    WILog(@"ICON via SBIconModel path ok bid=%@", bid);
                    return img;
                }
            } @catch (id e) {}
        }
    }
    WILog(@"ICON FAILED all paths bid=%@", bid);
    return nil;
}

// 点击手势入口（视图反查 bid → 跳 App + 下屏清零）
// @interface 须在 WIBuildPillView 之前声明（其内部要引用 [WIPillTapHandler shared]）
@interface WIPillTapHandler : NSObject
+ (instancetype)shared;
- (void)handleTap:(UIGestureRecognizer *)gr;
@end

// ---------- 药丸视图（图标 + 计数） ----------
static UIView *WIBuildPillView(NSString *bid) {
    NSInteger count = [WICounts[bid] integerValue];
    if (count < 1) count = 1;
    NSString *unknown = ([bid isEqualToString:@"unknown"]) ? @"●" :
                        [NSString stringWithFormat:@"%ld", (long)count];
    CGFloat w = 64.0 + ([unknown length] > 2 ? 10.0 : 0.0);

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
    x += 24;

    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(x, 0, w - x - 8, 32)];
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold];
    lb.text = unknown;
    lb.tag = 99;
    [container addSubview:lb];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[WIPillTapHandler shared]
                                                                          action:@selector(handleTap:)];
    [container addGestureRecognizer:tap];

    return container;
}

static void WIUpdatePill(NSString *bid) {
    UIView *v = WIPillViews[bid];
    if (!v) return;
    UILabel *lb = (UILabel *)[v viewWithTag:99];
    if (lb) lb.text = [NSString stringWithFormat:@"%ld", (long)[WICounts[bid] integerValue]];
}

@implementation WIPillTapHandler
+ (instancetype)shared {
    static WIPillTapHandler *h = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [[WIPillTapHandler alloc] init]; });
    return h;
}
- (void)handleTap:(UIGestureRecognizer *)gr {
    NSString *bid = nil;
    for (NSString *k in WIPillViews) {
        if (WIPillViews[k] == gr.view) { bid = k; break; }
    }
    WILog(@"tap on pill bid=%@", bid);
    if (!bid) return;
    WILaunchApp(bid);
    WIInvalidatePill(bid); // 点开了就下屏清零
}
@end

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

// 药丸（最小态）视图：图标 + 计数
// 视图统一存 WIPillViews[bid]（与 WIUpdatePill/handleTap 同一真源，避免更新到未显示的副本）
- (id)minimalView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;

    UIView *v = WIPillViews[bid];
    if (!v) {
        v = WIBuildPillView(bid);
        WIPillViews[bid] = v;
    }
    objc_setAssociatedObject(self, &kWIPillKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WILog(@"NATIVE-EL minimalView provided bid=%@", bid);
    return v;
}

// 展开态左右段（mode=3）：leading = 图标，trailing = "N 条新消息"
- (id)leadingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    id origView = %orig;
    if ([origView isKindOfClass:[UIView class]] && ((UIView *)origView).subviews.count == 0) {
        UIImage *icon = WIIconForBID(bid);
        if (icon) {
            UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(2, 2, 24, 24)];
            iv.image = icon;
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.layer.cornerRadius = 6;
            iv.clipsToBounds = YES;
            [(UIView *)origView addSubview:iv];
        }
    }
    return origView;
}

- (id)trailingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    id origView = %orig;
    if ([origView isKindOfClass:[UIView class]]) {
        UIView *ov = (UIView *)origView;
        UILabel *lb = (UILabel *)[ov viewWithTag:99];
        if (!lb) {
            lb = [[UILabel alloc] initWithFrame:ov.bounds];
            lb.textColor = [UIColor whiteColor];
            lb.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            lb.tag = 99;
            [ov addSubview:lb];
        }
        lb.text = [NSString stringWithFormat:@"%ld 条新消息", (long)[WICounts[bid] integerValue]];
    }
    return origView;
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

// 点击事件：tap 跳 App（自己 launch，不依赖原型 demo 的 _activateApplication）
- (BOOL)handleElementViewEvent:(long long)event {
    NSString *bid = WIBidOf(self);
    if (bid) {
        WILog(@"NATIVE-EL handleElementViewEvent=%lld bid=%@", event, bid);
        if (event == 1) { // tap（实测 event=0 是 touch-down/展开）
            dispatch_async(dispatch_get_main_queue(), ^{
                WILaunchApp(bid);
                WIInvalidatePill(bid);
            });
            return YES;
        }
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

        // 关键时序：延迟等原生 alert 岛收起后再常驻（默认 6s）
        NSNumber *d = [[NSUserDefaults standardUserDefaults] objectForKey:kWIDelayKey];
        NSTimeInterval delay = d ? [d doubleValue] : 6.0;
        if (delay < 1.0) delay = 1.0;

        NSString *b = bid;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            WIRegisterPill(b);
        });
    } @catch (id e) {
        WILog(@"postNotificationRequest exception: %@", e);
    }
}

%end

// ---------- 捕获 SBSystemApertureViewController ----------
%hook SBSystemApertureViewController

- (void)viewDidLoad {
    %orig;
    WIApertureVC = self;
    WILog(@"captured SBSystemApertureViewController (class=%@)", NSStringFromClass([(id)self class]));
}

%end

// ---------- 打开 App 即下屏（v1.1.0：FBScene activate，替换未命中的 SBWorkspace hook） ----------
%hook FBScene

- (id)activateWithTransitionContext:(id)context {
    id ret = %orig;
    @try {
        // FBScene → sceneID(FBSceneIdentity).bundleIdentifier → sb_bundleIdentifierWithFallback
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
    WIElements   = [NSMutableDictionary dictionary];
    WIAssertions = [NSMutableDictionary dictionary];
    WICounts     = [NSMutableDictionary dictionary];
    WIPillViews  = [NSMutableDictionary dictionary];
    WILog(@"=== NotificationIslandPersist v1.1.0 loaded, springboard pid=%d ===", getpid());
}

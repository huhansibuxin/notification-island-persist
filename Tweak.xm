// NotificationIslandPersist
// 所有通知在原生灵动岛显示结束后，续命为常驻小药丸；打开对应 App 即下屏。
// 注入目标：com.apple.springboard
// 原理：Hook SBNotificationBannerDestination 的通知到达入口（只读不改原生显示），
//       延迟若干秒等原生 alert 岛收起后，用 SAElementRegistering 注册一个
//       SAActivityBehavior 的常驻 element（持有 SAUIElementAssertion = 常驻，
//       invalidateWithReason:layoutModeChangeReason: = 下屏）。
//
// 诊断日志：/var/mobile/Library/Logs/NotifIslandPersist.log （SSH 可读，用于坐实两个小点）

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>

#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
#pragma clang diagnostic ignored "-Wundeclared-selector"

// ---------- 诊断日志（写固定真实路径，不依赖 /var/jb） ----------
static NSString *WILogPath(void) {
    // SpringBoard 以 mobile 用户运行，/var/mobile 在 rootless/roothide 下为真实可写路径
    NSString *p = @"/var/mobile/Library/Logs/NotifIslandPersist.log";
    return p;
}

static void WILog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    @try {
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSString *path = WILogPath();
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

// ---------- 全局状态 ----------
static NSMutableDictionary<NSString *, id> *WIAssertions = nil;   // bundleID -> SAUIElementAssertion
static NSMutableDictionary<NSString *, id> *WIElements   = nil;   // bundleID -> 我们的 element 实例
static NSMutableDictionary<NSString *, NSDate *> *WILastSeen = nil; // bundleID -> 上次通知时间（去重用）
static dispatch_queue_t WILockQueue = NULL;
static id WIApertureVC = nil; // 捕获的 SBSystemApertureViewController 实例（DYN 验证过的注册入口）

// 从"能跑的原生通知上岛元素"身上抓真实布局模式取值（SAUILayoutMode 枚举不在 class-dump 里）
// -1 = 还没抓到；抓到后我们的元素直接沿用，避免猜枚举值
static long long gNativePrefMode = -1;
static long long gNativeMinMode  = -1;
static long long gNativeMaxMode  = -1;

static NSString *const kWIDelayKey = @"NotifIslandPersistDelay"; // 延迟秒数，默认 6.0

// ---------- 常驻药丸 element ----------
@interface WIPersistentIslandElement : NSObject
{
    // 需要同时手写 getter+setter 的状态一律显式声明 ivar，
    // 否则编译器不自动合成（v1.0.0 已踩过 _elementIdentifier 的坑）
    long long _layoutMode;
    long long _minimumSupportedLayoutMode;
    long long _maximumSupportedLayoutMode;
    BOOL _suppressed;
    BOOL _valid;
    id _layoutHost;
    id _scene;                      // DYN 实证：元素需绑定 scene
    unsigned long long _layoutAxis; // DYN 实证：layoutAxis
}
@property (nonatomic, copy) NSString *elementIdentifier;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign) long long preferredLayoutMode;
@property (nonatomic, weak) id elementHost;
@property (nonatomic, copy) NSString *titleText;
@property (nonatomic, copy) NSString *subText;
@property (nonatomic, strong) UIView *minimalView;
@property (nonatomic, strong) UIView *leadingView;
@property (nonatomic, strong) UIView *trailingView;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UILabel *trailingLabel;
@property (nonatomic, strong) NSUUID *uniqueElementIdentifier;
- (void)_tap;
- (NSString *)_displayText;
@end

@implementation WIPersistentIslandElement

- (instancetype)init {
    self = [super init];
    if (self) {
        _preferredLayoutMode = 0;               // 0 = minimal（小药丸）
        _layoutMode = 0;
        _minimumSupportedLayoutMode = 0;
        _maximumSupportedLayoutMode = 2;        // 允许框架按需选模式（0..2），日志会打印实际下发的
        _uniqueElementIdentifier = [NSUUID UUID];
        _valid = YES;
        _suppressed = NO;
    }
    return self;
}

// 让运行时认为我们遵循 System Aperture 相关协议（系统据此决定调用哪些方法）
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    NSString *n = NSStringFromProtocol(protocol);
    // 与原生 SBNoticePresentableElement / SBPrototypeBasicActivityElementViewProvider 对齐
    NSArray *names = @[@"SAElement", @"SAElementIdentifying", @"SAElementViewProviding",
                       @"SAActivityBehavior", @"SAUIElementViewProviding", @"SAUILayoutSpecifying",
                       @"SAElementHosting", @"SAUILayoutHosting",
                       @"SBSystemApertureContextProviding", @"SBSystemApertureSuppressible"];
    for (NSString *p in names) {
        if ([n isEqualToString:p]) return YES;
    }
    return [super conformsToProtocol:protocol];
}

// 未显式实现的方法统一兜底，避免 unrecognized selector 崩溃
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (sig) return sig;
    // 返回一个安全的 (id) 返回 / 无参数 签名兜底
    return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    // 追踪：把框架查询到、但我们没实现的方法打进日志（每种只打一次，防止刷屏）
    // 下一轮据此把真正需要的方法补上，不再靠猜
    static NSMutableSet *traced = nil;
    if (!traced) traced = [NSMutableSet set];
    NSString *selName = NSStringFromSelector([invocation selector]);
    if (selName && ![traced containsObject:selName]) {
        [traced addObject:selName];
        WILog(@"TRACE unknown selector on element: %@ (retType=%s)",
              selName, [[invocation methodSignature] methodReturnType]);
    }
    // 对未知 SA 协议方法返回 nil/0，不崩溃
    const char *ret = [[invocation methodSignature] methodReturnType];
    if (ret[0] == 'Q' || ret[0] == 'q' || ret[0] == 'i' || ret[0] == 'I') {
        long long v = 0; [invocation setReturnValue:&v];
    } else if (ret[0] == 'B') {
        BOOL b = NO; [invocation setReturnValue:&b];
    } else if (ret[0] == '@' || ret[0] == '#') {
        id n = nil; [invocation setReturnValue:&n];
    }
}

// ---- 协议必实现方法 ----
// 注意：elementIdentifier / elementHost 不手写存取器，交给属性自动合成 ivar，
// 否则同时实现 getter+setter 时编译器不合成 _elementIdentifier/_elementHost 导致编译失败

// 布局模式：优先沿用"原生通知上岛元素 SBNoticePresentableElement"的实测取值。
// SAUILayoutMode 枚举不在 class-dump 里，只能运行时抓；药丸态 = 原生元素支持的最小模式。
- (long long)preferredLayoutMode {
    return (gNativeMinMode >= 0) ? gNativeMinMode : _preferredLayoutMode;
}
- (long long)layoutMode { return _layoutMode; }
- (long long)minimumSupportedLayoutMode {
    return (gNativeMinMode >= 0) ? gNativeMinMode : _minimumSupportedLayoutMode;
}
- (long long)maximumSupportedLayoutMode {
    return (gNativeMaxMode >= 0) ? gNativeMaxMode : _maximumSupportedLayoutMode;
}

// 框架下发实际布局模式时打日志（v1.0.2 从没被调用 → 元素卡在未呈现状态）
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    WILog(@"TRACE setLayoutMode: mode=%lld reason=%lld", mode, reason);
    _layoutMode = mode;
}
- (id)layoutHost { return _layoutHost; }
- (void)setLayoutHost:(id)host {
    _layoutHost = host;
    WILog(@"TRACE setLayoutHost: %@", host ? NSStringFromClass([host class]) : @"nil");
}

// ---- DYN 实证：元素需绑定 scene / layoutAxis ----
- (id)scene { return _scene; }
- (void)setScene:(id)s {
    _scene = s;
    WILog(@"TRACE setScene: %@", s ? NSStringFromClass([s class]) : @"nil");
}
- (unsigned long long)layoutAxis { return _layoutAxis; }
- (void)setLayoutAxis:(unsigned long long)a { _layoutAxis = a; }

// ---- 布局偏好失效通知（DYN 实测符号）----
- (void)preferredLayoutModeDidInvalidateForLayoutSpecifier:(id)specifier {
    WILog(@"TRACE preferredLayoutModeDidInvalidateForLayoutSpecifier:");
}
- (void)preferredEdgeOutsetsDidInvalidateForLayoutSpecifier:(id)specifier {
    WILog(@"TRACE preferredEdgeOutsetsDidInvalidateForLayoutSpecifier:");
}

// ---- 尺寸协商：返回真实尺寸，避免框架量到 0×0 导致药丸不可见 ----
// 注意：结构体返回值绝不能靠 forwardInvocation 兜底（会拿到未初始化的垃圾值）
- (CGSize)sizeThatFitsSize:(CGSize)size forProvidedView:(UIView *)view inLayoutMode:(long long)mode {
    WILog(@"TRACE sizeThatFitsSize:forProvidedView:inLayoutMode:%lld", mode);
    CGSize s = view ? view.bounds.size : CGSizeZero;
    if (s.width <= 0.0) s.width = 120.0;
    if (s.height <= 0.0) s.height = 36.0;
    return s;
}

- (NSDirectionalEdgeInsets)preferredEdgeOutsetsForLayoutMode:(long long)mode
                                            suggestedOutsets:(NSDirectionalEdgeInsets)suggested
                                              maximumOutsets:(NSDirectionalEdgeInsets)maximum {
    return suggested;
}

- (void)layoutHostContainerViewDidLayoutSubviews:(id)containerView {
    WILog(@"TRACE layoutHostContainerViewDidLayoutSubviews:");
}
- (void)layoutHostContainerViewWillLayoutSubviews:(id)containerView {
    WILog(@"TRACE layoutHostContainerViewWillLayoutSubviews:");
}

// ⭐ 关键（原生 SBNoticePresentableElement / CallAssist 实证）：
// 框架向 element 索要 viewProvider，再从 viewProvider 取视图。
// 我们的 element 与 viewProvider 是同一个对象，所以两者都返回 self。
// 缺了 viewProvider，注册能成功但永远拿不到视图 → 屏幕上什么都不显示（v1.0.1 的症状）。
- (id)element { return self; }
- (id)viewProvider { return self; }

- (BOOL)hasActivityBehavior { return YES; }                 // 常驻关键：activity 不会自动 dismiss
- (BOOL)hasAlertBehavior { return NO; }
- (BOOL)isMinimalPresentationPossible { return YES; }       // 允许以小药丸态常驻
- (BOOL)isValid { return _valid; }
- (BOOL)isSuppressed { return _suppressed; }
- (void)setSuppressed:(BOOL)s { _suppressed = s; }

- (BOOL)preventsAutomaticDismissal { return YES; }          // 防止被自动收起（常驻）
- (BOOL)preventsInteractiveDismissal { return NO; }
- (BOOL)preventsSwipeToHide { return YES; }

- (NSString *)clientIdentifier { return _bundleIdentifier ?: @"com.notifisland.persist"; }
- (NSUUID *)uniqueElementIdentifier { return _uniqueElementIdentifier; }
- (UIColor *)keyColor { return [UIColor whiteColor]; }
- (BOOL)_canShowWhileLocked { return YES; }

// 不抑制：锁屏 / 前台都不藏，保证常驻可见
- (BOOL)shouldSuppressElementWhileOnCoversheet { return NO; }
- (BOOL)shouldSuppressElementWhilePresentingAppWithBundleId:(id)bid { return NO; }
- (BOOL)shouldIgnoreSystemChromeSuppression { return YES; }

- (BOOL)handleElementViewEvent:(long long)event { return YES; }
- (BOOL)acceptsFullScreenTransitionFromSceneWithIdentifier:(id)sid ofBundleId:(id)bid { return YES; }

- (NSString *)_displayText {
    NSString *t = _titleText ?: @"通知";
    NSString *s = _subText ?: @"";
    if ([s length]) return [NSString stringWithFormat:@"%@  %@", t, s];
    return t;
}

- (UIView *)minimalView {
    if (_minimalView) return _minimalView;

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 36)];
    container.backgroundColor = [UIColor blackColor];
    container.userInteractionEnabled = YES;
    container.clipsToBounds = YES;

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(8, 12, 12, 12)];
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 6;
    dot.clipsToBounds = YES;
    [container addSubview:dot];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(26, 0, 148, 36)];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.text = [self _displayText];
    [container addSubview:label];
    _label = label;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_tap)];
    [container addGestureRecognizer:tap];

    _minimalView = container;
    WILog(@"TRACE minimalView created");
    return _minimalView;
}

// 药丸的左右两段（原生元素与 CallAssist 都提供，框架按布局模式取用）
- (UIView *)leadingView {
    if (_leadingView) return _leadingView;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 36)];
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(10, 10, 16, 16)];
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 8;
    dot.clipsToBounds = YES;
    [v addSubview:dot];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_tap)];
    [v addGestureRecognizer:tap];
    _leadingView = v;
    WILog(@"TRACE leadingView created");
    return _leadingView;
}

- (UIView *)trailingView {
    if (_trailingView) return _trailingView;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 150, 36)];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 150, 36)];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.text = [self _displayText];
    [v addSubview:label];
    _trailingLabel = label;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_tap)];
    [v addGestureRecognizer:tap];
    _trailingView = v;
    WILog(@"TRACE trailingView created");
    return _trailingView;
}

- (UIView *)detachedMinimalView {
    // 展开态：复用 minimal 内容即可；返回 nil 系统只用 minimal
    return nil;
}

- (void)updateText {
    NSString *txt = [self _displayText];
    if (_label) _label.text = txt;
    if (_trailingLabel) _trailingLabel.text = txt;
}

- (void)_tap {
    WILog(@"tap on pill bid=%@", _bundleIdentifier);
    NSString *bid = _bundleIdentifier;
    if (!bid) return;
    Class SBAppCtrl = NSClassFromString(@"SBApplicationController");
    if (!SBAppCtrl) return;
    id ctrl = [SBAppCtrl performSelector:NSSelectorFromString(@"sharedInstance")];
    if (!ctrl) return;
    SEL launchSel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if (![ctrl respondsToSelector:launchSel]) {
        WILog(@"no launchApplicationWithIdentifier:suspended: on SBApplicationController");
        return;
    }
    NSMethodSignature *sig = [ctrl methodSignatureForSelector:launchSel];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:ctrl];
    [inv setSelector:launchSel];
    [inv setArgument:&bid atIndex:2];
    BOOL no = NO;
    [inv setArgument:&no atIndex:3];
    [inv invoke];
}

@end

// ---------- 获取 aperture controller ----------
static id WIGetApertureController(void) {
    // 优先用捕获到的 SBSystemApertureViewController（DYN 温度药丸验证过的注册入口）
    if (WIApertureVC) return WIApertureVC;
    // 兜底：SpringBoard 主屏 aperture controller
    id app = [UIApplication sharedApplication]; // SpringBoard 实例
    SEL sel = NSSelectorFromString(@"systemApertureControllerForMainDisplay");
    if ([app respondsToSelector:sel]) {
        id c = [app performSelector:sel];
        if (c) return c;
    }
    WILog(@"no aperture controller (WIApertureVC nil, systemApertureControllerForMainDisplay nil/not responding)");
    return nil;
}

// 当前前台 App 的 bundleID（用于跳过“正在看的通知”）
static NSString *WIFrontmostBundleID(void) {
    Class c = NSClassFromString(@"SBApplicationController");
    if (!c) return nil;
    id ctrl = [c performSelector:NSSelectorFromString(@"sharedInstance")];
    if (!ctrl) return nil;
    SEL frontSel = NSSelectorFromString(@"frontmostApplication");
    if (![ctrl respondsToSelector:frontSel]) return nil;
    id front = [ctrl performSelector:frontSel];
    if (!front) return nil;
    if ([front respondsToSelector:NSSelectorFromString(@"bundleIdentifier")]) {
        return [front performSelector:NSSelectorFromString(@"bundleIdentifier")];
    }
    return nil;
}

// ---------- 注册 / 下屏 ----------
static void WIRegisterPersistentPill(NSString *bid, NSString *title, NSString *sub) {
    // 所有通知都接管：bid 仅用于「点药丸跳 App / 打开即下屏」，取不到也要常驻
    if (!bid) bid = @"unknown";
    dispatch_async(WILockQueue, ^{
        // 去重：同一 bid 只一个药丸，后来的只更新文本
        if (WIAssertions[bid]) {
            WIPersistentIslandElement *el = WIElements[bid];
            if (el) {
                el.titleText = title; el.subText = sub;
                dispatch_async(dispatch_get_main_queue(), ^{ [el updateText]; });
            }
            WILog(@"pill already exists for %@, updated text", bid);
            return;
        }

        // 注册必须在主线程（UI/SystemAperture 相关）
        dispatch_async(dispatch_get_main_queue(), ^{
            // 跳过当前正在前台的 App（用户正在看，不需要常驻）
            NSString *front = WIFrontmostBundleID();
            if (front && [front isEqualToString:bid]) {
                WILog(@"%@ is frontmost, skip pill", bid);
                return;
            }

            id ctrl = WIGetApertureController();
            if (!ctrl) { WILog(@"WIRegister: no aperture controller, abort"); return; }

            WIPersistentIslandElement *el = [[WIPersistentIslandElement alloc] init];
            el.elementIdentifier = [NSString stringWithFormat:@"com.notifisland.persist.%@", bid];
            el.bundleIdentifier = bid;
            el.titleText = title;
            el.subText = sub;
            el.elementHost = ctrl;   // 关键（DYN 实证）：host 必须 set 好元素才被 aperture 接管显示

            // DYN 实证：元素还需绑定 scene，从 aperture VC 所在的 window 取
            @try {
                if ([ctrl isKindOfClass:[UIViewController class]]) {
                    UIWindow *w = ((UIViewController *)ctrl).view.window;
                    id ws = w ? w.windowScene : nil;
                    if (ws) {
                        el.scene = ws;
                        WILog(@"scene set from aperture window: %@", NSStringFromClass([ws class]));
                    } else {
                        WILog(@"aperture VC has no windowScene (view.window=%@)", w);
                    }
                }
            } @catch (id e) { WILog(@"scene capture exception: %@", e); }

            SEL regSel = NSSelectorFromString(@"registerElement:");
            if (![ctrl respondsToSelector:regSel]) {
                WILog(@"aperture controller (%@) does not respond to registerElement:", NSStringFromClass([ctrl class]));
                return;
            }
            id assertion = [ctrl performSelector:regSel withObject:el];
            if (assertion) {
                dispatch_async(WILockQueue, ^{
                    WIAssertions[bid] = assertion;
                    WIElements[bid] = el;
                });
                WILog(@"REGISTERED pill bid=%@ assertionClass=%@ viaHost=%@ elementIdentifier=%@",
                      bid, NSStringFromClass([assertion class]), NSStringFromClass([ctrl class]), el.elementIdentifier);
            } else {
                WILog(@"registerElement returned nil for bid=%@ ctrl=%@", bid, NSStringFromClass([ctrl class]));
            }
        });
    });
}

static void WIInvalidatePill(NSString *bid) {
    if (!bid) return;
    dispatch_async(WILockQueue, ^{
        id assertion = WIAssertions[bid];
        if (!assertion) return;
        SEL invSel = NSSelectorFromString(@"invalidateWithReason:layoutModeChangeReason:");
        if ([assertion respondsToSelector:invSel]) {
            // 第二参是 SBApertureLayoutModeChangeReason（NSInteger），必须用 objc_msgSend 传正确类型
            NSInteger changeReason = 0;
            ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(assertion, invSel, @"user opened app", changeReason);
        }
        [WIAssertions removeObjectForKey:bid];
        [WIElements removeObjectForKey:bid];
        WILog(@"INVALIDATED pill bid=%@", bid);
    });
}

// ---------- 从通知请求取信息（安全多路径） ----------
static NSString *WITrySel(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if ([obj respondsToSelector:s]) {
        return [obj performSelector:s];
    }
    return nil;
}

static NSString *WIBundleIDOfRequest(id request) {
    if (!request) return nil;
    NSString *r = nil;
    // iOS16 上 NCNotificationRequest 没有 bundleIdentifier 方法；
    // 真实来源是 sectionIdentifier（绝大多数 App 的 sectionIdentifier 即 bundleID）
    r = WITrySel(request, @"sectionIdentifier");
    if ([r isKindOfClass:[NSString class]] && [r length]) return r;
    // 兜底：直接方法
    r = WITrySel(request, @"bundleIdentifier");
    if ([r isKindOfClass:[NSString class]] && [r length]) return r;
    // 兜底：KVC keypath content.bundleIdentifier
    @try { id v = [request valueForKeyPath:@"content.bundleIdentifier"]; if ([v isKindOfClass:[NSString class]] && [v length]) return v; } @catch (id e) {}
    // 兜底：content 对象
    id content = WITrySel(request, @"content");
    if (content) {
        r = WITrySel(content, @"bundleIdentifier");
        if ([r isKindOfClass:[NSString class]] && [r length]) return r;
        @try { id v = [content valueForKey:@"bundleIdentifier"]; if ([v isKindOfClass:[NSString class]] && [v length]) return v; } @catch (id e) {}
    }
    // 兜底：notification 链
    id notif = WITrySel(request, @"notification");
    if (notif) {
        r = WITrySel(notif, @"bundleIdentifier");
        if ([r isKindOfClass:[NSString class]] && [r length]) return r;
    }
    return nil;
}

static void WIExtractContent(id request, NSString **titleOut, NSString **subOut) {
    *titleOut = @"通知";
    *subOut = @"";
    id content = WITrySel(request, @"content");
    if (!content) content = WITrySel(request, @"notification");
    if (!content) return;
    id t = WITrySel(content, @"title");
    if (!t) @try { t = [content valueForKey:@"title"]; } @catch (id e) {}
    if ([t isKindOfClass:[NSString class]] && [t length]) *titleOut = t;
    id m = WITrySel(content, @"message");
    if (!m) @try { m = [content valueForKey:@"message"]; } @catch (id e) {}
    if ([m isKindOfClass:[NSString class]]) *subOut = m;
    if (![*subOut length]) {
        id s = WITrySel(content, @"subtitle");
        if ([s isKindOfClass:[NSString class]]) *subOut = s;
    }
}

// 首次诊断：打印 NCNotificationRequest 真实结构，便于坐实取值路径
static void WIDiagnoseRequest(id request) {
    static BOOL done = NO;
    if (done) return; done = YES;
    NSMutableString *sb = [NSMutableString stringWithFormat:@"DIAG request class=%@\n", [request class]];
    unsigned int pc = 0; objc_property_t *props = class_copyPropertyList([request class], &pc);
    NSMutableArray *pa = [NSMutableArray array];
    for (unsigned i = 0; i < pc; i++) [pa addObject:@(property_getName(props[i]))];
    if (props) free(props);
    [sb appendFormat:@"DIAG props=%@\n", [pa componentsJoinedByString:@","]];
    unsigned int mc = 0; Method *ms = class_copyMethodList([request class], &mc);
    NSMutableArray *ma = [NSMutableArray array];
    for (unsigned i = 0; i < mc; i++) {
        NSString *n = NSStringFromSelector(method_getName(ms[i]));
        if ([n rangeOfString:@"bundle" options:NSCaseInsensitiveSearch].length ||
            [n rangeOfString:@"title" options:NSCaseInsensitiveSearch].length ||
            [n rangeOfString:@"content" options:NSCaseInsensitiveSearch].length ||
            [n rangeOfString:@"notification" options:NSCaseInsensitiveSearch].length ||
            [n rangeOfString:@"section" options:NSCaseInsensitiveSearch].length) [ma addObject:n];
    }
    if (ms) free(ms);
    [sb appendFormat:@"DIAG methods(bundle/title/content/notification/section)=%@", [ma componentsJoinedByString:@","]];
    WILog(sb);
}

// ---------- Hook 通知到达入口（只读，不改原生） ----------
%hook SBNotificationBannerDestination

- (void)postNotificationRequest:(id)request {
    %orig;
    WIDiagnoseRequest(request);
    @try {
        NSString *bid = WIBundleIDOfRequest(request);
        if (!bid) bid = @"unknown"; // 不按 App 过滤：所有通知都接管，bundleID 取不到也照样常驻
        NSString *title = nil, *sub = nil;
        WIExtractContent(request, &title, &sub);
        WILog(@"NOTIF arrived bid=%@ title=%@ sub=%@", bid, title, sub);

        // 去重节流：同一 bundleID 5 秒内只排一次常驻任务
        NSDate *now = [NSDate date];
        NSDate *last = WILastSeen[bid];
        if (last && [now timeIntervalSinceDate:last] < 5.0) {
            // 更新已有药丸文本即可
            dispatch_async(WILockQueue, ^{
                if (WIElements[bid]) {
                    WIPersistentIslandElement *el = WIElements[bid];
                    el.titleText = title; el.subText = sub;
                    dispatch_async(dispatch_get_main_queue(), ^{ [el updateText]; });
                }
            });
            WILastSeen[bid] = now;
            return;
        }
        WILastSeen[bid] = now;

        // 关键时序：延迟等原生 alert 岛收起后再常驻（默认 6s，可调）
        NSNumber *d = [[NSUserDefaults standardUserDefaults] objectForKey:kWIDelayKey];
        NSTimeInterval delay = d ? [d doubleValue] : 6.0;
        if (delay < 1.0) delay = 1.0;

        NSString *b = bid, *t = title, *s = sub;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            WIRegisterPersistentPill(b, t, s);
        });
    } @catch (NSException *e) {
        WILog(@"postNotificationRequest exception: %@", e);
    }
}

%end

// ---------- 捕获 SBSystemApertureViewController 实例（DYN 验证过的注册入口） ----------
%hook SBSystemApertureViewController

- (void)viewDidLoad {
    %orig;
    WIApertureVC = self;
    // 注意：self 是 Logos 前向声明的类，直接 [self class] 会报 "is a forward declaration"，需转 id
    WILog(@"captured SBSystemApertureViewController self=%@ (class=%@)", self, NSStringFromClass([(id)self class]));
}

%end

// ---------- 抓原生通知上岛元素的真实布局模式取值（SAUILayoutMode 枚举校准） ----------
// 这是 Apple 自己的元素实现，取值 100% 可信；我们的元素直接沿用它的最小模式(=药丸态)。
// 只有老板那个"横幅灵动岛"插件走原生 notice 通道时才会触发。
%hook SBNoticePresentableElement

- (long long)preferredLayoutMode {
    long long r = %orig;
    gNativePrefMode = r;
    WILog(@"NATIVE[Notice] preferredLayoutMode=%lld", r);
    return r;
}
- (long long)minimumSupportedLayoutMode {
    long long r = %orig;
    gNativeMinMode = r;
    WILog(@"NATIVE[Notice] minimumSupportedLayoutMode=%lld", r);
    return r;
}
- (long long)maximumSupportedLayoutMode {
    long long r = %orig;
    gNativeMaxMode = r;
    WILog(@"NATIVE[Notice] maximumSupportedLayoutMode=%lld", r);
    return r;
}
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    WILog(@"NATIVE[Notice] setLayoutMode mode=%lld reason=%lld", mode, reason);
}
- (BOOL)hasAlertBehavior {
    BOOL r = %orig;
    WILog(@"NATIVE[Notice] hasAlertBehavior=%d", r);
    return r;
}

%end

// ---------- Hook 前台切换（打开 App 即下屏） ----------
// 候选 1：SBWorkspace 的 application:didBecomeActive:
%hook SBWorkspace

- (void)application:(id)application didBecomeActive:(id)arg1 {
    %orig(application, arg1);
    @try {
        if ([application respondsToSelector:NSSelectorFromString(@"bundleIdentifier")]) {
            NSString *bid = [application performSelector:NSSelectorFromString(@"bundleIdentifier")];
            if (bid) {
                WILog(@"FRONT app became active bid=%@", bid);
                WIInvalidatePill(bid);
            }
        }
    } @catch (NSException *e) {
        WILog(@"application:didBecomeActive: exception: %@", e);
    }
}

%end

// 候选 2（双保险）：workspace:applicationWithBundleIdentifier:didBecomeActive:
%hook SBWorkspace

- (void)workspace:(id)workspace applicationWithBundleIdentifier:(id)bid didBecomeActive:(id)arg2 {
    %orig(workspace, bid, arg2);
    @try {
        if ([bid isKindOfClass:[NSString class]]) {
            WILog(@"FRONT(ws delegate) bid=%@", bid);
            WIInvalidatePill(bid);
        }
    } @catch (NSException *e) {
        WILog(@"ws:applicationWithBundleIdentifier exception: %@", e);
    }
}

%end

%ctor {
    WILockQueue = dispatch_queue_create("com.notifisland.persist", DISPATCH_QUEUE_SERIAL);
    WIAssertions = [NSMutableDictionary dictionary];
    WIElements   = [NSMutableDictionary dictionary];
    WILastSeen   = [NSMutableDictionary dictionary];
    WILog(@"=== NotificationIslandPersist loaded, springboard pid=%d ===", getpid());
}

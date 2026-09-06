// NotificationIslandPersist v1.0.4
// 所有通知在原生灵动岛显示结束后，续命为常驻小药丸；打开对应 App 即下屏。
// 注入目标：com.apple.springboard
//
// ============================ 路线说明（v1.0.4 重大转向）============================
// v1.0.0~v1.0.3 自写 NSObject 子类当 SAElement，注册能成功（拿到 SAUIElementAssertion、
// 视图也被取走），但框架永远不调用 setLayoutMode:reason: → 元素卡在未呈现状态。
// 根因：系统判定元素合法性用的是 **class_conformsToProtocol()（类级别）**，
//       它读的是类声明里写的协议列表，而不是实例的 -conformsToProtocol: 返回值。
//       我们自写的子类在类级别没声明任何 SystemAperture 协议 → 框架不认。
//       （override -conformsToProtocol: 只影响走 objc 消息发送的调用者，救不了 class_ 系列 API）
//
// v1.0.4 改为：**直接实例化 SpringBoard 自带的原生原型 activity 元素类**
//   SBPrototypeAdvancedActivityElementViewProvider
//     声明为 <SBSystemApertureContextProviding, SAElement, SAActivityBehavior,
//             SAUIElementViewProviding, SAUIContentTransitioning, SAUILayoutSpecifying>
//   → 类级别协议齐全、布局模式枚举值原生正确，框架必然认可。
//   我们只 hook 它的视图方法，把内容换成通知文本。
//   若原生类不可用，回退到自写元素，并在 %ctor 里用 class_addProtocol 补协议（修复类级别缺失）。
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

// ---------- 诊断日志（写固定真实路径，不依赖 /var/jb） ----------
static NSString *WILogPath(void) {
    return @"/var/mobile/Library/Logs/NotifIslandPersist.log";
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
static char kWIOursKey;      // 标记"我们创建的元素" + 存 bundleID
static char kWIViewKey;      // 缓存我们给药丸造的视图

static id WIApertureVC = nil;          // 捕获的 SBSystemApertureViewController
static id WICurrentElement = nil;      // 当前常驻元素
static id WICurrentAssertion = nil;    // 当前 assertion（invalidate = 下屏）
static NSString *WICurrentBID = nil;
static NSString *WICurrentTitle = nil;
static NSString *WICurrentSub = nil;
static dispatch_queue_t WILockQueue = NULL;
static NSMutableDictionary *WILastSeen = nil;
static NSString *const kWIDelayKey = @"NotifIslandPersistDelay"; // 延迟秒数，默认 6.0

static void WIMarkOurs(id el, NSString *bid) {
    objc_setAssociatedObject(el, &kWIOursKey, bid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static NSString *WIBidOf(id el) {
    return objc_getAssociatedObject(el, &kWIOursKey);
}

// ---------- 安全调用小工具 ----------
static long long WIIntSel(id obj, const char *selName) {
    if (!obj) return -9999;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return -9998;
    @try { return ((long long (*)(id, SEL))objc_msgSend)(obj, s); }
    @catch (id e) { return -9997; }
}
static void WISafeSet(id obj, const char *selName, id value) {
    if (!obj || !value) return;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return;
    @try { ((void (*)(id, SEL, id))objc_msgSend)(obj, s, value); }
    @catch (id e) {}
}
static NSString *WIStrSel(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return nil;
    @try { return [obj performSelector:s]; } @catch (id e) { return nil; }
}

// ---------- 药丸文本（须定义在 WIMakePillView 之前，C 不允许隐式函数声明） ----------
static NSString *WIDisplayText(void) {
    NSString *t = WICurrentTitle ?: @"通知";
    NSString *s = WICurrentSub ?: @"";
    if ([s length]) return [NSString stringWithFormat:@"%@  %@", t, s];
    return t;
}

// ---------- 药丸视图 ----------
static UIView *WIMakePillView(CGRect frame, NSString *text) {
    UIView *container = [[UIView alloc] initWithFrame:frame];
    container.backgroundColor = [UIColor blackColor];
    container.layer.cornerRadius = frame.size.height / 2.0;
    container.clipsToBounds = YES;
    container.userInteractionEnabled = YES;

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(9, (frame.size.height - 10) / 2.0, 10, 10)];
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 5;
    dot.clipsToBounds = YES;
    [container addSubview:dot];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(26, 0, frame.size.width - 34, frame.size.height)];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.text = text;
    label.tag = 99;
    [container addSubview:label];

    return container;
}

static void WIUpdatePillText(void) {
    if (!WICurrentElement) return;
    UIView *v = objc_getAssociatedObject(WICurrentElement, &kWIViewKey);
    UILabel *lb = (UILabel *)[v viewWithTag:99];
    if (lb) lb.text = WIDisplayText();
}

// ---------- 点击药丸 → 跳转 App ----------
@interface WIPillTapHandler : NSObject
+ (instancetype)shared;
- (void)handleTap;
@end

@implementation WIPillTapHandler
+ (instancetype)shared {
    static WIPillTapHandler *h = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [[WIPillTapHandler alloc] init]; });
    return h;
}
- (void)handleTap {
    WILog(@"tap on pill bid=%@", WICurrentBID);
    NSString *bid = WICurrentBID;
    if (!bid || [bid isEqualToString:@"unknown"]) return;
    Class c = NSClassFromString(@"SBApplicationController");
    if (!c) return;
    id ctrl = nil;
    @try { ctrl = [c performSelector:NSSelectorFromString(@"sharedInstance")]; } @catch (id e) {}
    if (!ctrl) return;
    SEL launchSel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if (![ctrl respondsToSelector:launchSel]) { WILog(@"no launch sel"); return; }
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
@end

// =====================================================================
// 回退方案：自写元素（仅当原生原型类不可用时使用）
// v1.0.4 修复：%ctor 里用 class_addProtocol 在**类级别**补上协议，
//              这样 class_conformsToProtocol() 才会返回 YES。
// =====================================================================
@interface WIPersistentIslandElement : NSObject
{
    long long _layoutMode;
    long long _minimumSupportedLayoutMode;
    long long _maximumSupportedLayoutMode;
    BOOL _suppressed;
    BOOL _valid;
    id _layoutHost;
    id _scene;
    unsigned long long _layoutAxis;
}
@property (nonatomic, copy) NSString *elementIdentifier;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign) long long preferredLayoutMode;
@property (nonatomic, weak) id elementHost;
@property (nonatomic, strong) UIView *minimalView;
@property (nonatomic, strong) UIView *leadingView;
@property (nonatomic, strong) UIView *trailingView;
@end

@implementation WIPersistentIslandElement

- (instancetype)init {
    self = [super init];
    if (self) {
        _preferredLayoutMode = 1;
        _layoutMode = 0;
        _minimumSupportedLayoutMode = 1;
        _maximumSupportedLayoutMode = 2;
        _valid = YES;
        _suppressed = NO;
    }
    return self;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (sig) return sig;
    return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    static NSMutableSet *traced = nil;
    if (!traced) traced = [NSMutableSet set];
    NSString *selName = NSStringFromSelector([invocation selector]);
    if (selName && ![traced containsObject:selName]) {
        [traced addObject:selName];
        WILog(@"TRACE unknown selector on fallback element: %@", selName);
    }
    const char *ret = [[invocation methodSignature] methodReturnType];
    if (ret[0] == 'Q' || ret[0] == 'q' || ret[0] == 'i' || ret[0] == 'I') {
        long long v = 0; [invocation setReturnValue:&v];
    } else if (ret[0] == 'B') {
        BOOL b = NO; [invocation setReturnValue:&b];
    } else if (ret[0] == '@' || ret[0] == '#') {
        id n = nil; [invocation setReturnValue:&n];
    }
}

- (id)element { return self; }
- (id)viewProvider { return self; }
- (BOOL)hasActivityBehavior { return YES; }
- (BOOL)hasAlertBehavior { return NO; }
- (BOOL)isMinimalPresentationPossible { return YES; }
- (BOOL)isValid { return _valid; }
- (BOOL)isSuppressed { return _suppressed; }
- (void)setSuppressed:(BOOL)s { _suppressed = s; }
- (BOOL)preventsAutomaticDismissal { return YES; }
- (BOOL)preventsSwipeToHide { return YES; }
- (NSString *)clientIdentifier { return _bundleIdentifier ?: @"com.notifisland.persist"; }
- (UIColor *)keyColor { return [UIColor whiteColor]; }
- (BOOL)_canShowWhileLocked { return YES; }
- (BOOL)shouldSuppressElementWhileOnCoversheet { return NO; }
- (BOOL)shouldSuppressElementWhilePresentingAppWithBundleId:(id)bid { return NO; }
- (BOOL)shouldIgnoreSystemChromeSuppression { return YES; }
- (BOOL)handleElementViewEvent:(long long)event { return YES; }

- (long long)preferredLayoutMode { return _preferredLayoutMode; }
- (long long)layoutMode { return _layoutMode; }
- (long long)minimumSupportedLayoutMode { return _minimumSupportedLayoutMode; }
- (long long)maximumSupportedLayoutMode { return _maximumSupportedLayoutMode; }
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    WILog(@"TRACE[fallback] setLayoutMode: mode=%lld reason=%lld", mode, reason);
    _layoutMode = mode;
}
- (id)layoutHost { return _layoutHost; }
- (void)setLayoutHost:(id)host {
    _layoutHost = host;
    WILog(@"TRACE[fallback] setLayoutHost: %@", host ? NSStringFromClass([host class]) : @"nil");
}
- (id)scene { return _scene; }
- (void)setScene:(id)s { _scene = s; }
- (unsigned long long)layoutAxis { return _layoutAxis; }
- (void)setLayoutAxis:(unsigned long long)a { _layoutAxis = a; }

- (CGSize)sizeThatFitsSize:(CGSize)size forProvidedView:(UIView *)view inLayoutMode:(long long)mode {
    CGSize s = view ? view.bounds.size : CGSizeZero;
    if (s.width <= 0.0) s.width = 140.0;
    if (s.height <= 0.0) s.height = 36.0;
    return s;
}
- (NSDirectionalEdgeInsets)preferredEdgeOutsetsForLayoutMode:(long long)mode
                                            suggestedOutsets:(NSDirectionalEdgeInsets)suggested
                                              maximumOutsets:(NSDirectionalEdgeInsets)maximum {
    return suggested;
}

- (UIView *)minimalView {
    if (_minimalView) return _minimalView;
    CGRect f = CGRectMake(0, 0, 150, 36);
    UIView *v = WIMakePillView(f, WIDisplayText());
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[WIPillTapHandler shared]
                                                                          action:@selector(handleTap)];
    [v addGestureRecognizer:tap];
    _minimalView = v;
    WILog(@"TRACE[fallback] minimalView created");
    return _minimalView;
}
- (UIView *)leadingView {
    if (_leadingView) return _leadingView;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 36)];
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(10, 10, 16, 16)];
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 8;
    dot.clipsToBounds = YES;
    [v addSubview:dot];
    _leadingView = v;
    return _leadingView;
}
- (UIView *)trailingView {
    if (_trailingView) return _trailingView;
    _trailingView = WIMakePillView(CGRectMake(0, 0, 150, 36), WIDisplayText());
    return _trailingView;
}
@end

// ---------- 获取 aperture controller ----------
static id WIGetApertureController(void) {
    if (WIApertureVC) return WIApertureVC;
    id app = [UIApplication sharedApplication]; // SpringBoard 实例
    SEL sel = NSSelectorFromString(@"systemApertureControllerForMainDisplay");
    if ([app respondsToSelector:sel]) {
        id c = [app performSelector:sel];
        if (c) return c;
    }
    WILog(@"no aperture controller");
    return nil;
}

static NSString *WIFrontmostBundleID(void) {
    Class c = NSClassFromString(@"SBApplicationController");
    if (!c) return nil;
    id ctrl = nil;
    @try { ctrl = [c performSelector:NSSelectorFromString(@"sharedInstance")]; } @catch (id e) { return nil; }
    if (!ctrl) return nil;
    SEL frontSel = NSSelectorFromString(@"frontmostApplication");
    if (![ctrl respondsToSelector:frontSel]) return nil;
    id front = nil;
    @try { front = [ctrl performSelector:frontSel]; } @catch (id e) { return nil; }
    if (!front) return nil;
    return WIStrSel(front, @"bundleIdentifier");
}

// ---------- 诊断：dump 类方法列表 ----------
static void WIDumpClassMethods(NSString *clsName) {
    Class c = NSClassFromString(clsName);
    if (!c) { WILog(@"DUMP %@ : class NOT FOUND", clsName); return; }
    unsigned int mc = 0;
    Method *ms = class_copyMethodList(c, &mc);
    NSMutableArray *ma = [NSMutableArray array];
    for (unsigned i = 0; i < mc && i < 150; i++) {
        [ma addObject:NSStringFromSelector(method_getName(ms[i]))];
    }
    if (ms) free(ms);
    WILog(@"DUMP %@ (%u methods): %@", clsName, mc, [ma componentsJoinedByString:@","]);
}

// ---------- 诊断：dump 当前已注册的岛元素 ----------
static void WIDumpExistingElements(void) {
    id ctrl = WIGetApertureController();
    if (!ctrl) { WILog(@"DUMP-ELEM: no controller"); return; }
    NSArray *found = nil;
    NSString *usedKey = nil;
    for (NSString *k in @[@"elements", @"allElements", @"_elements", @"registeredElements"]) {
        if ([ctrl respondsToSelector:NSSelectorFromString(k)]) {
            id v = nil;
            @try { v = [ctrl performSelector:NSSelectorFromString(k)]; } @catch (id e) {}
            if ([v isKindOfClass:[NSArray class]]) { found = v; usedKey = k; break; }
            if ([v isKindOfClass:[NSSet class]])  { found = [(NSSet *)v allObjects]; usedKey = k; break; }
        }
    }
    if (!found) { WILog(@"DUMP-ELEM: no elements accessor on %@", NSStringFromClass([ctrl class])); return; }
    WILog(@"DUMP-ELEM via %@ count=%lu", usedKey, (unsigned long)[found count]);
    for (id el in found) {
        WILog(@"  ELEM class=%@ id=%@ pref=%lld min=%lld max=%lld mode=%lld activity=%d",
              NSStringFromClass([el class]),
              WIStrSel(el, @"elementIdentifier") ?: @"?",
              WIIntSel(el, "preferredLayoutMode"),
              WIIntSel(el, "minimumSupportedLayoutMode"),
              WIIntSel(el, "maximumSupportedLayoutMode"),
              WIIntSel(el, "layoutMode"),
              (int)WIIntSel(el, "hasActivityBehavior"));
    }
}

// ---------- 创建元素（优先原生原型类） ----------
static id WICreateElement(NSString *bid) {
    Class cls = NSClassFromString(@"SBPrototypeAdvancedActivityElementViewProvider");
    if (!cls) cls = NSClassFromString(@"SBPrototypeBasicActivityElementViewProvider");
    if (cls) {
        id el = nil;
        @try { el = [[cls alloc] init]; } @catch (id e) { WILog(@"native element init exception: %@", e); }
        if (el) {
            WIMarkOurs(el, bid);
            WILog(@"created NATIVE element class=%@ pref=%lld min=%lld max=%lld activity=%d",
                  NSStringFromClass(cls),
                  WIIntSel(el, "preferredLayoutMode"),
                  WIIntSel(el, "minimumSupportedLayoutMode"),
                  WIIntSel(el, "maximumSupportedLayoutMode"),
                  (int)WIIntSel(el, "hasActivityBehavior"));
            return el;
        }
    }
    // 回退：自写元素
    WIPersistentIslandElement *fb = [[WIPersistentIslandElement alloc] init];
    fb.elementIdentifier = [NSString stringWithFormat:@"com.notifisland.persist.%@", bid];
    fb.bundleIdentifier = bid;
    WIMarkOurs(fb, bid);
    WILog(@"created FALLBACK element (native class unavailable)");
    return fb;
}

// ---------- 注册 / 下屏 ----------
static void WIRegisterPill(NSString *bid, NSString *title, NSString *sub) {
    if (!bid) bid = @"unknown";
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // 已有药丸：只更新文本
            if (WICurrentAssertion && WICurrentElement) {
                WILog(@"pill exists, update text bid=%@ title=%@", bid, title);
                WICurrentTitle = title; WICurrentSub = sub;
                WIUpdatePillText();
                return;
            }

            NSString *front = WIFrontmostBundleID();
            if (front && [front isEqualToString:bid]) {
                WILog(@"%@ is frontmost, skip pill", bid);
                return;
            }

            id ctrl = WIGetApertureController();
            if (!ctrl) { WILog(@"WIRegister: no aperture controller, abort"); return; }

            // 首次注册时把系统里现存的岛元素 dump 出来（坐实原生元素的布局取值）
            static BOOL dumped = NO;
            if (!dumped) { dumped = YES; WIDumpExistingElements(); }

            WICurrentBID = bid;
            WICurrentTitle = title;
            WICurrentSub = sub;

            id el = WICreateElement(bid);
            if (!el) { WILog(@"WIRegister: element create failed"); return; }

            // host / scene：有 setter 就设（DYN 实证需要）
            WISafeSet(el, "setElementHost:", ctrl);
            @try {
                if ([ctrl isKindOfClass:[UIViewController class]]) {
                    UIWindow *w = ((UIViewController *)ctrl).view.window;
                    id ws = w ? w.windowScene : nil;
                    if (ws) {
                        WISafeSet(el, "setScene:", ws);
                        WILog(@"scene set: %@", NSStringFromClass([ws class]));
                    } else {
                        WILog(@"aperture VC has no windowScene (view.window=%@)", w);
                    }
                }
            } @catch (id e) { WILog(@"scene capture exception: %@", e); }

            SEL regSel = NSSelectorFromString(@"registerElement:");
            if (![ctrl respondsToSelector:regSel]) {
                WILog(@"controller %@ does not respond to registerElement:", NSStringFromClass([ctrl class]));
                return;
            }
            id assertion = nil;
            @try { assertion = [ctrl performSelector:regSel withObject:el]; }
            @catch (id e) { WILog(@"registerElement exception: %@", e); }

            if (assertion) {
                WICurrentAssertion = assertion;
                WICurrentElement = el;
                WILog(@"REGISTERED pill bid=%@ elementClass=%@ assertionClass=%@ host=%@",
                      bid, NSStringFromClass([el class]),
                      NSStringFromClass([assertion class]), NSStringFromClass([ctrl class]));
                // 8 秒后复查：布局模式有没有被下发（有 = 真呈现）
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (!WICurrentElement) return;
                    WILog(@"RECHECK after 8s: layoutMode=%lld pref=%lld min=%lld max=%lld (layoutMode!=0 表示已被呈现)",
                          WIIntSel(WICurrentElement, "layoutMode"),
                          WIIntSel(WICurrentElement, "preferredLayoutMode"),
                          WIIntSel(WICurrentElement, "minimumSupportedLayoutMode"),
                          WIIntSel(WICurrentElement, "maximumSupportedLayoutMode"));
                });
            } else {
                WILog(@"registerElement returned nil for bid=%@", bid);
            }
        } @catch (id e) {
            WILog(@"WIRegister exception: %@", e);
        }
    });
}

static void WIInvalidatePill(NSString *bid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!WICurrentAssertion) return;
        if (bid && WICurrentBID && ![bid isEqualToString:WICurrentBID]) return;
        WILog(@"INVALIDATE pill bid=%@", WICurrentBID);
        SEL invSel = NSSelectorFromString(@"invalidateWithReason:layoutModeChangeReason:");
        id assertion = WICurrentAssertion;
        if ([assertion respondsToSelector:invSel]) {
            @try {
                NSInteger changeReason = 0;
                ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(assertion, invSel, @"user opened app", changeReason);
            } @catch (id e) { WILog(@"invalidate exception: %@", e); }
        } else {
            SEL inv2 = NSSelectorFromString(@"invalidate");
            if ([assertion respondsToSelector:inv2]) {
                @try { ((void (*)(id, SEL))objc_msgSend)(assertion, inv2); } @catch (id e) {}
            }
        }
        WICurrentAssertion = nil;
        WICurrentElement = nil;
        WICurrentBID = nil;
    });
}

// ---------- 从通知请求取信息（安全多路径） ----------
static NSString *WITrySel(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if ([obj respondsToSelector:s]) {
        @try { return [obj performSelector:s]; } @catch (id e) { return nil; }
    }
    return nil;
}

static NSString *WIBundleIDOfRequest(id request) {
    if (!request) return nil;
    NSString *r = nil;
    // iOS16 上 NCNotificationRequest 没有 bundleIdentifier 方法；真实来源是 sectionIdentifier
    r = WITrySel(request, @"sectionIdentifier");
    if ([r isKindOfClass:[NSString class]] && [r length]) return r;
    r = WITrySel(request, @"bundleIdentifier");
    if ([r isKindOfClass:[NSString class]] && [r length]) return r;
    id content = WITrySel(request, @"content");
    if (content) {
        r = WITrySel(content, @"bundleIdentifier");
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
    if ([t isKindOfClass:[NSString class]] && [t length]) *titleOut = t;
    id m = WITrySel(content, @"message");
    if ([m isKindOfClass:[NSString class]]) *subOut = m;
    if (![*subOut length]) {
        id s = WITrySel(content, @"subtitle");
        if ([s isKindOfClass:[NSString class]]) *subOut = s;
    }
}

// =====================================================================
// Hook 原生原型 activity 元素类：把内容换成通知文本 + 坐实呈现
// （这些是 SpringBoard 自带的类，声明里协议齐全，框架必然认可）
// =====================================================================
%hook SBPrototypeAdvancedActivityElementViewProvider

// 框架真正下发呈现模式的入口 —— 这条日志出现 = 药丸被呈现
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    NSString *bid = WIBidOf(self);
    if (bid) WILog(@"NATIVE-EL setLayoutMode mode=%lld reason=%lld bid=%@", mode, reason, bid);
}

// 药丸（最小态）视图：换成我们的通知内容
- (id)minimalView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;   // 不是我们创建的，原样返回

    UIView *cached = objc_getAssociatedObject(self, &kWIViewKey);
    if (cached) return cached;

    id origView = %orig;
    CGRect f = CGRectMake(0, 0, 150, 36);
    if ([origView isKindOfClass:[UIView class]]) {
        CGRect ob = ((UIView *)origView).bounds;
        if (ob.size.width >= 60 && ob.size.width <= 400) f.size.width = ob.size.width;
        if (ob.size.height >= 20 && ob.size.height <= 80) f.size.height = ob.size.height;
    }
    UIView *v = WIMakePillView(f, WIDisplayText());
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[WIPillTapHandler shared]
                                                                          action:@selector(handleTap)];
    [v addGestureRecognizer:tap];
    objc_setAssociatedObject(self, &kWIViewKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WILog(@"NATIVE-EL minimalView created (origSize=%@) bid=%@",
          [origView isKindOfClass:[UIView class]] ? NSStringFromCGRect(((UIView *)origView).bounds) : @"nil", bid);
    return v;
}

// 展开态左右两段
- (id)leadingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    id origView = %orig;
    if ([origView isKindOfClass:[UIView class]]) {
        UIView *ov = (UIView *)origView;
        if (ov.subviews.count == 0) {
            UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(10, 10, 16, 16)];
            dot.backgroundColor = [UIColor systemBlueColor];
            dot.layer.cornerRadius = 8;
            dot.clipsToBounds = YES;
            [ov addSubview:dot];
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
        if (!lb && ov.bounds.size.width > 40) {
            UILabel *l = [[UILabel alloc] initWithFrame:ov.bounds];
            l.textColor = [UIColor whiteColor];
            l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
            l.text = WIDisplayText();
            l.tag = 99;
            [ov addSubview:l];
        } else if (lb) {
            lb.text = WIDisplayText();
        }
    }
    return origView;
}

// 唯一标识（避免多个元素的 identifier 冲突）
- (id)elementIdentifier {
    NSString *bid = WIBidOf(self);
    if (bid) return [NSString stringWithFormat:@"com.notifisland.persist.%@", bid];
    return %orig;
}

// 点击药丸事件
- (BOOL)handleElementViewEvent:(long long)event {
    NSString *bid = WIBidOf(self);
    if (bid) {
        WILog(@"NATIVE-EL handleElementViewEvent=%lld bid=%@", event, bid);
        if (event == 2 /* tap-ish */ || event == 1) {
            [[WIPillTapHandler shared] handleTap];
            return YES;
        }
        return %orig(event);
    }
    return %orig(event);
}

%end

// Basic 版本：额外处理"展示某 App 时不抑制"（保证常驻可见）
%hook SBPrototypeBasicActivityElementViewProvider

- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    NSString *bid = WIBidOf(self);
    if (bid) WILog(@"NATIVE-EL(Basic) setLayoutMode mode=%lld reason=%lld bid=%@", mode, reason, bid);
}
- (BOOL)shouldSuppressElementWhilePresentingAppWithBundleId:(id)b {
    if (WIBidOf(self)) return NO;   // 我们的元素：永不因前台 App 被抑制
    return %orig(b);
}

%end

// ---------- Hook 通知到达入口（只读，不改原生显示） ----------
%hook SBNotificationBannerDestination

- (void)postNotificationRequest:(id)request {
    %orig;
    @try {
        NSString *bid = WIBundleIDOfRequest(request);
        if (!bid) bid = @"unknown"; // 所有通知都接管，bundleID 取不到也照样常驻
        NSString *title = nil, *sub = nil;
        WIExtractContent(request, &title, &sub);
        WILog(@"NOTIF arrived bid=%@ title=%@ sub=%@", bid, title, sub);

        NSDate *now = [NSDate date];
        NSDate *last = WILastSeen[bid];
        if (last && [now timeIntervalSinceDate:last] < 5.0) {
            WILastSeen[bid] = now;
            dispatch_async(dispatch_get_main_queue(), ^{
                WICurrentTitle = title; WICurrentSub = sub; WIUpdatePillText();
            });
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
            WIRegisterPill(b, t, s);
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

// ---------- Hook 前台切换（打开 App 即下屏） ----------
%hook SBWorkspace

- (void)application:(id)application didBecomeActive:(id)arg1 {
    %orig(application, arg1);
    @try {
        NSString *bid = WIStrSel(application, @"bundleIdentifier");
        if (bid) {
            WILog(@"FRONT app became active bid=%@", bid);
            WIInvalidatePill(bid);
        }
    } @catch (id e) { WILog(@"didBecomeActive exception: %@", e); }
}

- (void)workspace:(id)workspace applicationWithBundleIdentifier:(id)bid didBecomeActive:(id)arg2 {
    %orig(workspace, bid, arg2);
    @try {
        if ([bid isKindOfClass:[NSString class]]) {
            WILog(@"FRONT(ws delegate) bid=%@", bid);
            WIInvalidatePill(bid);
        }
    } @catch (id e) { WILog(@"ws delegate exception: %@", e); }
}

%end

%ctor {
    WILockQueue = dispatch_queue_create("com.notifisland.persist", DISPATCH_QUEUE_SERIAL);
    WILastSeen = [NSMutableDictionary dictionary];
    WILog(@"=== NotificationIslandPersist v1.0.4 loaded, springboard pid=%d ===", getpid());

    // 回退类的类级别协议补齐：让 class_conformsToProtocol() 返回 YES
    // （v1.0.0~v1.0.3 自写元素不呈现的根因就是类级别没有协议声明）
    Class fbCls = [WIPersistentIslandElement class];
    for (NSString *pn in @[@"SAElement", @"SAElementIdentifying", @"SAElementViewProviding",
                           @"SAActivityBehavior", @"SAUIElementViewProviding", @"SAUILayoutSpecifying",
                           @"SAElementHosting", @"SAUILayoutHosting",
                           @"SBSystemApertureContextProviding", @"SBSystemApertureSuppressible"]) {
        Protocol *p = objc_getProtocol([pn UTF8String]);
        if (p) {
            class_addProtocol(fbCls, p);
            WILog(@"protocol added: %@", pn);
        } else {
            WILog(@"protocol NOT loaded: %@", pn);
        }
    }

    // 延迟 dump 关键类，坐实注册/呈现入口
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WIDumpClassMethods(@"SBSystemApertureController");
        WIDumpClassMethods(@"SAUISystemApertureManager");
        WIDumpClassMethods(@"SBSystemApertureViewController");
        WIDumpClassMethods(@"SBPrototypeAdvancedActivityElementViewProvider");
    });
}

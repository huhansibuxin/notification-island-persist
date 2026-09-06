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

static NSString *const kWIDelayKey = @"NotifIslandPersistDelay"; // 延迟秒数，默认 6.0

// ---------- 常驻药丸 element ----------
@interface WIPersistentIslandElement : NSObject
@property (nonatomic, copy) NSString *elementIdentifier;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign) long long preferredLayoutMode;
@property (nonatomic, weak) id elementHost;
@property (nonatomic, copy) NSString *titleText;
@property (nonatomic, copy) NSString *subText;
@property (nonatomic, strong) UIView *minimalView;
@property (nonatomic, strong) UILabel *label;
- (void)_tap;
@end

@implementation WIPersistentIslandElement

- (instancetype)init {
    self = [super init];
    if (self) {
        _preferredLayoutMode = 0; // 0 = minimal（小药丸）
    }
    return self;
}

// 让运行时认为我们遵循 System Aperture 相关协议（系统据此决定调用哪些方法）
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    NSString *n = NSStringFromProtocol(protocol);
    NSArray *names = @[@"SAElement", @"SAElementIdentifying", @"SAActivityBehavior",
                       @"SAUIElementViewProviding", @"SAUILayoutSpecifying", @"SAElementHosting"];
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

- (long long)preferredLayoutMode { return _preferredLayoutMode; }

- (BOOL)hasActivityBehavior { return YES; }                 // 常驻关键：activity 不会自动 dismiss
- (BOOL)isMinimalPresentationPossible { return YES; }       // 允许以小药丸态常驻

- (UIView *)minimalView {
    if (_minimalView) return _minimalView;

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 200, 34)];
    container.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    container.layer.cornerRadius = 17;
    container.userInteractionEnabled = YES;
    container.clipsToBounds = YES;

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 176, 34)];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.text = [NSString stringWithFormat:@"%@  %@", _titleText ?: @"通知", _subText ?: @""];
    [container addSubview:label];
    _label = label;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_tap)];
    [container addGestureRecognizer:tap];

    _minimalView = container;
    return _minimalView;
}

- (UIView *)detachedMinimalView {
    // 展开态：复用 minimal 内容即可；返回 nil 系统只用 minimal
    return nil;
}

- (void)updateText {
    if (_label) {
        _label.text = [NSString stringWithFormat:@"%@  %@", _titleText ?: @"通知", _subText ?: @""];
    }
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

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
// v1.2.2（16:07 崩溃修复，完全照 DYN 方法重写图标层）：
//   v1.2.1 装载正常、REGISTERED 后秒崩安全模式。崩溃栈：leadingView(主线程 layout 中)
//   → WIBuildIconView → WIIconForBID → WITrySel(performSelector: 无参) 调了带参的
//   iconDataForVariant: → 垃圾寄存器值被当参数 objc_retain → SIGSEGV。
//   修复（对齐 DYN 的实现方式）：
//   ① WITrySel 加签名校验（只调无参方法）；新增 WICallArg1 自适应单参调用（读真实签名传参）
//   ② 图标后台预取（NOTIF 到达即 dispatch 后台取，DYN 同款时机），WIIconForBID 主线程只读缓存
//   ③ UIImageView 恒建 + 槽位登记（WIIconSlots），图标后台到位后主线程刷图、隐藏蓝点占位
//   ④ 三条取图路径（UIApplication 3参 / LSApplicationProxy / SBIconModel）全部验签调用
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
// v1.2.4：文件 I/O 挪到专用串行后台队列——v1.2.3 实锤卡顿源：minimalView getter 每秒被布局调
// 几十次，旧版每条日志同步开文件→写→关文件全在主线程 → 掉帧。现在主线程只做字符串拼装。
static dispatch_queue_t WILogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.huhansibuxin.notifisland.log", DISPATCH_QUEUE_SERIAL); });
    return q;
}
static void WILog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    dispatch_async(WILogQueue(), ^{
        @try {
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
    });
}

// ---------- 全局状态（per-App） ----------
static char kWIOursKey;   // 标记"我们创建的元素" + 存 bundleID

static id WIApertureVC = nil;                                          // SBSystemApertureViewController
static NSMutableDictionary<NSString *, id> *WIElements = nil;          // bid -> element
static NSMutableDictionary<NSString *, id> *WIAssertions = nil;        // bid -> assertion
static NSMutableDictionary<NSString *, NSNumber *> *WICounts = nil;    // bid -> 未读计数
static NSMutableDictionary<NSString *, UIView *> *WIPillViews = nil;   // bid -> 药丸视图
static NSMutableDictionary<NSString *, UIImage *> *WIIconCache = nil;  // bid -> 图标缓存
static NSMutableDictionary<NSString *, NSNumber *> *WILastMode = nil;  // bid -> 我们元素最后的 layoutMode（2=可见 0=被压）
static NSMutableSet<NSString *> *WIKnownModeReasons = nil;             // 未知 mode:reason 组合去重（探 alert 元素信号）
static BOOL WISBReady = NO;                                            // SB 启动稳定闸门
static NSString *const kWIDelayKey = @"NotifIslandPersistDelay";       // 延迟秒数，默认 6.0

static void WIMarkOurs(id el, NSString *bid) {
    objc_setAssociatedObject(el, &kWIOursKey, bid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static NSString *WIBidOf(id el) {
    return objc_getAssociatedObject(el, &kWIOursKey);
}

// ---------- 安全调用小工具（v1.2.2 重写） ----------
// v1.2.1 崩溃根因：旧版 WITrySel 用 performSelector:（无参）调用了带参方法 iconDataForVariant:，
// 被调方从寄存器读到垃圾值当参数 → objc_retain 野指针 → SIGSEGV 安全模式。
// 铁律：performSelector 只许无参方法；带参方法必须先读真实签名再调用。
static id WITrySel(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    NSMethodSignature *sig = [obj methodSignatureForSelector:s];
    if (!sig || [sig numberOfArguments] != 2) return nil;                      // 只调无参方法
    if ([sig methodReturnLength] && *sig.methodReturnType != '@') return nil;  // 只收对象返回值
    if (![obj respondsToSelector:s]) return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, s); } @catch (id e) { return nil; }
}

// 自适应单参调用：运行时读真实签名——参数是对象传对象、是整数传 objArg 的整数值（小端低字节，安全）；
// 签名不符（参数个数/返回类型不对）直接返回 nil，绝不盲调。用于 iconDataForVariant: /
// applicationProxyForIdentifier: / applicationIconForIdentifier: / generateIconImage: 等类型未知的私有方法。
static id WICallArg1(id obj, SEL s, id objArg) {
    if (!obj || !s || !objArg) return nil;
    NSMethodSignature *sg = [obj methodSignatureForSelector:s];
    if (!sg || [sg numberOfArguments] != 3 || *sg.methodReturnType != '@') return nil;
    if (![obj respondsToSelector:s]) return nil;
    @try {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sg];
        [inv setTarget:obj];
        [inv setSelector:s];
        const char t = *[sg getArgumentTypeAtIndex:2];
        if (t == '@') {
            [inv setArgument:&objArg atIndex:2];
        } else if (strchr("iIlLqQsScC", t)) {
            long v = (long)[objArg integerValue];
            [inv setArgument:&v atIndex:2];
        } else {
            return nil; // 浮点/结构体等其他类型：放弃，不猜
        }
        [inv invoke];
        void *ret = NULL;
        [inv getReturnValue:&ret];
        return (__bridge id)ret;
    } @catch (id e) { return nil; }
}
static NSString *WIStrSel(id obj, NSString *selName) {
    id v = WITrySel(obj, selName);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

static void WIInvalidatePill(NSString *bid); // 前向声明

// ---------- 跳转 App + 清零 ----------
// v1.2.3：iOS 16 SBApplicationController 没有 launchApplicationWithIdentifier:suspended:（日志实锤
//         "no launchApplicationWithIdentifier:suspended:"）→ 改 DYN 同款通道
//         LSApplicationWorkspace.defaultWorkspace openApplicationWithBundleID:（dump CoreServices.h:966）
// v1.2.4：openApplicationWithBundleID: 实测**同步阻塞调用线程约 10 秒**（日志 08:33:26 点击 →
//         08:33:36 launched，期间主线程完全卡死）→ 全部挪后台并发队列执行。
static void WILaunchAppBG(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return;

    // 路径1：LSApplicationWorkspace openApplicationWithBundleID:（返回 BOOL，验签后调用）
    id ws = WITrySel(NSClassFromString(@"LSApplicationWorkspace"), @"defaultWorkspace");
    if (ws) {
        SEL os = NSSelectorFromString(@"openApplicationWithBundleID:");
        NSMethodSignature *sg = [ws methodSignatureForSelector:os];
        if (sg && [sg numberOfArguments] == 3 && *[sg getArgumentTypeAtIndex:2] == '@') {
            @try {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sg];
                [inv setTarget:ws];
                [inv setSelector:os];
                [inv setArgument:&bid atIndex:2];
                [inv invoke];
                WILog(@"launched via LSApplicationWorkspace %@", bid);
                return;
            } @catch (id e) { WILog(@"workspace launch exception: %@", e); }
        } else {
            WILog(@"openApplicationWithBundleID: signature mismatch, fallback");
        }
    }

    // 兜底：老通道 SBApplicationController launchApplicationWithIdentifier:suspended:
    id ctrl = WITrySel(NSClassFromString(@"SBApplicationController"), @"sharedInstance");
    if (!ctrl) { WILog(@"no SBApplicationController"); return; }
    SEL launchSel = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if (![ctrl respondsToSelector:launchSel]) { WILog(@"no launchApplicationWithIdentifier:suspended: either, LAUNCH FAILED"); return; }
    @try {
        NSMethodSignature *sig = [ctrl methodSignatureForSelector:launchSel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:ctrl];
        [inv setSelector:launchSel];
        [inv setArgument:&bid atIndex:2];
        BOOL no = NO;
        [inv setArgument:&no atIndex:3];
        [inv invoke];
        WILog(@"launched via SBApplicationController %@", bid);
    } @catch (id e) { WILog(@"launch exception: %@", e); }
}

// 主线程入口：真正的拉起动作在后台队列跑（绝不阻塞主线程）
static void WILaunchApp(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return;
    NSString *b = [bid copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        WILaunchAppBG(b);
    });
}

// ---------- App 图标（v1.2.2 完全照 DYN 方法重写） ----------
// DYN 做法：收到通知时提前把图标取好缓存（_appicon ivar），视图 getter 里只有 addSubview 已有
// UIImageView，零重活。v1.2.1 崩在 leadingView getter（主线程 layout 中）现场调 LSApplicationProxy。
// 本版：主线程只读缓存；取图标全部在后台并发队列；带参私有方法全部经 WICallArg1 验签调用。
static UIImage *WIIconForBID(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return nil;
    return WIIconCache[bid];   // 主线程只读缓存，绝不现场取（v1.2.1 教训）
}

// 图标视图槽位登记：bid -> [UIImageView]，后台取到图标后主线程统一刷新
static NSMutableDictionary<NSString *, NSMutableArray<UIImageView *> *> *WIIconSlots = nil;
static NSMutableSet<NSString *> *WIFetching = nil;   // 在途去重（主线程访问）

// 把某个 UIImageView 登记到 bid 的槽位（主线程调用）
static void WIRegisterIconSlot(NSString *bid, UIImageView *iv) {
    if (!bid || !iv) return;
    NSMutableArray *arr = WIIconSlots[bid];
    if (!arr) { arr = [NSMutableArray array]; WIIconSlots[bid] = arr; }
    if (![arr containsObject:iv]) [arr addObject:iv];
}

// 单次同步取图标（只在后台并发队列调用）。v1.2.5 按运行时 dump 全部重核：
//   A. +UIApplication _applicationIconImageForBundleIdentifier:format:scale:（dump 实锤存在；
//      format/scale 类型未知 → 签名自适应，多组取值试到出图为止）
//   B. LSApplicationProxy applicationProxyForIdentifier: → iconDataForVariant:(单参版 dump 481 行)
//   C. LSApplicationProxy _LSRecord_resolve__iconFileNames → bundleURL 拼路径直接读文件（606 行）
//   D. SBIconController.iconModel → applicationIconForBundleIdentifier:（dump 31 行，v1.2.2 用错
//      成 applicationIconForIdentifier: 根本不存在）→ generateIconImage:/iconImage
//   注：iOS16 的 generateIconImageWithInfo: 是结构体参数（SBIconImageInfo，布局 dump 未给），
//       猜布局有 SB 崩溃风险 → 全程不用结构体路径。
// v1.2.7：SBApplicationIcon → generateIconImageWithInfo: 渲染。SBIconImageInfo 是结构体、
// 布局官方未给——运行时读真实 Type Encoding（如 {SBIconImageInfo=ddBQ}）逐字段自适应填充：
// 首个 double=图标尺寸 59、第二个 double=屏幕 scale、BOOL/char=0（precomposed）、
// 整型字段=variant 轮询 {0,2,4,1,3} 直到出图。字段全是标量数据，猜错最坏是 nil，无崩溃风险。
static UIImage *WIRenderIconFromAppIcon(id appIcon, NSString *bid) {
    if (!appIcon) return nil;
    SEL gsel = NSSelectorFromString(@"generateIconImageWithInfo:");
    if (![appIcon respondsToSelector:gsel]) {
        gsel = NSSelectorFromString(@"genericIconImageWithInfo:");
        if (![appIcon respondsToSelector:gsel]) {
            WILog(@"ICON render no-method bid=%@", bid);
            return nil;
        }
    }
    NSMethodSignature *sg = [appIcon methodSignatureForSelector:gsel];
    if (!sg || [sg numberOfArguments] < 3) return nil;
    const char *atype = [sg getArgumentTypeAtIndex:2];
    NSString *atypeStr = [NSString stringWithUTF8String:atype];
    if ([atype hasPrefix:@"@"]) { // 万一是对象参数（dump 显示 (id)），记下编码再放弃
        WILog(@"ICON render arg-is-object type=%@ bid=%@", atypeStr, bid);
        return nil;
    }
    NSUInteger size = 0, align = 0;
    NSGetSizeAndAlignment(atype, &size, &align);
    if (size == 0 || size > 128) {
        WILog(@"ICON render bad-size=%lu type=%@ bid=%@", (unsigned long)size, atypeStr, bid);
        return nil;
    }
    // 解析布局串 {Name=ddBQ} → 顶层标量字段序列 + 偏移
    char fields[32] = {0};
    NSUInteger offs[32] = {0};
    int nf = 0;
    const char *eq = strchr(atype, '=');
    if (eq) {
        int depth = 0;
        NSUInteger off = 0;
        const char *BRACES = "{}"; // 从字符串取字符，避免 char 字面量干扰括号统计
        for (const char *p = eq + 1; *p && *p != BRACES[1] && nf < 31; p++) {
            if (*p == BRACES[0]) { depth++; continue; }
            if (*p == BRACES[1]) { if (depth > 0) depth--; continue; }
            if (*p == '(') { while (*p && *p != ')') p++; if (!*p) break; continue; }
            if (depth > 0) continue; // 嵌套结构体字段跳过（SBIconImageInfo 预期全是标量）
            NSUInteger fs = 0, fa = 0;
            char ft[2] = { *p, 0 };
            NSGetSizeAndAlignment(ft, &fs, &fa);
            if (fa > 1) off = (off + fa - 1) & ~(fa - 1);
            fields[nf] = *p;
            offs[nf] = off;
            nf++;
            off += fs;
        }
    }
    NSUInteger firstDOff = NSUIntegerMax, secondDOff = NSUIntegerMax, intOff = NSUIntegerMax;
    NSUInteger intSize = 8;
    int dSeen = 0;
    for (int i = 0; i < nf; i++) {
        char c = fields[i];
        if ((c == 'd' || c == 'f') && dSeen == 0) { firstDOff = offs[i]; dSeen++; }
        else if ((c == 'd' || c == 'f') && dSeen == 1) { secondDOff = offs[i]; dSeen++; }
        else if (strchr("iIlLqQsScC", c) && intOff == NSUIntegerMax) {
            NSUInteger fs = 0, fa = 0;
            char ft[2] = { c, 0 };
            NSGetSizeAndAlignment(ft, &fs, &fa);
            intOff = offs[i];
            intSize = fs ? fs : 8;
        }
    }
    WILog(@"ICON render type=%@ fields=%.*s bid=%@", atypeStr, nf, fields, bid);
    void *buf = calloc(1, size);
    UIImage *result = nil;
    const long variants[5] = {0, 2, 4, 1, 3};
    for (int v = 0; v < 5 && !result; v++) {
        memset(buf, 0, size);
        if (firstDOff != NSUIntegerMax) { double dv = 59.0; memcpy((char *)buf + firstDOff, &dv, sizeof(double)); }
        if (secondDOff != NSUIntegerMax) { double dv = [UIScreen mainScreen].scale; memcpy((char *)buf + secondDOff, &dv, sizeof(double)); }
        if (intOff != NSUIntegerMax) { long lv = variants[v]; memcpy((char *)buf + intOff, &lv, intSize); }
        @try {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sg];
            [inv setTarget:appIcon];
            [inv setSelector:gsel];
            [inv setArgument:buf atIndex:2];
            [inv invoke];
            void *ret = NULL;
            [inv getReturnValue:&ret];
            id r = (__bridge id)ret;
            if ([r isKindOfClass:[UIImage class]]) {
                result = r;
                WILog(@"ICON render ok variant=%ld bid=%@", variants[v], bid);
            }
        } @catch (id e) { break; }
    }
    free(buf);
    if (!result) WILog(@"ICON render all-variants-nil bid=%@", bid);
    return result;
}

//   每条路径单独打点（一次/每App，后台线程），失败能直接看出死在哪。
static UIImage *WIFetchIconSync(NSString *bid) {
    UIImage *img = nil;

    // A. UIApplication _applicationIconImageForBundleIdentifier:format:scale:
    //    v1.2.5 只查了类方法 responds（no-respond）→ v1.2.6 类/实例(sharedApplication)都试
    {
        Class uc = NSClassFromString(@"UIApplication");
        SEL s1 = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
        id appInst = nil;
        @try { if (uc) appInst = ((id(*)(id, SEL))objc_msgSend)(uc, @selector(sharedApplication)); } @catch (id e) {}
        id targets[2] = { uc, appInst };
        const char *tnames[2] = { "class", "inst" };
        BOOL responded = NO;
        for (int t = 0; t < 2 && !img; t++) {
            id tgt = targets[t];
            if (!tgt || ![tgt respondsToSelector:s1]) continue;
            responded = YES;
            NSMethodSignature *sg = [tgt methodSignatureForSelector:s1];
            if (sg && [sg numberOfArguments] == 5 && *sg.methodReturnType == '@') {
                const long fmts[3] = {0, 1, 2};
                const double scales[2] = {2.0, 3.0};
                for (int fi = 0; fi < 3 && !img; fi++) {
                    for (int si = 0; si < 2 && !img; si++) {
                        @try {
                            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sg];
                            [inv setTarget:tgt];
                            [inv setSelector:s1];
                            [inv setArgument:&bid atIndex:2];
                            for (NSUInteger ai = 3; ai <= 4; ai++) {
                                const char ty = *[sg getArgumentTypeAtIndex:ai];
                                if (ty == '@') { id o = (ai == 3) ? @(fmts[fi]) : @(scales[si]); [inv setArgument:&o atIndex:ai]; }
                                else if (ty == 'd' || ty == 'f') { double v = (ai == 3) ? (double)fmts[fi] : scales[si]; [inv setArgument:&v atIndex:ai]; }
                                else if (strchr("iIlLqQsScC", ty)) { long v = (ai == 3) ? fmts[fi] : (long)scales[si]; [inv setArgument:&v atIndex:ai]; }
                            }
                            [inv invoke];
                            void *ret = NULL;
                            [inv getReturnValue:&ret];
                            id r = (__bridge id)ret;
                            if ([r isKindOfClass:[UIImage class]]) {
                                img = r;
                                WILog(@"ICON pathA ok target=%s fmt=%ld scale=%.1f bid=%@", tnames[t], (long)fmts[fi], scales[si], bid);
                            }
                        } @catch (id e) { WILog(@"ICON pathA exc bid=%@", bid); }
                    }
                }
            }
        }
        if (!img) WILog(@"ICON pathA miss responded=%d bid=%@", responded, bid);
    }

    // B. LSApplicationProxy → iconDataForVariant:
    if (!img) {
        Class pc = NSClassFromString(@"LSApplicationProxy");
        id proxy = WICallArg1(pc, NSSelectorFromString(@"applicationProxyForIdentifier:"), bid);
        if (!proxy) proxy = WICallArg1(pc, NSSelectorFromString(@"applicationProxyForBundleIdentifier:"), bid);
        if (proxy) {
            NSData *data = WICallArg1(proxy, NSSelectorFromString(@"iconDataForVariant:"), @1);
            if (![data isKindOfClass:[NSData class]]) data = WICallArg1(proxy, NSSelectorFromString(@"iconDataForVariant:withOptions:"), @1);
            if (![data isKindOfClass:[NSData class]]) data = WICallArg1(proxy, NSSelectorFromString(@"iconDataForVariant:"), @0);
            if (![data isKindOfClass:[NSData class]]) data = WITrySel(proxy, @"bestIconData");
            if ([data isKindOfClass:[NSData class]]) {
                img = [UIImage imageWithData:data];
                if (img) {
                    WILog(@"ICON pathB ok len=%lu bid=%@", (unsigned long)[data length], bid);
                } else {
                    // 诊断：data 拿到了但解不成图——看长度和头部魔数判断数据格式
                    NSUInteger len = [data length];
                    NSMutableString *hex = [NSMutableString string];
                    const unsigned char *bytes = (const unsigned char *)[data bytes];
                    for (NSUInteger i = 0; i < len && i < 8; i++) [hex appendFormat:@"%02x", bytes[i]];
                    WILog(@"ICON pathB data-not-image len=%lu head=%@ bid=%@", (unsigned long)len, hex, bid);
                }
            } else {
                WILog(@"ICON pathB no-data bid=%@", bid);
            }
        } else {
            WILog(@"ICON pathB no-proxy bid=%@", bid);
        }
    }

    // C. LSApplicationProxy → 图标文件名 → bundleURL 直接读文件
    //    v1.2.5 no-names：只试了私有 _LSRecord_resolve__ 版 → v1.2.6 先试公开 iconFileNames
    //    （dump CoreServices.h:1629）+ _iconFileNames + Info.plist CFBundleIconFiles 兜底
    if (!img) {
        Class pc = NSClassFromString(@"LSApplicationProxy");
        id proxy = WICallArg1(pc, NSSelectorFromString(@"applicationProxyForIdentifier:"), bid);
        if (proxy) {
            NSArray *names = nil;
            NSString *via = nil;
            for (NSString *selName in @[@"iconFileNames", @"_iconFileNames", @"_LSRecord_resolve__iconFileNames"]) {
                id r = WITrySel(proxy, selName);
                if ([r isKindOfClass:[NSArray class]] && [r count]) { names = r; via = selName; break; }
            }
            if (!names) {
                id info = WITrySel(proxy, @"infoDictionary");
                id icons = nil;
                if ([info isKindOfClass:[NSDictionary class]]) {
                    icons = info[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"];
                    if (![icons isKindOfClass:[NSArray class]]) icons = info[@"CFBundleIconFiles"];
                }
                if ([icons isKindOfClass:[NSArray class]] && [icons count]) { names = icons; via = @"Info.plist"; }
            }
            NSURL *bundleURL = WITrySel(proxy, @"bundleURL");
            if (names && [bundleURL isKindOfClass:[NSURL class]]) {
                NSString *bundlePath = bundleURL.path;
                // 候选文件名：原名 + 常见尺寸后缀变体（iconFileNames 常给无后缀基名如 AppIcon60x60）
                for (NSInteger i = (NSInteger)[names count] - 1; i >= 0 && !img; i--) {
                    NSString *nm = names[i];
                    if (![nm isKindOfClass:[NSString class]]) continue;
                    NSString *base = [nm stringByDeletingPathExtension];
                    NSString *ext = [nm pathExtension];
                    if (![ext length]) ext = @"png";
                    NSString *cands[6] = { nm,
                                           [NSString stringWithFormat:@"%@@3x.%@", base, ext],
                                           [NSString stringWithFormat:@"%@@2x.%@", base, ext],
                                           [NSString stringWithFormat:@"%@.%@", base, ext],
                                           [NSString stringWithFormat:@"%@@2x~iphone.%@", base, ext],
                                           [NSString stringWithFormat:@"%@~iphone.%@", base, ext] };
                    for (int c = 0; c < 6 && !img; c++) {
                        if (!cands[c]) continue;
                        UIImage *cand = [UIImage imageWithContentsOfFile:[bundlePath stringByAppendingPathComponent:cands[c]]];
                        if (cand) { img = cand; WILog(@"ICON pathC ok via=%@ file=%@ bid=%@", via, cands[c], bid); }
                    }
                }
                // 最后兜底：直接枚举 bundle 目录找 AppIcon*.png
                if (!img) {
                    NSArray *dir = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:bundlePath error:nil];
                    for (NSString *f in dir) {
                        if (![f hasPrefix:@"AppIcon"] || ![f hasSuffix:@"png"]) continue;
                        UIImage *cand = [UIImage imageWithContentsOfFile:[bundlePath stringByAppendingPathComponent:f]];
                        if (cand) { img = cand; WILog(@"ICON pathC ok dir-scan file=%@ bid=%@", f, bid); break; }
                    }
                }
                if (!img) WILog(@"ICON pathC files-not-readable via=%@ bid=%@", via, bid);
            } else {
                WILog(@"ICON pathC no-names(or url) bid=%@", bid);
            }
        }
    }

    // D. SBIconController → iconModel（KVC 直取 _iconModel ivar）→ applicationIconForBundleIdentifier:
    //    → generateIconImageWithInfo: 渲染（v1.2.7：链路 v1.2.6 已实测拿到 SBApplicationIcon，补上渲染）
    if (!img) {
        Class icc = NSClassFromString(@"SBIconController");
        id ic = WITrySel(icc, @"sharedInstanceIfExists") ?: WITrySel(icc, @"sharedInstance");
        id model = nil;
        @try { model = [ic valueForKey:@"iconModel"]; } @catch (id e) {}
        if (model) {
            id appIcon = WICallArg1(model, NSSelectorFromString(@"applicationIconForBundleIdentifier:"), bid);
            if (appIcon) {
                UIImage *rendered = WIRenderIconFromAppIcon(appIcon, bid);
                if ([rendered isKindOfClass:[UIImage class]]) {
                    img = rendered;
                    WILog(@"ICON pathD ok bid=%@", bid);
                } else {
                    WILog(@"ICON pathD appIcon-no-image class=%@ bid=%@", NSStringFromClass([(id)appIcon class]), bid);
                }
            } else {
                WILog(@"ICON pathD no-icon-obj bid=%@", bid);
            }
        } else {
            WILog(@"ICON pathD no-model(KVC) bid=%@", bid);
        }
    }
    return [img isKindOfClass:[UIImage class]] ? img : nil;
}

// 异步预取入口（主线程调用，幂等）：后台取图标 → 主线程写缓存 + 刷新已存在的图标槽位
static void WIFetchIconAsync(NSString *bid) {
    if (!bid || [bid isEqualToString:@"unknown"]) return;
    if (WIIconCache[bid] || [WIFetching containsObject:bid]) return;
    [WIFetching addObject:bid];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *img = WIFetchIconSync(bid);
        dispatch_async(dispatch_get_main_queue(), ^{
            [WIFetching removeObject:bid];
            if (![img isKindOfClass:[UIImage class]]) {
                static NSMutableSet *WIFailedBIDs = nil;
                static dispatch_once_t once;
                dispatch_once(&once, ^{ WIFailedBIDs = [NSMutableSet set]; });
                if (![WIFailedBIDs containsObject:bid]) {
                    [WIFailedBIDs addObject:bid];
                    WILog(@"ICON FAILED all paths bid=%@", bid);
                }
                return;
            }
            WIIconCache[bid] = img;
            WILog(@"ICON ok (async) bid=%@", bid);
            // 刷新已存在的图标槽位（药丸/leading 里的 UIImageView），顺带隐藏蓝点占位
            NSMutableArray *arr = WIIconSlots[bid];
            for (UIImageView *iv in arr) {
                if (![iv isKindOfClass:[UIImageView class]]) continue;
                iv.image = img;
                for (UIView *sib in iv.superview.subviews)
                    if (sib.tag == 102) sib.hidden = YES;
            }
        });
    });
}

// ---------- 药丸视图（图标 + 计数；点击由框架 handleElementViewEvent 承接，勿加手势） ----------
static char kWILeadingKey;  // 元素 -> leading（图标）视图
static char kWITrailingKey; // 元素 -> trailing（计数）视图

// leading：来源 App 图标（32x32；图标未取到时蓝点占位，后台取到后自动替换——v1.2.2 槽位机制）
static UIView *WIBuildIconView(NSString *bid) {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 32, 32)];
    container.backgroundColor = [UIColor clearColor];
    container.clipsToBounds = YES;
    // UIImageView 恒建（tag=101，槽位登记）：getter 零重活，图标后台到位后由 WIFetchIconAsync 刷图
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(4, 4, 24, 24)];
    iv.image = WIIconForBID(bid);      // 只读缓存
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.layer.cornerRadius = 5.5;
    iv.clipsToBounds = YES;
    iv.tag = 101;
    [container addSubview:iv];
    WIRegisterIconSlot(bid, iv);
    if (!iv.image) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(11, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        dot.tag = 102;                 // 占位蓝点，图标到位后隐藏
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
    // UIImageView 恒建（tag=101，槽位登记）：getter 零重活，图标后台到位后自动刷图（v1.2.2）
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(x, 6, 20, 20)];
    iv.image = WIIconForBID(bid);      // 只读缓存
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.layer.cornerRadius = 5;
    iv.clipsToBounds = YES;
    iv.tag = 101;
    [container addSubview:iv];
    WIRegisterIconSlot(bid, iv);
    if (!iv.image) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(x, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        dot.clipsToBounds = YES;
        dot.tag = 102;                 // 占位蓝点，图标到位后隐藏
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

// ---------- 前台 App 监听 ----------
// v1.2.5 删除 KVO frontmostApplication 全套（v1.2.1 挪迟装配/v1.2.3 改抑制通道都试过）：
// iOS16 SBApplicationController 无此属性，KVO 永不触发（日志零条 FRONT changed），纯死代码。
// "打开 App 下岛"已由 shouldSuppressElementWhilePresentingAppWithBundleId: 原生通道承担。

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

            WIFetchIconAsync(bid); // v1.2.2：注册前兜底预取（幂等，NOTIF 时已取过则直接跳过）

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

// SB-ready 闸门等待（静态递归替代 block 自捕获，无 retain cycle；最多等 60s）
static void WIRegisterWhenReady(NSString *bid, int retries) {
    if (WISBReady) { WIRegisterPill(bid); return; }
    if (retries >= 12) { WILog(@"SB never became ready, drop pill bid=%@", bid); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WIRegisterWhenReady(bid, retries + 1); });
}

// ---------- v1.2.5：事件驱动上屏冲刷 ----------
// 原生 alert 岛收起的瞬间（setLayoutMode mode=0 reason=4，非我们的元素）触发：
// 把所有"有计数但还没注册"的 App 立刻注册上屏。WIRegisterPill 幂等（有 assertion 直接跳过），
// 和兜底定时器谁先到都一样，不会重复。
static void WIFlushPendingPills(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!WISBReady) return;
        for (NSString *bid in WICounts) {
            if ([WICounts[bid] integerValue] >= 1 && !WIAssertions[bid]) {
                WILog(@"FLUSH on alert-collapse bid=%@", bid);
                WIRegisterPill(bid);
            }
        }
    });
}

// v1.2.6：v1.2.5 的"我们自己原型元素 setLayoutMode mode=0 reason=4"信号实测无效——
// 原生 alert 是另一个类（SAUIAlertingAssertion 驱动），它的收起根本不经过我们 hook 的方法
// （日志零条 FLUSH，所有 REGISTERED 都是 6s 兜底）。改为直接 hook SAUIAlertingAssertion
// invalidateWithReason:（dump SystemAperture.h/SystemApertureUI.h：SAAssertion 基类有
// invalidateWithReason:，SAUIAlertingAssertion 是原生 alert 岛的断言类）——它失效即 alert 收起。
%hook SAUIAlertingAssertion
- (void)invalidateWithReason:(id)reason {
    %orig(reason);
    WILog(@"ALERT collapsed reason=%@", reason);
    WIFlushPendingPills();
}
%end

static void WIInvalidatePill(NSString *bid) {
    void (^work)(void) = ^{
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
        [WILastMode removeObjectForKey:bid];
        [WICounts removeObjectForKey:bid];
        WILog(@"INVALIDATED pill bid=%@", bid);
    };
    // v1.2.4：主线程同步执行——框架高频询问 suppression 时同一帧内状态即清零，天然防重复触发
    // （v1.2.3 异步版同帧连打 4 条 SUPPRESS-activate 才消费掉）；非主线程才转主队列
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

// v1.2.7：卡死复活——元素被压 mode=0 后 12s 仍未回 UP（如视频通话 PiP 期间注册的药丸被
// 框架挂起不再调度）→ 保留计数强制重注册，让框架重新走一遍呈现调度。
static void WIReviveCheck(NSString *bid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!WISBReady) return;
        id assertion = WIAssertions[bid];
        if (!assertion) return;                                  // 已被清（用户打开 App 等）
        NSNumber *last = WILastMode[bid];
        if (last && [last integerValue] != 0) return;            // 已恢复 UP
        if ([WICounts[bid] integerValue] < 1) return;            // 无计数不复活
        WILog(@"REVIVE stuck pill bid=%@ (12s still DOWN)", bid);
        [WIAssertions removeObjectForKey:bid];
        [WIElements removeObjectForKey:bid];
        [WIPillViews removeObjectForKey:bid];                    // 计数保留
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WIRegisterPill(bid); });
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
// v1.2.7：日志实锤 alert 收起瞬间 = 我们元素 DOWN→UP 配对（alert 压制我们元素，收起即回归）
// → UP(mode=2 r=1) 也触发 flush；DOWN 记录 + 12s 复活检查；其余组合去重打点（找 alert 元素本尊信号）
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    @try {
        NSString *bid = WIBidOf(self);
        if (bid) {
            WILastMode[bid] = @(mode);
            if (mode == 2 && reason == 1) {
                WILog(@"NATIVE-EL pill UP bid=%@", bid);
                WIFlushPendingPills();   // alert 收起/元素回归 → 待注册的常驻立刻上屏
            } else if (mode == 0 && reason == 4) {
                WILog(@"NATIVE-EL pill DOWN bid=%@", bid);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ WIReviveCheck(bid); });
            } else {
                NSString *k = [NSString stringWithFormat:@"%lld:%lld", mode, reason];
                if (![WIKnownModeReasons containsObject:k]) {
                    [WIKnownModeReasons addObject:k];
                    WILog(@"NATIVE-EL mode=%lld reason=%lld bid=%@ class=%@", mode, reason, bid, NSStringFromClass([(id)self class]));
                }
            }
            return;
        }
        // 非我们元素（可能是原生 alert 元素，同类不同 bid）——未知组合去重记录
        NSString *k = [NSString stringWithFormat:@"%lld:%lld", mode, reason];
        if (![WIKnownModeReasons containsObject:k]) {
            [WIKnownModeReasons addObject:k];
            WILog(@"NATIVE-OTHER mode=%lld reason=%lld class=%@", mode, reason, NSStringFromClass([(id)self class]));
        }
    } @catch (id e) {}
}

// 药丸（最小态）视图：图标 + 计数（直接返回自己的紧凑视图，v1.1.0 实测药丸由 leading+trailing 拼成）
// 注意：本 getter 每帧布局都会被调（日志实测每秒几十次），里面严禁做日志/IO/系统调用
- (id)minimalView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;

    UIView *v = WIPillViews[bid];
    if (!v) {
        v = WIBuildPillView(bid);
        WIPillViews[bid] = v;
    }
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
    // v1.2.7：区分两种"呈现"——①用户打开 App（药丸当前可见 mode=2）→ 清计数下岛；
    // ②视频通话 PiP 等后台呈现（药丸还没 UP 或已被压 mode≠2）→ 只返回 YES 让框架隐藏，
    //   不清计数（v1.2.6 实机：微信视频通话期间注册的药丸被一压就 invalidate，通话结束
    //   药丸永远回不来）。呈现结束框架自动解除抑制，药丸自己回来。
    NSString *mine = WIBidOf(self);
    if (!mine || ![bid isKindOfClass:[NSString class]]) return NO;
    if ([bid isEqualToString:mine]) {
        NSNumber *last = WILastMode[mine];
        BOOL visible = last && [last integerValue] == 2;
        if (visible && WIAssertions[mine]) {
            WILog(@"SUPPRESS-activate(user-open) bid=%@ -> invalidate", mine);
            WIInvalidatePill(mine);
        }
        return YES;
    }
    return NO; // 其他 App 前台不抑制我们的药丸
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

        // v1.2.2：收到通知立刻后台预取图标（DYN 同款时机——视图 getter 零重活的前提）
        WIFetchIconAsync(bid);

        if (WIAssertions[bid]) {
            dispatch_async(dispatch_get_main_queue(), ^{ WIUpdatePill(bid); });
            return;
        }

        // v1.2.5：常驻上屏改事件驱动——原生 alert 岛收起（非我们元素收到 setLayoutMode mode=0
        // reason=4，setLayoutMode hook 里触发 WIFlushPendingPills）即上屏，不再死等固定秒数。
        // 这里的定时器只作兜底（alert 收起事件丢失/通知未弹 banner 时最多等 kWIDelayKey 秒，默认 6s）。
        NSNumber *d = [[NSUserDefaults standardUserDefaults] objectForKey:kWIDelayKey];
        NSTimeInterval delay = d ? [d doubleValue] : 6.0;
        if (delay < 1.0) delay = 1.0;

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ WIRegisterWhenReady(bid, 0); });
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
    // v1.2.1：SB 完全启动后才装配 KVO / 放行注册（v1.2.0 在 %ctor 极早期装配实测引发启动挂死）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WISBReady = YES;
        WILog(@"SB ready gate OPEN");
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
        // v1.2.5：不再逐次打日志（respring 后固定打 6+ 条全是 bid=null 的噪音）；bid 命中才记
        if (bid.length) {
            WILog(@"SCENE activated bid=%@", bid);
            WIInvalidatePill(bid);
        }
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
    WIIconSlots  = [NSMutableDictionary dictionary];
    WIFetching   = [NSMutableSet set];
    WILastMode   = [NSMutableDictionary dictionary];
    WIKnownModeReasons = [NSMutableSet set];
    WILog(@"=== NotificationIslandPersist v1.2.7 loaded, springboard pid=%d ===", getpid());
}

// NotificationIslandPersist v1.2.130（正式版：僵尸药丸竞态修复 + logging 热生效；QQ/Soul 探针已删）
// 所有通知在原生灵动岛显示结束后，续命为常驻小药丸（左 App 图标 + 右未读计数）；点击跳 App；
// 打开对应 App 即下屏。注入目标：com.apple.springboard（**iOS 16 only**，版本闸门见文件尾 %ctor）
//
// v1.2.75+ 横屏常驻副岛（老板定版）：横屏时原生 aperture 不渲染我们的常驻岛（系统行为）
// → 自建小窗口补一个"副岛"：只显示 App 图标、位置=竖屏副岛那一点的屏幕物理坐标（不搬位）、
// 图标跟随横屏方向转 ±90°；点击=跳 App+下岛，与竖屏完全一致。方向源 SpringBoard.
// _frontMostAppOrientation、触发源 noteInterfaceOrientationChanged:（SOISM 全套实锤移植）。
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
#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>   // v1.2.134：M 档 CAShapeLayer mask（Makefile 同步加 QuartzCore）
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>
#include <math.h>
#include <os/lock.h>
#include <pthread.h>   // v1.2.124：状态锁（PTHREAD_MUTEX_INITIALIZER / pthread_mutex_lock）——Logos 环境不自动带入，必须显式导入
#include <fcntl.h>     // v1.2.128：open/O_RDONLY（prefs plist vnode 监听；iOS SDK 无 O_EVPONLY，那是 macOS 专有）

#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
#pragma clang diagnostic ignored "-Wundeclared-selector"

// v1.2.93：版本号单一来源 —— 发版时同步改这里 + control 的 Version 两处即可（启动日志引用本宏，
// 避免出现"control 已是新版、日志仍打旧版号"的排查误导）
#define WI_VERSION @"1.2.134"

// ---------- v1.2.124 全量优化总览（老板指令：探针全删 / 日志受门控 / 热路径精确命中 / 鲁棒性） ----------
// ① 探针整体删除：v1.2.116~123 缝隙探针（PROBE-OUTSETS / PROBE-GEOM2 / WIProbeGeomNow /
//    WISetupOutsetsProbe）使命完成即删；preferredEdgeOutsets... 不再被 hook，框架回落
//    原生实现（123 起已是纯只读，删除行为零变化）。机理结论存档见下方"缝隙存档"注释块。
//    ⚠️ 本条描述的是 124 的历史状态：132 曾为 D 档重新实现该方法，133 实机证伪后已再次删除
//    （元素层 outsets 对药丸总宽零影响；134 起改走元素级 R / M 两档，见下方）。
// ② 日志门控：WILog 首行 gate（WIPrefLogging 默认关）——关时零格式化零落盘；关掉后
//    全文件再无热路径打点（剩余 WILog 调用点全在事件路径：通知/注册/点击/转场）。
// ③ 热路径精确命中（每帧/每秒几十次被框架调的只有 4 处，其余全是事件点）：
//    · trailingView getter      —— 计数+显隐都没变 → 缓存键命中直接 return（v1.2.91）
//    · sizeThatFitsSize:...     —— mode!=2 提前 return，连 associated object 都省（v1.2.97）
//    · minimalView getter       —— WIBidOf + 登记表读，轻
//    · WILiveMode               —— SEL 解析一次 + respondsToSelector 结论类级缓存（124 新增）
//    · WITrailWidthForText      —— 单键缓存 → 11 槽无锁小表（124 新增）：计数文本空间只有
//      '0'-'9'+'●'，旧单键在两个 bid 交替时抖动 ⇒ 每帧重测 Core Text；新表按字符寻址，
//      多位数（10+）回落实时测量不污染表。良性竞态（同字符同值）无需加锁。
// ④ 鲁棒性：全部自维护状态容器统一一把 pthread 锁（WIStateLock/WIStateUnlock）——根因是
//    v1.2.19/40 实锤的跨线程字典读写安全模式（写方在通知线程、读方在布局线程）。
//    铁律：锁只包容器读写；持锁禁止调用会再取锁的函数（已逐点审计）；遍历一律快照后锁外处理。

// ---------- 诊断日志（固定真实路径，不依赖 /var/jb） ----------
// v1.2.4：文件 I/O 挪到专用串行后台队列——v1.2.3 实锤卡顿源：minimalView getter 每秒被布局调
// 几十次，旧版每条日志同步开文件→写→关文件全在主线程 → 掉帧。现在主线程只做字符串拼装。
// ---------- v1.2.128 总览（老板 10-25 实锤问题：点药丸/开 App 后药丸不消失，锁屏才消失） ----------
// 根因（全天 2421 行日志全量分析 + iOS16 dump 对照）：tap 处理器在同一主队列块里
//   "先 invalidate assertion、后立即执行原生 action 激活 App" → 框架的拆元素处理被
//   App 激活转场打断丢失 → 元素变僵尸（仍注册、仍可见、仍收点击）；而状态在 invalidate
//   当时已清空（WIAssertions[bid]=nil）→ 此后 SCENE-FOREGROUND 不再响（App 已前台）、
//   STALE-DEAD 检测需要视图条目（已清）——所有恢复路径失效，只有锁屏强制 aperture
//   整体重排才收得掉。实锤数据：53 次 tap 中 4 次僵尸（07:36:51-53 连点，soulapp），
//   121 次 SCENE-FOREGROUND 零僵尸，清理后自行复活 0 次（平时 invalidate 正常）。
// 修复：
//   A 竞态错峰：tap 块内 invalidate 后，激活挪到下一个 runloop turn（竖屏/横屏同款），
//     让框架先把拆元素处理完再进 App 转场。v1.2.21"先 invalidate 再 launch"铁律不变
//     （invalidate 仍主线程同步先行，launch 只晚一个 turn，比原来更不会撞）。
//   B 僵尸复查兜底：invalidate 时捕获 assertion + minimal 视图 + leading 视图快照，
//     挂一次性 1.5s 复查（dispatch_after 单次，事件驱动非轮询）；1.5s 后捕获视图仍
//     挂 window = 拆除失败 → 对原 assertion 补刀再 invalidate 一次；assertion 已被
//     作废但视图仍残留（另一种失败形态）→ 直接摘除我们自己的视图对象。捕获式设计：
//     期间来了新通知重新注册（表里换了新 assertion）时只清旧僵尸，绝不误杀新药丸。
//     正常拆除路径零日志（健康 tap 不刷屏）；异常才打 ZOMBIE-PILL，自带诊断数据。
//   附带修（日志谎言）：INVALIDATED 两行日志原先打在 respondsToSelector 判断之外——
//     invalidation 实际没发出去也打日志（v1.2.128 前的排查不能全信它）。现按实际发送
//     结果分流：INVALIDATED（已发）/ INVALIDATE-SKIP（选择器缺失未发）。
//   附带做（老板 10-25 要求"日志开关必须生效"）：logging 等标量 pref 热生效——
//     vnode dispatch source 事件驱动监听 prefs plist（cfprefsd 原子替换写盘 → 旧
//     inode 收 EV_RENAME → 取消旧源按路径重开；EV_WRITE/EV_ATTRIB → 重读）。
//     零轮询零定时器。⚠️ 只重读变量、零视图操作——v1.2.38 下线的"整套热刷新"含拆药丸
//     联动（Star Demo 回退根因），本次刻意不碰任何视图，故安全。白名单重建沿用
//     WIReadPrefs 内的状态锁；装载期装一次，plist 不存在（从未保存过设置）则不装。

// v1.2.25：日志开关（设置页，默认关）——WILog 首行 gate，关时零格式化零落盘。
static BOOL WIPrefEnabled = YES; // 设置页全局（完整状态区在通知入口前，WILog 需要前置这两个 BOOL）
static BOOL WIPrefLogging = NO;
static BOOL WIPrefShowCount = YES;    // v1.2.36 药丸显示消息数量（默认开，关=只显示图标；v1.2.39 只管主岛，副岛永远无计数）
static BOOL WIPrefShowOnLockscreen = YES; // v1.2.45 锁屏显示常驻（默认开=现状；关=锁屏不显示，给不需要的人）
static BOOL WIPrefShowInLandscape = YES;  // v1.2.75 横屏常驻副岛（默认开；关=横屏什么都不显示=旧行为）
// ---------- v1.2.134：D(padding) + R(入口收宽) + M(mask 裁右边) 三个独立开关 ----------
// 目标几何（老板 18:08 定档）：内侧（挖孔↔图标 / 挖孔↔数字）恒为原生自适应镜像，
//   永不随数值变；只有「数字右边缘 → 药丸右边缘」由 gapDPad 控制（7 长 / 6 中 / 2 最短）。
// ⛔ 已封死的三条路（别再从零试）：
//   132 元素层 preferredEdgeOutsets / sizeThatFits → 药丸总宽恒 185 纹丝不动；
//   133 W 在 layoutSubviews 末尾收 self.frame → 永久布局脏循环 ⇒ SpringBoard highwater
//        被 jetsam 杀（JetsamEvent-2026-11-10-185716/185801 实锤），且子视图早已摆完、rightGap 变负；
//   133 S 收 sensorRegionSize → 几何达标但整岛单例居中收缩，锁屏解锁图标被裁一半。
// ⇒ 老板 19:13 定调「只能改右边、不能改左边」。本版只做元素级、只收右边缘、零布局循环：
//   D = padding swizzle（基础层；单开 = 131 零和换边对照）
//   R = 判空 swizzle SAUIElementView -setFrame:/-setBounds:，在框架设值入口把 width
//       绝对赋值成 W0-delta ⇒ 框架拿收窄后的 bounds 自己摆 trailing，无事后覆盖、无拉锯，
//       origin.x 不动 ⇒ 左边缘与左图标完全不动
//   M = padding 返回 origPad（数字恒在原生 161.33）+ layer mask 把右边缘裁到 x+tw+pad
//       ⇒ 完全不碰 frame/bounds/任何子视图 frame，纯视觉裁剪、零布局触发
// 两档几何都满足：数字 x = W0-origPad-tw = 161.33 恒为原生贴挖孔位，右留白 = pad。
// R/M 互斥（同时开只让 R 生效）；两档各自独立开关，一版装机分别测。
static BOOL   WIPrefGapD = NO;
static BOOL   WIPrefGapR = NO;
static BOOL   WIPrefGapM = NO;
static double WIGapDPad     = 6.0;     // 右侧留白 pt（默认 6；可自由填 0~12）
static double WIGapOrigPad  = 13.67;   // 原生同心 padding，运行时由 swizzle 刷新（只认 12~15）
static int    WIGapLogBudget = 0;      // 诊断日志预算：每次 prefs 重载补 60 条，防布局热路径刷屏

// R/M 任一开启即让 padding swizzle 工作；只开 D 保留零和换边对照；全关 = v1.2.130。
static BOOL WIGapPaddingActive(void) { return WIPrefGapD || WIPrefGapR || WIPrefGapM; }
// 收窄量：origPad - pad，钳到 0~12（pad 已在 prefs 钳 0~12，origPad 运行时实测 ~13.67）
static double WIGapDelta(void) {
    double d = WIGapOrigPad - WIGapDPad;
    if (d < 0.0) d = 0.0;
    if (d > 12.0) d = 12.0;
    return d;
}
static BOOL WIGapMIsOn(void) { return WIPrefGapM && !WIPrefGapR; }   // R 优先，防双重收窄
static dispatch_queue_t WILogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.huhansibuxin.notifisland.log", DISPATCH_QUEUE_SERIAL); });
    return q;
}
static void WILog(NSString *fmt, ...) {
    if (!WIPrefLogging) return; // v1.2.25：日志开关（设置页，默认关）——关时零格式化零落盘
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    dispatch_async(WILogQueue(), ^{
        @try {
            // v1.2.97 优化：句柄常驻。旧版每条日志 = 2×fileExistsAtPath + attributesOfItemAtPath
            // + open + write + close（4 次 stat 系统调用 + 一次开关文件），老板开日志调试时全是白烧。
            // 现在：1 次 stat（兼作"文件被外部删除"探测，老板习惯 SSH rm 日志，句柄必须能自愈）+ 1 次 write。
            static NSFileHandle *sFH = nil;
            NSString *path = @"/var/mobile/Library/Logs/NotifIslandPersist.log";
            NSFileManager *fm = [NSFileManager defaultManager];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            if (!attrs) {                       // 文件不存在（首次 / 被外部 rm 掉）→ 重建并丢弃旧句柄
                [sFH closeFile];
                sFH = nil;
                NSString *dir = [path stringByDeletingLastPathComponent];
                if (![fm fileExistsAtPath:dir]) {
                    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                }
                [fm createFileAtPath:path contents:nil attributes:nil];
                attrs = [fm attributesOfItemAtPath:path error:nil];
            }
            if (!sFH) {
                sFH = [NSFileHandle fileHandleForWritingAtPath:path];
                if (sFH) [sFH seekToEndOfFile];
                if (!sFH) return;               // 连句柄都拿不到：本条放弃，下一条再试
            }
            // v1.2.40 语义保留：超 1MB 轮转（长期开日志防无限增长写爆盘）
            if ([attrs fileSize] > 1024 * 1024) {
                [sFH closeFile];
                sFH = nil;
                [fm removeItemAtPath:path error:nil];
                [fm createFileAtPath:path contents:nil attributes:nil];
                sFH = [NSFileHandle fileHandleForWritingAtPath:path];
                if (!sFH) return;
                [sFH seekToEndOfFile];
            }
            [sFH writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (id e) {}   // 单条写失败不影响后续（句柄恒不置 nil，交由下一次 stat 自愈）
    });
}

// v1.2.131：三档诊断都落在布局热路径（_paddingForView 每次布局调 2 次、layoutSubviews 每帧），
// 用限量预算防日志刷屏 / 1MB 轮转撑爆。关日志时首行直接 NO，零格式化零落盘。
// 每次切开关（WIReadPrefs）补满 60 条，足够看清"有没有命中、值是多少、有没有被改回去"。
static BOOL WIGapLogAllow(void) {
    if (!WIPrefLogging) return NO;
    if (WIGapLogBudget <= 0) return NO;
    WIGapLogBudget--;
    return YES;
}

static id WITrySel(id obj, NSString *selName);   // 前声明：定义在下方，部分助手函数提前复用

// v1.2.105：NCNotificationRequest / NCNotificationAction 编译期最小声明。
// 系统头里没有这两个私有类（dump 实锤真名），这里只声明用到的三个方法——
// 直连调用，不再用 NSInvocation/KVC/performSelector 绕路。
@interface NCNotificationAction : NSObject
- (id)actionRunner;
@end

@interface NCNotificationRequest : NSObject
- (NSString *)sectionIdentifier;
- (id)defaultAction;
@end

// ---------- 点按跳私聊：原生 NCNotificationAction 缓存 ----------
// 为什么必须缓存：系统没有"按 sectionID 查现存通知请求"的入口——
//   · notificationsLoadedForSectionIdentifier: 是"通知已加载"回调，实测恒回 0（1.2.103 实机）；
//   · NCNotificationStore 不存在；
//   · banner / alertQueue 只在展示期持有请求，而我们的常驻岛恰恰是在 banner 被系统收回之后才存在，
//     点按那一刻系统里已经没有可查对象。
// 所以在请求流经 NCNotificationDispatcher 时抓住 defaultAction（1.2.104 实测每次都拿到
// NCBulletinActionRunner），点按时用它执行——那就是原生点按本身。
//
// 开销：钩子只在"通知到达"事件触发（非每帧），每次仅「读 sectionIdentifier + 读 defaultAction
// + 加锁写一个字典槽」，无 IO、无主线程投递；点按时一次 NSInvocation（失败才走一行日志）。
static NSMutableDictionary<NSString *, id> *WIActions = nil;   // v1.2.105 sectionID -> NCNotificationAction
static os_unfair_lock WIActionsLock = OS_UNFAIR_LOCK_INIT;
static IMP WIOrigPostReq = NULL;
static BOOL WIReqHookDone = NO;

static void WICacheActionForRequest(id req) {
    @try {
        if (!req) return;
        NCNotificationRequest *r = (NCNotificationRequest *)req;
        NSString *sid = [r sectionIdentifier];
        if (![sid isKindOfClass:[NSString class]] || ![sid length]) return;
        id action = [r defaultAction];
        if (!action) return;
        NSString *k = [sid copy];
        os_unfair_lock_lock(&WIActionsLock);
        if (!WIActions) WIActions = [NSMutableDictionary dictionary];
        WIActions[k] = action;   // 强引用（runner 内部持有 bulletin+observer）；同 section 覆盖为最新
        os_unfair_lock_unlock(&WIActionsLock);
    } @catch (id e) {}
}

static id WICachedAction(NSString *sid) {
    if (![sid length]) return nil;
    os_unfair_lock_lock(&WIActionsLock);
    id a = WIActions[sid];
    os_unfair_lock_unlock(&WIActionsLock);
    return a;
}

// v1.2.106：抓取点收敛为唯一一个。
// 实机日志（1.2.105）实锤：三个候选里 postNotificationWithRequest: 与
// destination:willPresentNotificationRequest:suppressAlerts: 会跑，无 suppressAlerts 变体零命中。
// 而 NCNotificationRequest 不可变、defaultAction 在请求构造时即确定 → post 阶段已完整，
// 且 post 是覆盖所有投递场景的总漏斗（suppressAlerts 变体只在走到某 destination 时才触发）。
// 故只保留 post 一处，另两个钩子不再安装（连钩子都不装，彻底零冗余）。
static id WIHookPostReq(id self, SEL _cmd, id req) {
    WICacheActionForRequest(req);
    return WIOrigPostReq ? ((id (*)(id, SEL, id))WIOrigPostReq)(self, _cmd, req) : nil;
}

// 钩子安装：类存在才装，装成功一次即止。由 %ctor 与 _addBulletin: 双入口调用（事件驱动，无轮询）。
static void WISetupNCHooks(void) {
    if (WIReqHookDone) return;
    Class c = NSClassFromString(@"NCNotificationDispatcher");
    if (!c) return;
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"postNotificationWithRequest:"));
    if (!m) return;
    WIOrigPostReq = method_setImplementation(m, (IMP)WIHookPostReq);
    WIReqHookDone = (WIOrigPostReq != NULL);
    if (WIReqHookDone) WILog(@"NC hook installed (postNotificationWithRequest:)");
}

// 点按：用缓存的原生 action 执行 → 等同原生点按（App 收到通知响应自己跳对应会话）。
// YES = 已交给系统（调用方不要再冷启动 App）；NO = 没有可用 action（调用方回退 WILaunchApp）。
static BOOL WIActivateNativeNotification(NSString *bid) {
    if (![bid length]) return NO;
    @try {
        NCNotificationAction *action = (NCNotificationAction *)WICachedAction(bid);
        if (!action) { WILog(@"tap: no cached action bid=%@", bid); return NO; }
        id runner = [action actionRunner];
        if (!runner) { WILog(@"tap: no runner bid=%@ action=%@", bid, NSStringFromClass([action class])); return NO; }
        SEL runSel = NSSelectorFromString(@"executeAction:fromOrigin:endpoint:withParameters:completion:");
        if (![runner respondsToSelector:runSel]) {
            WILog(@"tap: runner lacks executeAction bid=%@ runner=%@", bid, NSStringFromClass([runner class]));
            return NO;
        }
        NSMethodSignature *sg = [runner methodSignatureForSelector:runSel];
        if (!sg) { WILog(@"tap: no signature bid=%@ runner=%@", bid, NSStringFromClass([runner class])); return NO; }
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sg];
        [inv setTarget:runner]; [inv setSelector:runSel];
        id origin = nil, endpoint = nil, params = nil, completion = nil;
        [inv setArgument:&action     atIndex:2];
        [inv setArgument:&origin     atIndex:3];
        [inv setArgument:&endpoint   atIndex:4];
        [inv setArgument:&params     atIndex:5];
        [inv setArgument:&completion atIndex:6];
        [inv invoke];
        WILog(@"tap: native action executed bid=%@ runner=%@", bid, NSStringFromClass([runner class]));
        return YES;
    } @catch (id e) {
        WILog(@"tap: native action failed bid=%@ err=%@", bid, e);
        return NO;
    }
}

// ---------- 全局状态（per-App） ----------
static char kWIOursKey;   // 标记"我们创建的元素" + 存 bundleID

// v1.2.124 鲁棒性：全部自维护状态容器统一一把 pthread 锁。
// 根因（v1.2.19/40 实锤的安全模式）：这些容器的写方散在通知线程（BBServer/NC hook，
// 线程不受控）与主线程，读方在框架布局线程（leadingView/trailingView/minimalView
// getter 每帧跑）——裸 NSMutableDictionary 跨线程读写 = 偶发 SIGSEGV/SIGBUS 安全模式。
// v1.2.40 当时只修了 setLayoutMode 一处，其余 getter/注册/清理/图标链路全是裸访问。
// 本版统一收口。铁律：锁只包"容器读写"本身；持锁期间禁止调用任何会再取锁的
// 函数（已逐点审计：锁内只允许 NSString/UIView/associated-object/objc_msgSend，
// 以及会自行取锁的下层函数一律在锁外调用）。
static pthread_mutex_t WIStateMx = PTHREAD_MUTEX_INITIALIZER;
static void WIStateLock(void)   { pthread_mutex_lock(&WIStateMx); }
static void WIStateUnlock(void) { pthread_mutex_unlock(&WIStateMx); }

static id WIApertureVC = nil;                                          // SBSystemApertureViewController
static NSMutableDictionary<NSString *, id> *WIElements = nil;          // bid -> element
static NSMutableDictionary<NSString *, id> *WIAssertions = nil;        // bid -> assertion
static NSMutableDictionary<NSString *, NSNumber *> *WICounts = nil;    // bid -> 未读计数
static NSMutableDictionary<NSString *, UIView *> *WIPillViews = nil;   // bid -> 药丸视图
static NSMutableDictionary<NSString *, UIImage *> *WIIconCache = nil;  // bid -> 图标缓存
static NSMutableDictionary<NSString *, NSNumber *> *WILastMode = nil;  // bid -> 我们元素最后的 layoutMode（2=药丸主岛 0=压缩副岛 3=大窗）
// v1.2.73：灵动岛卡片实测宽度（71 real 探针实锤 407x112：黑卡=框架卡片，转场参数只报
// 岛自身形态尺寸 37x37）。任何岛转场报大卡时更新；初值=实测值。
// v1.2.91：高度字段删除（只写不读的死变量；副岛假展开摆位只用宽度 WICardWidth）
static CGFloat WICardWidth = 407.0;
// ---------- 统一布局常量（v1.2.91：消灭散落魔数） ----------
static const CGFloat WI_PILL_H    = 32.0;   // 药丸/段高（minimal、leading、trailing 统一）
static const CGFloat WI_LAND_SIZE = 37.0;   // 横屏副岛窗口边长（= 原副岛小圆直径）
static const CGFloat WI_PANEL_W   = 430.0;  // 竖屏物理面板宽（横屏落点 clamp 边界）
static const CGFloat WI_PANEL_H   = 932.0;  // 竖屏物理面板高
// v1.2.92 原生灵动岛提权（老板定版）：承载 Live Activity（如高德导航）的 SBSystemApertureWindow
// 层级钉到不低于此值。= UIWindowLevelStatusBar(1000) + 100 —— 与我们横屏常驻岛 window 同款，
// SOISM 实锤"盖得住前台 App"。语义只升不降（系统本给更高层级则不动，避免压低引出新问题）。
static const CGFloat WI_ISLAND_LEVEL = 1100.0;
static BOOL WISBReady = NO;                                            // SB 启动稳定闸门
// v1.2.97 优化：上岛延迟改为"加载时读一次"的静态量。
// 旧实现（v1.2.8 起）在**每条通知**的注册入口都去问 `[NSUserDefaults standardUserDefaults]
// objectForKey:@"NotifIslandPersistDelay"` —— 但 ①设置页从来没有这个键，②roothide 下 SB 的
// standard 域看的是 rootfs 层空域、读不到我们 jbroot 里的 plist（本项目 v1.2.28-34 已实锤）→
// 那次查询恒返回 nil，纯属每条通知白付一次跨进程偏好查询。语义不变（默认 2.0）；
// 将来若要加档位，往 prefs plist 写 "delay"（数字）即可，注销生效。
static NSTimeInterval WIPrefDelay = 2.0;

static void WIMarkOurs(id el, NSString *bid) {
    objc_setAssociatedObject(el, &kWIOursKey, bid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static NSString *WIBidOf(id el) {
    return objc_getAssociatedObject(el, &kWIOursKey);
}
// v1.2.46：读框架元素自身的实时 layoutMode（dump 实锤原生 getter 读 _layoutMode ivar）。
// 视图 getter 的显隐判定一律用它，不碰我们自维护的 WILastMode 状态表——
// 状态表被清理/时序差半拍时 getter 会误判（v1.2.39-45 主岛数字消失的根因链）
static long long WILiveMode(id provider) {
    // v1.2.97 优化：SEL 只解析一次。本函数在**布局热路径**上（trailingView getter 每帧 2~3 次、
    // 转场回调各一次），旧版每次 NSSelectorFromString 都是一次运行时哈希查找，纯白烧。
    // 惰性赋值存在良性竞态（多线程同时算出的 SEL 恒相同），无需加锁。
    static SEL sel = NULL;
    if (!sel) sel = NSSelectorFromString(@"layoutMode");
    // v1.2.124 精确命中：respondsToSelector 的结论按类缓存。provider 恒为同一框架类
    // （SBPrototypeAdvancedActivityElementViewProvider，dump 实锤 layoutMode 存在），
    // 首查确认后直调——省掉 trailingView getter 每帧的哈希查找。良性竞态（结论恒同）。
    // 首查没有该方法的实例仍返回 -99 且不置位（下次继续查），语义与原版一致。
    static BOOL sHasLayoutMode = NO;
    if (!sHasLayoutMode) {
        if (![provider respondsToSelector:sel]) return -99; // 框架没给 → 按隐藏态处理，绝不误显示
        sHasLayoutMode = YES;
    }
    return ((long long (*)(id, SEL))objc_msgSend)(provider, sel);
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
static void WIUpdateLandscapeIsland(void);   // v1.2.75 横屏常驻副岛（前向声明：注册/下屏/旋转共用）
// v1.2.75：横屏岛当前展示的 App（定义在文件前部——WICleanupPill 下屏清理路径在横屏模块之前）
static NSString *WILandBid = nil;
static NSString *WILandSlotBid = nil;        // v1.2.91：同 WILandBid 前移（下屏清理路径要摘槽）
// v1.2.91 iOS16 闸门标志：%ctor 版本判定通过才置 YES。非 iOS16 时所有字典为空、
// 本标志为 NO，注册/通知入口直接零动作（与"裸 return 不初始化"双保险，防 iOS17 安全模式）。
static BOOL WIGateOpen = NO;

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
                WILog(@"LAUNCH-INVOKING via=LSApplicationWorkspace bid=%@", bid); // v1.2.21：invoke 前打点，崩了有迹可循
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
    WIStateLock(); UIImage *cachedIcon = WIIconCache[bid]; WIStateUnlock();   // v1.2.124：状态锁（布局线程也会读）
    return cachedIcon;   // 只读缓存，绝不现场取（v1.2.1 教训）
}

// 图标视图槽位登记：bid -> [UIImageView]，后台取到图标后主线程统一刷新
static NSMutableDictionary<NSString *, NSMutableArray<UIImageView *> *> *WIIconSlots = nil;
static NSMutableSet<NSString *> *WIFetching = nil;   // 在途去重（主线程访问）
static NSMutableSet<NSString *> *WIFailedBIDs = nil; // v1.2.24：图标获取失败名单（失败一次永久跳过，防每条消息重跑 LSApplicationProxy 全链路）
// v1.2.49：大窗信息卡内容源（BBServer 入库时登记，主线程读写；不清账，下一条到来即覆盖）
static NSMutableDictionary<NSString *, NSString *> *WILastMsg = nil;      // bid -> 最后一条消息内容
static NSMutableDictionary<NSString *, NSDate *> *WILastMsgTime = nil;   // bid -> 最后一条消息到达时间
static NSMutableDictionary<NSString *, NSString *> *WILastSender = nil;  // v1.2.56 bid -> 发送人（BBContent.title）

// 把某个 UIImageView 登记到 bid 的槽位（主线程调用）
static void WIRegisterIconSlot(NSString *bid, UIImageView *iv) {
    if (!bid || !iv) return;
    WIStateLock();   // v1.2.124：状态锁（WIBuildPillView 在布局线程调本函数）
    NSMutableArray *arr = WIIconSlots[bid];
    if (!arr) { arr = [NSMutableArray array]; WIIconSlots[bid] = arr; }
    if (![arr containsObject:iv]) [arr addObject:iv];
    WIStateUnlock();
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
    if (atype[0] == '@') { // 万一是对象参数（dump 显示 (id)），记下编码再放弃
        WILog(@"ICON render arg-is-object type=%@ bid=%@", atypeStr, bid);
        return nil;
    }
    NSUInteger size = 0, align = 0;
    NSGetSizeAndAlignment(atype, &size, &align);
    if (size == 0 || size > 128) {
        WILog(@"ICON render bad-size=%lu type=%@ bid=%@", (unsigned long)size, atypeStr, bid);
        return nil;
    }
    // 解析布局串 → 标量字段序列 + 偏移（嵌套结构体字段拍平收集）。
    // v1.2.25 修图标模糊根因：设备日志实锤编码 {SBIconImageInfo={CGSize=dd}dd}，旧解析
    // 循环条件 *p != '}' 在 CGSize 收括号处提前退出（日志 fields= 空），结构体全零传入
    // → generateIconImageWithInfo 只能返回默认低清图。修法：跳过 '{' 后的结构体名再收集，
    // 嵌套字段拍平（CGSize 的 w/h 正是要填的尺寸），已知布局填 size=75x75 + scale=屏幕倍数。
    char fields[32] = {0};
    NSUInteger offs[32] = {0};
    int nf = 0;
    const char *eq = strchr(atype, '=');
    if (eq) {
        int depth = 0;
        int skipName = 0;
        NSUInteger off = 0;
        for (const char *p = eq + 1; *p && nf < 31; p++) {
            char c = *p;
            if (c == '{') { depth++; skipName = 1; continue; }      // 进嵌套体：先跳过结构体名
            if (c == '}') { if (depth <= 0) break; depth--; continue; }
            if (c == '=') { skipName = 0; continue; }
            if (skipName) continue;
            if (c == '(') { while (*p && *p != ')') p++; if (!*p) break; continue; }
            if (c == ',') continue;
            NSUInteger fs = 0, fa = 0;
            char ft[2] = { c, 0 };
            NSGetSizeAndAlignment(ft, &fs, &fa);
            if (fa > 1) off = (off + fa - 1) & ~(fa - 1);
            fields[nf] = c;
            offs[nf] = off;
            nf++;
            off += fs;
        }
    }
    // 填值：拍平后前三个 double = w / h / scale（{CGSize=dd}dd 布局实锤）；整数型字段留给变体循环
    NSUInteger dOffs[3] = { NSUIntegerMax, NSUIntegerMax, NSUIntegerMax };
    NSUInteger intOff = NSUIntegerMax;
    NSUInteger intSize = 8;
    int dSeen = 0;
    for (int i = 0; i < nf; i++) {
        char c = fields[i];
        if ((c == 'd' || c == 'f') && dSeen < 3) { dOffs[dSeen++] = offs[i]; }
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
        double dv0 = 75.0; // 25pt@3x=75px：覆盖 leading 24pt / 药丸 20pt 最大消费点，只渲染一次
        if (dOffs[0] != NSUIntegerMax) memcpy((char *)buf + dOffs[0], &dv0, sizeof(double));
        if (dOffs[1] != NSUIntegerMax) memcpy((char *)buf + dOffs[1], &dv0, sizeof(double));
        if (dOffs[2] != NSUIntegerMax) { double sc = [UIScreen mainScreen].scale; memcpy((char *)buf + dOffs[2], &sc, sizeof(double)); }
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
                WILog(@"ICON render ok variant=%ld pt=%@ scale=%.0f px=%.0fx%.0f bid=%@",
                      variants[v], NSStringFromCGSize([(UIImage *)r size]), [(UIImage *)r scale],
                      [(UIImage *)r size].width * [(UIImage *)r scale], [(UIImage *)r size].height * [(UIImage *)r scale], bid);
            }
        } @catch (id e) { break; }
    }
    free(buf);
    if (!result) WILog(@"ICON render all-variants-nil bid=%@", bid);
    return result;
}

// v1.2.8：v1.2.7 实机日志定案——仅 pathD 命中（ICON pathD ok / render ok variant=0）。
// pathA（UIApplication 三参）双目标 no-respond、pathB 返回 23136 字节结构化数据非图片
//（头 05000000）、pathC 连 iconFileNames 都拿不到，三条死路全部删除。
// ⭐ v1.2.91：v1.2.28 的"通知附件头像"（头像 A 路 + WICircleCropImage）整体删除——老板实机
// 确认此路从未取到图，但每条通知都要走 primaryAttachment KVC + 主线程登记 + 可能作废缓存
// 重取，属纯空消 CPU。微信统一走下面的 App 图标路径（pathD = 唯一实机命中的路）。
static UIImage *WIFetchIconSync(NSString *bid) {
    UIImage *img = nil;

    // D. SBIconController → iconModel（KVC 直取 _iconModel ivar）→ applicationIconForBundleIdentifier:
    //    → generateIconImageWithInfo: 渲染（唯一实机命中的路径）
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
    // v1.2.124：入口三连判定（缓存已有/在递/失败过）合并收进一次状态锁——本函数会被
    // 通知线程（NC hook）与主线程同时调，裸读三个容器 = 跨线程隐患；合并后语义不变
    // （v1.2.24：失败过的 bid 不再重试，重试纯属烧 CPU，药丸有蓝点兜底）
    BOOL wiSkipFetch = NO;
    WIStateLock();
    if (WIIconCache[bid] || [WIFetching containsObject:bid] || [WIFailedBIDs containsObject:bid]) wiSkipFetch = YES;
    else [WIFetching addObject:bid];
    WIStateUnlock();
    if (wiSkipFetch) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *img = WIFetchIconSync(bid);
        dispatch_async(dispatch_get_main_queue(), ^{
            // v1.2.126：回写收进状态锁，1 lock / 1 unlock 平衡结构（v1.2.124 旧版是
            // 1 lock / 3 unlock 的分支互斥写法——运行时正确但静态不可验证，锁区间分析
            // 器的 depth 基准被污染 -2，把后面的漏网访问全掩盖了）。槽位数组**快照 copy**
            // 后锁外刷图（锁外直接遍历 = 清理路径 removeObjectForKey 时遍历中变异崩溃）。
            // 日志移到锁外（本来就与锁无关）。
            NSMutableArray *arr = nil;
            BOOL wiIconOk = NO, wiFirstFail = NO;
            WIStateLock();
            [WIFetching removeObject:bid];
            if ([img isKindOfClass:[UIImage class]]) {
                WIIconCache[bid] = img;
                arr = [WIIconSlots[bid] copy];
                wiIconOk = YES;
            } else if (![WIFailedBIDs containsObject:bid]) {
                [WIFailedBIDs addObject:bid];
                wiFirstFail = YES;
            }
            WIStateUnlock();
            if (!wiIconOk) {
                if (wiFirstFail) WILog(@"ICON FAILED all paths bid=%@", bid);
                return;
            }
            WILog(@"ICON ok (async) bid=%@", bid);
            // 刷新已存在的图标槽位（药丸/leading 里的 UIImageView），顺带隐藏蓝点占位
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
static char kWILeadingKey;  // 元素 -> leading 容器（v1.2.50 单实例复用）
static char kWITrailingKey; // 元素 -> trailing（计数）视图（v1.2.50 单实例复用，hidden+零宽表达无计数）
static char kWITrailCountKey; // v1.2.91：trailing label -> 已渲染的计数值（布局热路径去重缓存）
// v1.2.90：药丸态 leading 段宽 —— 框架经 sizeThatFitsSize:forProvidedView:inLayoutMode: 协商。
// v1.2.89 日志 174 次实锤：药丸态框架【只问 LEAD / TRAIL，minimal 零次】→ 药丸宽度就是这两段之和；
// 之前一直改 minimal 视图当然纹丝不动（"怎么改都不变窄"真凶）。原段宽 32（v1.2.51 复位值），
// 收窄到 26 = 图标 24 + 左右各 1pt。要整体更窄/更松，只动这一个数。
static const CGFloat WI_LEAD_PILL_W = 26.0;
static const CGFloat WI_LEAD_ICON_W = 24.0;   // 段内图标边长（保持不缩）

// ---------- 药丸两侧缝隙：机理与做法（v1.2.117~123 七轮探针实测定论） ----------
// 实测（window 坐标）：框架把 leading 容器放在距胶囊左缘 8pt、数字右缘距胶囊右缘 13.7pt。
// 整条视图链 clipsToBounds 全为 0（内容视图到元素视图都不裁）⇒ 我们自己的子视图往外溢不会被切。
// ⭐ 右边 13.7（老板 2026-10-24 定档：不管了，保持系统默认，要最简单/零 CPU 方案）：
//   七轮尝试全部证伪——transform（119）/段宽+6（120）/outsets 收紧（121，xin 只窄 4/qy
//   没动，框架部分采纳不可预测）/setFrame: 拦截（122，我们赋值路径能拦但框架摆放路径不走
//   UIView setFrame:，layer 直设/VC 层派发）。13.7 = 框架给 trailing label 的固定右 inset，
//   与胶囊宽无关（xin 185/qy 189 两种宽下都恒 13.7）；布局协商在 VC 层
//   （SAUILayoutSpecifyingElementViewController）。⚠️ 122 子类还引发大窗回归：转场期 sup
//   未拉宽（185）时按 185 算 targetX 把数字钉中间，123 已整个删除。
// ⭐ 左边（稳定生效，保留）：框架只重设**容器** frame，不动容器内子视图
//   ⇒ 图标在 leading 容器内偏移（WIPillIconFrame）是唯一活下来的缝隙手段。
static const CGFloat WI_ICON_SHIFT_LEFT   = 2.0;   // v1.2.123：老板定档"左边和最左边加宽 1pt"（3.0→2.0，缝隙 6→7pt）
// v1.2.121/122：WI_COUNT_SHIFT_RIGHT、WITrailCountLabel 子类均已删——右边缝隙老板定档放弃
// （保持系统默认，全部证伪过程见上方注释块）；WIUpdatePill 直刷上屏 trailing label 修计数竞态

// 药丸态图标在 leading 容器内的位置（唯一来源，创建/复位统一走这里）
static CGRect WIPillIconFrame(void) {
    return CGRectMake((WI_LEAD_PILL_W - WI_LEAD_ICON_W) / 2.0 - WI_ICON_SHIFT_LEFT, 4,
                      WI_LEAD_ICON_W, WI_LEAD_ICON_W);
}

// v1.2.51：bid -> leading 容器（与 WIPillViews 同构的登记表）——mode 切换时 setLayoutMode
// hook 事件驱动刷内容/复位 frame 用（v1.2.50 的 getter 惰性重建实锤失同步：框架收起时
// 不再调 getter，容器 frame 残留大窗全宽 → 药丸图标跑到最左边看不见，老板实锤）
static NSMutableDictionary<NSString *, UIView *> *WILeadViews = nil;

// leading 容器内容：v1.2.51 一次性装配（图标恒在 + 消息 label 恒在默认隐藏）——彻底废除
// v1.2.50 的"按 mode 换内容"（IMG_5862/5863 实锤三症状同根：框架收起/展开不保证再调
// getter，惰性重建永远慢半拍 → 容器 frame 残留全宽=药丸图标跑到最左看不见、旧内容残留=
// 双图标）。mode 差异只动 hidden/frame，由 setLayoutMode hook 事件驱动同步。
// 大窗布局（老板定版）：左上图标 + 右上计数(trailing 承担) + 下方整排消息；时间显示砍掉
//（老板 23:52 定档：展开时有时无不再排查，直接下线）
static void WIInstallLeadingContent(UIView *container, NSString *bid) {
    UIImageView *iv = [[UIImageView alloc] initWithFrame:WIPillIconFrame()];   // v1.2.119：含左移量
    iv.image = WIIconForBID(bid);      // 只读缓存
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.clipsToBounds = YES; // v1.2.39：圆角默认行为撤掉（老板实测定档方角），开关已下线
    iv.tag = 101;
    [container addSubview:iv];
    WIRegisterIconSlot(bid, iv);
    if (!iv.image) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake((WI_LEAD_PILL_W - 10.0) / 2.0, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        dot.tag = 102;                 // 占位蓝点，图标到位后隐藏
        [container addSubview:dot];
    }
    // 消息 label（大窗专用，药丸态隐藏；frame 由转场回调按真实卡尺寸摆放，先给合理兜底）
    UILabel *msgLb = [[UILabel alloc] initWithFrame:CGRectMake(33, 56, 315, 50)];
    msgLb.textColor = [UIColor whiteColor];
    msgLb.font = [UIFont systemFontOfSize:15];
    WIStateLock(); NSString *initMsg = WILastMsg[bid]; WIStateUnlock();   // v1.2.124：状态锁（本函数在布局线程）
    msgLb.text = initMsg ?: @"";
    msgLb.lineBreakMode = NSLineBreakByTruncatingTail;
    msgLb.numberOfLines = 2;
    msgLb.hidden = YES;
    msgLb.tag = 103;
    [container addSubview:msgLb];

    // v1.2.54：右上角时间 label（大窗专用，药丸态隐藏；frame 由转场回调按真实卡宽钉右上）
    UILabel *timeLb = [[UILabel alloc] initWithFrame:CGRectMake(230, 10, 94, 16)];
    timeLb.textColor = [UIColor whiteColor];
    timeLb.alpha = 0.72;
    timeLb.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    timeLb.textAlignment = NSTextAlignmentRight;
    timeLb.text = @"";
    timeLb.hidden = YES;
    timeLb.tag = 104;
    [container addSubview:timeLb];

    // v1.2.56：发送人 label（老板定版：夹在图标和消息中间，消息下移让位）
    UILabel *senderLb = [[UILabel alloc] initWithFrame:CGRectMake(33, 38, 315, 16)];
    senderLb.textColor = [UIColor whiteColor];
    senderLb.alpha = 0.92;
    senderLb.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    senderLb.lineBreakMode = NSLineBreakByTruncatingTail;
    senderLb.text = @"";
    senderLb.hidden = YES;
    senderLb.tag = 105;
    [container addSubview:senderLb];
}

// v1.2.54：大窗右上角时间（老板定版：右侧不放计数，放当前消息时间）。
//HH:mm 静态 formatter（线程无虞：只在大窗事件同步/转场回调主线程用）
static NSString *WITimeString(NSDate *t) {
    if (!t) return @"";
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceT;
    dispatch_once(&onceT, ^{ fmt = [[NSDateFormatter alloc] init]; fmt.dateFormat = @"HH:mm"; });
    return [fmt stringFromDate:t];
}

// ---------- v1.2.91 药丸字体 / 计数段宽度（老板定版 B） ----------
// 计数段（trailing）宽度 = 数字实际渲染宽 —— 与 sizeThatFitsSize 协商同源。
// 一位数比原固定 20 窄、三位数更宽，天然贴合"药丸宽度自适应"，不再靠魔数。
static UIFont *WIPillFont(void) {
    // v1.2.97 优化：缓存单例。旧版每次调用都新建字体对象，而调用点普遍写成
    // `if (lb.font != f) lb.font = f;`（"没变不写"纪律）——指针比较一旦不成立，这个守卫
    // 就**每帧都判不等** → 每帧重设字体 → 每帧触发一次重排。缓存后指针恒等，守卫才真正生效。
    static UIFont *f = nil;
    if (!f) f = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold];
    return f;
}
// v1.2.91 CPU：本函数在布局热路径（trailingView getter + sizeThatFits）每帧可能被调，
// 文本没变就不重复做 Core Text 测量（v1.2.40"没变不动"纪律的延伸）
// v1.2.124 精确命中：单键缓存 → 11 槽无锁小表。计数文本的空间极小（'0'-'9' + '●'
// 共 11 种形态），旧版单键在两个 bid（xin/qy）交替、或 getter 与 sizeThatFits
// 交替传不同文本时会**抖动**（thrash）⇒ 每帧重测一次 Core Text。新表按字符内容
// 寻址，命中即返回；多位数（计数 10+）回落实时测量、不污染表。
// 良性竞态同 WILiveMode SEL 缓存：两线程同时测同一字符得同值，无需加锁（arm64
// 对齐 8 字节 CGFloat 写入为单指令；sW[idx]>0 判定填充完成，下限 8.0 保证不误判未填）。
static CGFloat WITrailWidthForText(NSString *text) {
    if (![text length]) return 0.0;
    NSInteger idx = -1;
    if ([text length] == 1) {
        unichar ch = [text characterAtIndex:0];
        if (ch >= '0' && ch <= '9') idx = (NSInteger)(ch - '0');
        else if (ch == 0x25CF) idx = 10;          // '●'（WIBuildCountView 的 unknown 占位）
    }
    static CGFloat sW[11] = {0,0,0,0,0,0,0,0,0,0,0};   // 编译期初始化，运行时零成本
    if (idx >= 0 && sW[idx] > 0.0) return sW[idx];
    CGFloat w = ceil([text sizeWithAttributes:@{NSFontAttributeName: WIPillFont()}].width);
    if (w < 8.0) w = 8.0;                     // 下限：单个数字/● 也要有可读宽度
    if (idx >= 0) sW[idx] = w;
    return w;
}

// v1.2.55：收起瞬时归位终版——同步 frame 复位（异步写入=连锁转场=慢滑，v1.2.55 已实锤
// 修死）。v1.2.53/54 的 removeAllAnimations/延迟补杀全部证伪拆除（老板定档：失败回调冗余删除）
// v1.2.56：trailing 计数一并无动画钉回药丸尾段（紧贴 32 宽容器右侧）——修收起时计数
// 从大窗右侧"跳"回左边的跳变（预置到目标位，框架再布局无 delta 即无动画）
// v1.2.58：老板定版（二次纠正）——不自己加动画。全部预钉：无动画直写 model 值
//（与计数 v1.2.56 预钉同方案），视觉动画完全交给框架胶囊转场自带的那套（系统动画
// 本来就快且正确）。自加短动画与系统转场叠加反而多余
static void WISnapToPill(UIView *v, UILabel *tlb) {
    [UIView performWithoutAnimation:^{
        CGRect f = v.frame;
        f.size = CGSizeMake(WI_LEAD_PILL_W, WI_PILL_H);   // v1.2.90：药丸段宽 32→WI_LEAD_PILL_W（与框架协商一致）
        v.frame = f;
        UILabel *msgLb = (UILabel *)[v viewWithTag:103];
        if (msgLb && !msgLb.hidden) msgLb.hidden = YES;
        // v1.2.70：图标/蓝点复位——进大窗时它们被挪到 (18,8)/(25,15)（setLayoutMode exp
        // 分支 + 转场大窗分支），正常退出大窗由 wasExp 分支负责复位，但**假展开**（mode
        // 恒为 3、尺寸 407x112→37x37，副岛专属）不经过 setLayoutMode，只走本函数 →
        // 图标停在大窗位置塞进 32x32 容器右缘 42 超界被裁半（老板截图实锤"图标只有一半"，
        // 同 v1.2.59"小岛展开半个图标"）。复位放进本函数=回药丸态的唯一权威路径，幂等
        UIImageView *iv = (UIImageView *)[v viewWithTag:101];
        if (iv) iv.frame = WIPillIconFrame();   // v1.2.119：复位也走同一来源（含左移量）
        UIView *dot = [v viewWithTag:102];
        if (dot) dot.frame = CGRectMake((WI_LEAD_PILL_W - 10.0) / 2.0, 11, 10, 10);
        UILabel *timeLb = (UILabel *)[v viewWithTag:104];
        if (timeLb && !timeLb.hidden) timeLb.hidden = YES;
        UILabel *senderLb = (UILabel *)[v viewWithTag:105];
        if (senderLb && !senderLb.hidden) senderLb.hidden = YES;
        if (tlb) {
            CGRect tf = tlb.frame;
            tf.origin.x = WI_LEAD_PILL_W; tf.origin.y = 0;   // 紧贴收窄后的 leading 右缘
            tf.size.width = WITrailWidthForText(tlb.text);   // v1.2.91 定版B：段宽随数字实际宽度
            tf.size.height = WI_PILL_H;
            tlb.frame = tf;
            // v1.2.62：大窗态框架会经 _updateLabel:forLayoutMode: 把计数换成大号字体
            //（老板实锤"数字太大"），退出大窗时这里同步恢复药丸字体，防残留
            UIFont *pillFont = WIPillFont();
            if (tlb.font != pillFont) tlb.font = pillFont;
            tlb.textAlignment = NSTextAlignmentLeft;   // v1.2.123：右移全放弃，对齐回系统默认
        }
    }];
}

// ---------- v1.2.117~122 右边缝隙攻坚全存档（结论：放弃，保持系统默认） ----------
// 老板 2026-10-24 定档：右边数字与胶囊右缘的 13.7pt 空白**不管了**，系统默认宽度即可，
// 要最简单/零 CPU 成本的方案。六轮尝试全部证伪，存档防后世再踩：
//   · 119 transform 右移：无效（框架直接控制 label 位置）
//   · 120 段宽+6+右对齐：无效（胶囊宽 189 纹丝不动，段宽协商对总宽零影响）
//   · 121 outsets 收紧 13.7：不可预测（xin 胶囊只窄 4/qy 没动，框架部分采纳）
//   · 122 setFrame: 拦截：我们自己的赋值路径能拦（xin 实证右缘精确贴边），但框架的摆放
//     路径不走 UIView setFrame:（layer 直设/VC 层派发），qy 实证打回 13.7 原形
//   · 真因：13.7 是框架给 trailing label 的固定右 inset，与胶囊宽无关（xin 185 / qy 189
//     两种宽下都恒 13.7）；布局协商在 VC 层（SAUILayoutSpecifyingElementViewController）
// 结论：接受系统默认。左边图标偏移稳定生效（框架只动容器 frame，不动容器内子视图）保留。

// trailing：未读计数（v1.2.91 老板定版 B：宽 = 数字实际渲染宽，一位数比原固定 20 更窄）
static UIView *WIBuildCountView(NSString *bid) {
    WIStateLock(); NSInteger count = [WICounts[bid] integerValue]; WIStateUnlock();   // v1.2.124：状态锁
    if (count < 1) count = 1;
    NSString *text = ([bid isEqualToString:@"unknown"]) ? @"●" : [NSString stringWithFormat:@"%ld", (long)count];
    CGFloat w = WITrailWidthForText(text);

    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, WI_PILL_H)];
    lb.textColor = [UIColor whiteColor];
    lb.font = WIPillFont();
    lb.text = text;
    lb.tag = 99;
    lb.textAlignment = NSTextAlignmentLeft;   // v1.2.123：右移全放弃，对齐回系统默认
    return lb;
}

// minimal：图标+计数一体（协议占位，框架从不询问尺寸，见 WIBuildPillView 说明）
static UIView *WIBuildPillView(NSString *bid) {
    // v1.2.124：构建期的两个字典读收进一次状态锁（本函数在布局线程被 minimal getter 调）
    WIStateLock();
    NSInteger count = [WICounts[bid] integerValue];
    NSInteger lastMode = [WILastMode[bid] integerValue];
    WIStateUnlock();
    if (count < 1) count = 1;
    NSString *text = ([bid isEqualToString:@"unknown"]) ? @"●" : [NSString stringWithFormat:@"%ld", (long)count];
    // v1.2.41：主岛当且仅当 mode==2（日志实锤：注册后初始呈现是 mode=1，0/1/-1 全是副岛/隐藏）
    BOOL showCnt = WIPrefShowCount && (lastMode == 2);
    // ⭐ v1.2.91：本视图是【协议占位】——v1.2.90 日志实锤框架布局只询问 leading/trailing 两段，
    // minimal 零次命中 → 屏幕上那层黑药丸不是它画的，它的宽度也上不了屏。因此：
    //   · 不再做 v1.2.87 的"内容自适应宽度"（算出来也没人用，纯空转，已整体删除）；
    //   · 宽度给固定占位值，仅保证万一某过渡态真被显示时形状正确。
    // 药丸宽度的唯一权威 = sizeThatFitsSize 对 leading/trailing 的协商（见该实现）。
    CGFloat w = 22.0;   // 图标 20 + 左右各 1pt

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, WI_PILL_H)];
    // v1.2.58 图标跳变/变扁根因（老板实锤"大窗变小窗图标先变长变扁再回原大小，之前一直就有"）：
    // 这层自绘黑底从 v1.2.0 就在——框架胶囊转场（收/展）会把段内容按中间几何拉伸布局，
    // 第二层不透明黑底被拉成扁宽条再弹回 = 视觉上"变长变扁"，图标跟着跳。胶囊本身就是
    // 黑药丸，这层是白画的第二层；改透明后转场期只剩固定尺寸的图标+数字，无可拉伸的
    // 可见载体，跳变从源头消除（计数跳变 v1.2.56 预钉同机制，已先修）
    container.backgroundColor = [UIColor clearColor];
    container.clipsToBounds = NO;
    container.userInteractionEnabled = YES;

    // UIImageView 恒建（tag=101，槽位登记）：getter 零重活，图标后台到位后自动刷图（v1.2.2）
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(1, 6, 20, 20)];
    iv.image = WIIconForBID(bid);      // 只读缓存
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.clipsToBounds = YES;
    iv.tag = 101;
    [container addSubview:iv];
    WIRegisterIconSlot(bid, iv);
    if (!iv.image) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(6, 11, 10, 10)];
        dot.backgroundColor = [UIColor systemBlueColor];
        dot.layer.cornerRadius = 5;
        dot.clipsToBounds = YES;
        dot.tag = 102;                 // 占位蓝点，图标到位后隐藏
        [container addSubview:dot];
    }
    // v1.2.41：label 恒建（hidden 控制显隐）——修构建时序 bug：注册后初始呈现 mode=1（非 2），
    // 旧版此时不建 label，后来切主岛(2)时 WIUpdatePillForMode 找不到 label → 大岛想显示数字也没得显示
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(23, 0, 20, WI_PILL_H)];
    lb.textColor = [UIColor whiteColor];
    lb.font = WIPillFont();
    lb.text = text;
    lb.tag = 99;
    lb.hidden = !showCnt;
    [container addSubview:lb];

    return container;
}

// v1.2.91：minimal 视图不上屏（框架只询问 leading/trailing 段）→ 本函数只刷文本，不再做
// 宽度重排。药丸宽度 = sizeThatFitsSize 对 LEAD/TRAIL 协商 + 计数段 getter 现值决定。
// v1.2.123：**必须同时刷上屏的 trailing label**（老板实锤"收到通知的同时滑一下通知中心，
// 有时不计数"）——旧版只刷 minimal 占位（协议占位不上屏），上屏 label 靠框架重问
// trailingView getter 才惰性更新；滑通知中心时框架不问 getter ⇒ 计数不刷。
// trailing label 挂在 leading 容器的 superview（sup）下、tag=99。
// ⚠️ 枚举直接子视图、禁用 viewWithTag:（递归会命中 minimal 容器内的同名 label，v1.2.117 实锤）。
static void WIUpdatePill(NSString *bid) {
    // v1.2.124：三个字典读一次取锁（锁内无函数调用，无嵌套）
    WIStateLock();
    NSInteger c = [WICounts[bid] integerValue];
    UIView *v = WIPillViews[bid];              // minimal 占位（不上屏，保持一致性）
    UIView *lead = WILeadViews[bid];
    WIStateUnlock();
    NSString *t = [NSString stringWithFormat:@"%ld", (long)c];
    if (v) {
        UILabel *lb = (UILabel *)[v viewWithTag:99];
        if (lb && ![lb.text isEqualToString:t]) lb.text = t;
    }
    UIView *sup = lead.superview;
    if (!sup) return;
    UILabel *tlb = nil;
    for (UIView *sub in sup.subviews) {        // 只认直接子视图（防 minimal 内同名 label 撞车）
        if (sub.tag == 99 && [sub isKindOfClass:[UILabel class]]) { tlb = (UILabel *)sub; break; }
    }
    if (!tlb) return;
    if (![tlb.text isEqualToString:t]) tlb.text = t;
    // 同步 getter 的计数缓存键：getter 下次被框架调时 cached==count 直接返回，不重设文本/宽，
    // 避免两条刷新路径互相打架（不设则 getter 重建路径会重刷一遍，浪费但无害；设了最省）
    objc_setAssociatedObject(tlb, &kWITrailCountKey, @(c), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// v1.2.41 主/副岛判定（v1.2.39 日志实锤纠错）：
//   mode 2 = 主岛大药丸（UP）；mode 1 = min 小岛（注册后初始呈现竟是 1）；mode 0 = 被压；mode -1 = 隐藏态。
//   → 主岛当且仅当 mode==2；其余全部按副岛处理：永远不显示计数只留图标。
//   同时修构建时序 bug：注册后初始 mode=1 时旧版不建 label，后来变主岛(2)时无 label 可显示
//   → 大岛只有图标没数字（实测截图实锤）。改为恒建 label 用 hidden 控制显隐。
static void WIUpdatePillForMode(NSString *bid, long long mode) {
    // v1.2.126：补状态锁——本函数唯一调用点在 setLayoutMode 的**主线程**块，但写方
    // （minimalView getter 的 WIPillViews[bid]=v）在布局线程持锁写 ⇒ 主线程无锁读 vs
    // 布局线程持锁写 = v1.2.40 同类跨线程字典竞争（哈希表写一半时被读 = 偶发安全模式）。
    // v1.2.124 锁点审计漏了它：当时的锁区间分析器 depth 基准被 WIFetchIconAsync 的
    // 1-lock/3-exit 写法污染 -2，把这个访问的 depth 显示成非 0 而逃过扫描。
    WIStateLock(); UIView *v = WIPillViews[bid]; WIStateUnlock();
    if (!v) return;
    // v1.2.91：minimal 视图仅协议占位（不上屏）→ 只同步计数 label 显隐，宽度归框架协商
    UILabel *lb = (UILabel *)[v viewWithTag:99];
    if (lb) lb.hidden = !(WIPrefShowCount && mode == 2);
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
            if (!WIGateOpen) return;   // v1.2.91 非 iOS16 零动作（双保险）
            if (!WIApertureVC) { WILog(@"WIRegister: no aperture VC, abort"); return; }
            WIStateLock(); BOOL wiHasAssertion = (WIAssertions[bid] != nil); WIStateUnlock();   // v1.2.124：状态锁
            if (wiHasAssertion) {
                // v1.2.46：死元素检测——用户划掉药丸后框架走自己的通道拆元素（不走我们能
                // 观察到的 assertion invalidate，ASSERT-INVALIDATED 全天零条实锤），表里
                // 残留死 assertion → 旧版直接跳过 → 划掉后永不常驻（老板实锤 bug，要打开
                // 一次 App 才恢复）。判定标志：我们建的药丸视图已脱离视图树（window==nil）
                // = 元素已死。此时先 WIInvalidatePill 走框架正式作废通道（框架账本一致——
                // v1.2.45 裸清表在 purge 期 retain 已释放对象实锤 SIGBUS），然后落下去重新注册。
                WIStateLock(); UIView *old = WIPillViews[bid]; WIStateUnlock();   // v1.2.124：状态锁
                if (old && old.window == nil) {
                    // v1.2.49：与通知入口同款计数保留判定（0/-1=框架压制拆的，延续计数；
                    // 可见态消失=用户划掉，从 1 重计）
                    // v1.2.124： lm 与 savedCount 同一锁内读（分两次读，中间状态可能变）
                    WIStateLock();
                    long long lm = WILastMode[bid] ? [WILastMode[bid] longLongValue] : 99;
                    NSNumber *savedCount = (lm == 0 || lm == -1) ? WICounts[bid] : nil;
                    WIStateUnlock();
                    WILog(@"STALE-DEAD pill bid=%@ (view detached, lastMode=%lld), re-register", bid, lm);
                    WIInvalidatePill(bid);
                    if (savedCount) { WIStateLock(); WICounts[bid] = savedCount; WIStateUnlock(); }   // v1.2.124：状态锁
                } else {
                    WIUpdatePill(bid);
                    return;
                }
            }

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
                // v1.2.124：三个容器写一次取锁；日志参数先快照，WILog 在锁外调
                WIStateLock();
                WIElements[bid] = el;
                WIAssertions[bid] = assertion;
                NSNumber *regCount = WICounts[bid];
                WIStateUnlock();
                // 视图不在此预建：由 minimalView hook 统一创建并存 WIPillViews[bid]
                WILog(@"REGISTERED pill bid=%@ count=%@ assertionClass=%@",
                      bid, regCount, NSStringFromClass([assertion class]));
                WIUpdateLandscapeIsland();   // v1.2.75：此刻若已在横屏，立即补上横屏副岛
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
        // v1.2.124：持锁快照待注册 bid，解锁后逐个注册——WIRegisterPill 内部会取锁且会改
        // 这些容器，原代码"遍历中调注册"= 遍历中变异崩溃隐患；快照模式一并根治
        NSMutableArray *wiPending = nil;
        WIStateLock();
        for (NSString *bid in WICounts) {
            if ([WICounts[bid] integerValue] >= 1 && !WIAssertions[bid]) {
                if (!wiPending) wiPending = [NSMutableArray array];
                [wiPending addObject:bid];
            }
        }
        WIStateUnlock();
        for (NSString *bid in wiPending) {
            WILog(@"FLUSH on alert-collapse bid=%@", bid);
            WIRegisterPill(bid);
        }
    });
}

// v1.2.8：SAUIAlertingAssertion invalidateWithReason: hook 已删——v1.2.6/7 两版实测零触发
// （日志 ALERT collapsed 全程零条），不是 alert 收起的通道，纯死代码。
// alert 收起的上屏信号实际由 2s 兜底注册（被压等收起）+ UP flush 双保险承担。

// v1.2.45：状态清理（不碰框架 assertion）——用户划掉/元素死亡场景共用。
// 划掉=已处理，WICounts 一并清，下次通知从 1 重新累计。
static void WICleanupPillState(NSString *bid) {
    // v1.2.124：整段清理收进一次状态锁（锁内无函数调用；WILog 与后续 dispatch 在锁外）
    WIStateLock();
    [WIAssertions removeObjectForKey:bid];
    [WIElements removeObjectForKey:bid];
    [WIPillViews removeObjectForKey:bid];
    [WILeadViews removeObjectForKey:bid];   // v1.2.51：leading 容器登记同步清
    [WILastMode removeObjectForKey:bid];
    [WICounts removeObjectForKey:bid];
    // ⭐ v1.2.91 泄漏/无用功修复：图标槽位一并摘除——否则死视图被槽位数组强引用，每划掉/
    // 下岛一次泄漏一组视图（药丸图标 + leading 图标 + 横屏图标），且后台取图回调到位后还会
    // 给已下屏的视图刷图（纯无用功）。视图本体由 superview 释放链自然回收。
    [WIIconSlots removeObjectForKey:bid];
    WIStateUnlock();
    WILog(@"CLEANED pill bid=%@", bid);
    // v1.2.75：下岛/划掉/打开 App 同步收横屏岛（下岛语义与竖屏一致）——异步重排，
    // 避免在本函数（invalidate 同步路径）里重入 pick 下一个 bid
    if (WILandSlotBid && [WILandSlotBid isEqualToString:bid]) WILandSlotBid = nil;  // v1.2.91 摘横屏槽登记
    if (WILandBid && [WILandBid isEqualToString:bid]) {
        WILandBid = nil;
        dispatch_async(dispatch_get_main_queue(), ^{ WIUpdateLandscapeIsland(); });
    }
}

// v1.2.128 B 方案：僵尸药丸复查（WIInvalidatePill 专用，恒在主队列跑）。
// round1（t+1.5s）：捕获视图仍挂 window = 框架拆元素被 App 转场打断/丢失 → 打全状态
//   日志 + 对原 assertion 补刀 invalidate（期间重新注册过则只清旧僵尸），再排 round2。
// round2（t+3s）：仍挂着 = 确认僵尸（实测真僵尸失联 19s+；健康拆除 p50=0.00s 同秒完成，
//   3s 绝无健康拆这么慢）→ 摘除我们自己的视图对象（minV/leadV 均为我们创建，框架不会
//   再布局它们；不碰任何框架侧对象）。
// 正常路径：视图已脱离 → 静默返回，健康 tap 零日志。两次 dispatch_after，非轮询非定时器。
static void WIZombieRecheck(NSString *bid, id assertion, UIView *minV, UIView *leadV, int round) {
    BOOL minAlive  = (minV  && minV.window  != nil);
    BOOL leadAlive = (leadV && leadV.window != nil);
    if (!minAlive && !leadAlive) return;   // 已脱离视图树 = 拆除成功
    if (round == 1) {
        WIStateLock(); id cur = WIAssertions[bid]; WIStateUnlock();   // v1.2.124：状态锁
        BOOL reReg = (cur != nil && cur != assertion);
        BOOL stillValid = YES;
        if ([assertion respondsToSelector:@selector(isValid)]) {
            stillValid = ((BOOL (*)(id, SEL))objc_msgSend)(assertion, @selector(isValid));
        }
        WILog(@"ZOMBIE-PILL bid=%@ still on window (min=%d lead=%d valid=%d reReg=%d) 1.5s after invalidate, mop-up",
              bid, minAlive ? 1 : 0, leadAlive ? 1 : 0, stillValid ? 1 : 0, reReg ? 1 : 0);
        if (reReg) WILog(@"ZOMBIE-PILL bid=%@ re-registered meanwhile, mop-up OLD assertion only", bid);
        if (stillValid) {
            SEL invSel = NSSelectorFromString(@"invalidateWithReason:layoutModeChangeReason:");
            if ([assertion respondsToSelector:invSel]) {
                @try {
                    NSInteger changeReason = 0;
                    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(assertion, invSel, @"zombie pill mop-up", changeReason);
                    WILog(@"ZOMBIE-PILL bid=%@ re-invalidate sent", bid);
                } @catch (id e) { WILog(@"zombie re-invalidate exception: %@", e); }
            }
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            WIZombieRecheck(bid, assertion, minV, leadV, 2);
        });
    } else {
        WILog(@"ZOMBIE-PILL bid=%@ confirmed after 3s, detach lingering views (min=%d lead=%d)",
              bid, minAlive ? 1 : 0, leadAlive ? 1 : 0);
        [minV removeFromSuperview];
        [leadV removeFromSuperview];
    }
}

static void WIInvalidatePill(NSString *bid) {
    void (^work)(void) = ^{
        // v1.2.128 B 方案：清理前一并捕获 assertion + minimal 占位视图 + leading 上屏视图
        // （WICleanupPillState 会清字典，必须在清理前快照）。僵尸判据 = 捕获视图延时后仍挂
        // window。minimal 在 mode1 小岛态上屏、leading 在 mode2 药丸态上屏（v1.2.91 实锤
        // minimal 占位药丸态不上屏）→ 两个都捕获才覆盖全部呈现态。
        WIStateLock();
        id assertion = WIAssertions[bid];
        UIView *minV = WIPillViews[bid];
        UIView *leadV = WILeadViews[bid];
        WIStateUnlock();   // v1.2.124：状态锁
        if (!assertion) return;
        SEL invSel = NSSelectorFromString(@"invalidateWithReason:layoutModeChangeReason:");
        BOOL invSent = NO;
        if ([assertion respondsToSelector:invSel]) {
            @try {
                NSInteger changeReason = 0;
                ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(assertion, invSel, @"user opened app", changeReason);
                invSent = YES;
            } @catch (id e) { WILog(@"invalidate exception: %@", e); }
        }
        // v1.2.128 日志谎言修复：原写法两行日志都在 respondsToSelector 判断之外——invalidation
        // 实际没发出去也打 INVALIDATED（v1.2.128 前的排查不能全信它）。现按实际发送分流。
        if (invSent) WILog(@"INVALIDATED pill bid=%@", bid);
        else WILog(@"INVALIDATE-SKIP pill bid=%@ (assertion lacks invalidateWithReason:)", bid);
        WICleanupPillState(bid);
        if (minV || leadV) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                WIZombieRecheck(bid, assertion, minV, leadV, 1);
            });
        }
    };
    // v1.2.4：主线程同步执行——框架高频询问 suppression 时同一帧内状态即清零，天然防重复触发
    // （v1.2.3 异步版同帧连打 4 条 SUPPRESS-activate 才消费掉）；非主线程才转主队列
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

// =====================================================================
// v1.2.75 横屏常驻副岛（老板定版）
// 需求：横屏时原生 aperture 根本不渲染我们的常驻岛（系统行为，框架内救不回来）→ 自建小
//   窗口补一个"副岛"：**只显示 App 图标**（无计数/无消息/无时间），位置 = 竖屏副岛那一点
//   的屏幕物理坐标（老板定版"位置不变"——不做横屏搬位、不做坐标投影），图标跟随横屏方向
//   转 ±90°（SOISM v1.5.5 实锤：自建 UIWindow 永不自动旋转，必须手工 transform）。
//   点击 = 跳 App + 下岛，与竖屏 handleElementViewEvent 完全一致（先 invalidate 再 launch）。
// 机制（全部 SOISM 实锤移植，勿自创）：
//   · 方向源 = SpringBoard._frontMostAppOrientation（1=P 2=UD 3=LL 4=LR）。
//     SBWindowSceneStatusBarManager.statusBarOrientation 已判死（SB 场景恒竖屏，app 全屏时
//     恒 1，SOISM v1.5.0 铁证）；读不到才回退 UIDevice.orientation（编号同 UIInterface）。
//   · 触发源 = SpringBoard.noteInterfaceOrientationChanged:（SOISM v1.5.3 实锤唯一在横屏
//     稳定命中 3/4 的源）。
//   · SB 转场冻结 ~0.6-1s 会吃掉当帧那次布局 → rotate 后 2s 单次幂等补排（v1.6.9 教训，
//     单次 dispatch_after，非轮询）。
//   · 窗口宿主 = SBSystemApertureWindowScene（灵动岛 scene，层级正确；该 scene 锁屏不渲染
//     → 锁屏天然不显示，正好），另按 SBLockScreenManager.isUILocked 兜底隐藏。
// CPU：全事件驱动（rotate hook + 锁屏 hook + 注册/下屏事件 + 单次补排），零定时器零轮询。
// =====================================================================

@interface SpringBoard : UIApplication
@end

// 横屏胶囊（可点）：UIButton 子类自带点击回调，省一个 target 对象
@interface WILandCapsuleButton : UIButton
@property (nonatomic, copy) void (^wiTapBlock)(void);
@end
@implementation WILandCapsuleButton
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        [self addTarget:self action:@selector(wiDidTap:) forControlEvents:UIControlEventTouchUpInside];
    }
    return self;
}
- (void)wiDidTap:(id)sender { if (self.wiTapBlock) self.wiTapBlock(); }
@end

// ⭐ v1.2.84 横屏窗口禁转 rootVC：消除"设备旋转时系统把窗口当普通窗口做旋转转场，
// 一个框带着图标转一圈再拉回原位"的视觉现象。
// 根因：普通 UIViewController 默认 supportedInterfaceOrientations=All 会响应 scene 旋转
// → 系统对我们的 37x37 窗口也生成旋转转场动画（图标被带着转一圈）。禁转后窗口坐标系
// 恒钉在物理面板（v1.2.82 实测常态），系统不再对它做旋转动画 → 图标纹丝不动。
// v1.2.83 闭环换算(convertPoint)保留作兜底：万一宿主仍翻转，落点照样收敛同一物理点。
@interface WILandRootVC : UIViewController
@end
@implementation WILandRootVC
- (BOOL)_canShowWhileLocked { return YES; }          // 锁屏保险（SOISM SMWindow 同款）
- (BOOL)shouldAutorotate { return NO; }              // 核心：不参与系统旋转转场
- (NSUInteger)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
@end

static UIWindow *WILandWindow = nil;
static UIView *WILandCapsule = nil;         // 37x37 黑底圆胶囊（副岛小圆尺寸）
static UIImageView *WILandIconView = nil;   // 24x24 App 图标（唯一内容）
static UIView *WILandDotView = nil;         // 图标未到位时的蓝点占位（tag=102，复用自动隐藏机制）
// ⭐ v1.2.91 横屏落点汇总（演进定版，历史坑全在此）：
//   · 落点语义 = "横屏原生 minimal 副岛位"（顶部右侧、挖孔右方），老板绿圈实测 (318, 30)；
//     不是"竖屏副岛旋转后的点"（那在左边缘）。设置页 landscapeX/Y 可调（clamp 在面板内）。
//   · 坐标系 = 物理面板（竖屏 430x932、原点左上）。v1.2.76"存竖屏 window 坐标"= "跳两下"
//     根因（横屏下 window 轴互换 390x844→844x390）；v1.2.80/81 的 inset 语义拧 180° =
//     "坐标乱"根因——均已修，现直接物理坐标（数字 = 竖幅截图逻辑坐标 /3 直读）。
//   · v1.2.83 起改为【坐标空间闭环换算】(见 WILandPlaceWindow)：目标点定义在
//     UIScreen.fixedCoordinateSpace，show 时经 convertPoint 折算 → 宿主 scene 转不转都收敛
//     到同一物理点（方向锁开 + App 强制旋转不再乱跑）。抓帧方案已删（曾是死代码）。
static CGFloat WILandX = 318.0;   // 图标中心距屏幕物理左缘（0~430，向右，竖屏面板 x 轴）
static CGFloat WILandY = 30.0;    // 图标中心距屏幕物理顶缘（0~932，向下，竖屏面板 y 轴）
// v1.2.77 老板定版（IMG_5919 绿圈）：横屏目标点不再是"竖屏副岛旋转后的物理点"（那在左边缘），
// 而是"横屏原生 minimal 岛的位置 = 顶部居中"。抓帧代码随目标点变更一并删除（死代码）。

// 方向：前台 App 方向（SOISM v1.5.1 实锤唯一可信源）
static long long WIFrontOrientation(void) {
    id sb = [UIApplication sharedApplication];
    SEL s = NSSelectorFromString(@"_frontMostAppOrientation");
    if (sb && [sb respondsToSelector:s]) {
        NSMethodSignature *sg = [sb methodSignatureForSelector:s];
        if (sg && [sg numberOfArguments] == 2 && strchr("iIlLqQsScC", *[sg methodReturnType])) {
            @try { return ((long long (*)(id, SEL))objc_msgSend)(sb, s); } @catch (id e) {}
        }
    }
    return (long long)[UIDevice currentDevice].orientation;   // 回退（编号与 UIInterfaceOrientation 一致）
}
static BOOL WIIsLandscapeNow(void) { long long o = WIFrontOrientation(); return (o == 3 || o == 4); }

// 锁屏判定（验签调用，缺方法静默跳过：不给"装了就安全模式"留口子）
static BOOL WIIsUILocked(void) {
    id mgr = WITrySel(NSClassFromString(@"SBLockScreenManager"), @"sharedInstance");
    if (!mgr) return NO;
    SEL s = NSSelectorFromString(@"isUILocked");
    if (![mgr respondsToSelector:s]) return NO;
    NSMethodSignature *sg = [mgr methodSignatureForSelector:s];
    if (!sg || !strchr("Bc", *[sg methodReturnType])) return NO;
    @try { return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, s); } @catch (id e) { return NO; }
}

// 窗口宿主 scene：灵动岛 scene（SOISM v1.5.4 同款；仅保证层级，旋转靠手工 transform）
static UIWindowScene *WILandHostScene(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        if ([NSStringFromClass([sc class]) isEqualToString:@"SBSystemApertureWindowScene"]) return (UIWindowScene *)sc;
    }
    // iOS15+ 走 UIWindowScene.windows（UIApplication.windows 已 deprecated，roothide CI 开 -Werror 会判失败）
    NSMutableArray<UIWindow *> *all = [NSMutableArray array];
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        [all addObjectsFromArray:((UIWindowScene *)sc).windows];
    }
    for (UIWindow *w in all) {
        if (!w.windowScene) continue;
        NSString *cn = NSStringFromClass([w class]);
        if ([cn containsString:@"Aperture"] || [cn containsString:@"StatusBar"]) return w.windowScene;
    }
    for (UIWindow *w in all) { if (w.windowScene) return w.windowScene; }
    return nil;
}

// v1.2.92 原生灵动岛提权（老板定版）：把已存在的 SBSystemApertureWindow 层级主动抬到
// WI_ISLAND_LEVEL。v1.2.93 收敛：系统自身最终也给 1100（日志实证），本函数只负责
// "hook 装上之前 / 系统尚未设置层级"那段窗口期，单次幂等、只升不降、无定时器无轮询。
static void WIBoostIslandWindow(void) {
    UIWindowScene *sc = WILandHostScene();
    if (!sc) return;
    Class winCls = NSClassFromString(@"SBSystemApertureWindow");
    if (!winCls) return;
    for (UIWindow *w in sc.windows) {
        if (![w isKindOfClass:winCls]) continue;
        if (w.windowLevel < WI_ISLAND_LEVEL) w.windowLevel = WI_ISLAND_LEVEL;
    }
}

// ⭐ v1.2.83 横屏落点【坐标空间闭环换算】（根治：方向锁开 + App 强制旋转宿主被翻转时不再乱跑）
//   背景：v1.2.82 假设"窗口(挂 SBSystemApertureWindowScene)坐标系恒=竖屏物理面板 430x932、
//   横屏不旋转"→ center 直接设物理值。方向锁关(设备旋转)时成立；但【方向锁开 + 视频 App 全屏
//   强制旋转】时宿主 scene 被翻转(老板实锤：锁关正常/锁开乱，SOISM 同病=系统级现象)，该假设
//   被打破 → 直接设 center=物理值就渲染到错位点(落到"上下"位置)。
//   根治思路：不依赖宿主转不转这个不稳定特性。目标物理点 P=(WILandX,WILandY) 定义在
//   UIScreen.fixedCoordinateSpace(固定物理坐标,恒 430x932 语义)。每次 show 把 P 经系统坐标空间
//   API 转换到窗口局部坐标 → 平移窗口使局部中心(18.5,18.5)对齐 P。UIKit 的 coordinateSpace
//   转换内部自动包含宿主翻转/旋转信息 → 宿主转不转都收敛到同一物理点。
//   ⭐ 此方案零 scene 特性依赖 → SOISM 等其它插件可原样移植（对照：SOISM 的 fo3/fo4 手工
//   镜像双支公式本质是手写"界面坐标→宿主坐标"，宿主行为一不稳定就乱；坐标空间 API 免手写）。
static void WILandPlaceWindow(void) {
    UIScreen *scr = [UIScreen mainScreen];
    UIWindow *w = WILandWindow;
    if (!w) return;
    if (!w.windowScene) {   // 宿主 scene 没找到：退化直接设物理值（旧行为，正常竖屏可用）
        w.center = CGPointMake(WILandX, WILandY);
        return;
    }
    // 目标物理点 → 窗口局部坐标（系统自动折算宿主翻转/旋转）
    CGPoint local = [scr.fixedCoordinateSpace convertPoint:CGPointMake(WILandX, WILandY)
                                           toCoordinateSpace:w];
    // 窗口自身无 transform（transform 在胶囊上）→ 局部轴与父轴平行，center 平移
    // (local-18.5) 即让局部中心对准目标物理点，一次收敛（宿主旋转由 convertPoint 折算）
    const CGFloat half = WI_LAND_SIZE / 2.0;
    w.center = CGPointMake(w.center.x + (local.x - half), w.center.y + (local.y - half));
    // ⭐ 宿主实际旋转角探测：窗口 x 轴在物理空间的方位角。宿主恒竖屏=0；方向锁开被
    // App 强制转=±90°。胶囊方向补偿 = 原逻辑角度 - hostAngle，宿主已转的部分不再双转。
    CGPoint a0 = [w convertPoint:CGPointZero toCoordinateSpace:scr.fixedCoordinateSpace];
    CGPoint a1 = [w convertPoint:CGPointMake(1.0, 0.0) toCoordinateSpace:scr.fixedCoordinateSpace];
    double hostAngle = atan2(a1.y - a0.y, a1.x - a0.x);   // 弧度，窗口 x 轴相对物理
    long long o = WIFrontOrientation();
    double base = (o == 3) ? M_PI_2 : (o == 4) ? -M_PI_2 : 0.0;   // 原逻辑内容角
    WILandCapsule.transform = CGAffineTransformMakeRotation(base - hostAngle);
}

// 只展示一个（老板定版"副岛常驻一个"）：取最近有消息、且仍在常驻的 bid
static NSString *WILandPickBid(void) {
    NSString *best = nil; NSDate *bestT = nil;
    // v1.2.126：allKeys 快照收进锁、锁外遍历（旧版直接枚举 WIAssertions 本体 + 锁外
    // 调 count/allKeys——与 WIFlushPendingPills v1.2.124 修掉的"遍历中变异"同类。
    // 本函数与写方都在主线程，实际窗口极小，但统一锁策略要求枚举一律走快照，
    // 静态锁区间分析才可验证（v1.2.124 审计漏此两点：分析器 depth 基准被污染）
    WIStateLock(); NSArray *wiAssertKeys = [WIAssertions allKeys]; WIStateUnlock();
    for (NSString *b in wiAssertKeys) {
        WIStateLock(); NSDate *t = WILastMsgTime[b]; WIStateUnlock();   // v1.2.124：状态锁
        if (!bestT || (t && [t compare:bestT] == NSOrderedDescending)) { best = b; bestT = t; }
    }
    if (!best && wiAssertKeys.count) best = wiAssertKeys.firstObject;
    return best;
}

static void WILandHide(void) {
    if (WILandWindow && !WILandWindow.hidden) WILandWindow.hidden = YES;
    WILandBid = nil;
}

static void WILandEnsureWindow(void) {
    if (WILandWindow) return;
    // ⚠️ 窗口只做 37x37（跟副岛小圆同尺寸），绝不铺满全屏：全屏透明 window 只要
    // userInteractionEnabled=YES 就会在 hit-test 里吞掉整个屏幕的触摸（app 点不动）。
    // 我们只要那一个小圆可点 → 窗口框=小圆框，触摸拦截范围与视觉范围完全重合。
    UIWindow *w = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, WI_LAND_SIZE, WI_LAND_SIZE)];
    w.windowScene = WILandHostScene();
    w.windowLevel = UIWindowLevelStatusBar + 100.0;   // SOISM 实锤层级（1100，盖得住前台 App）
    w.backgroundColor = [UIColor clearColor];
    w.userInteractionEnabled = YES;
    w.hidden = YES;
    UIViewController *rvc = [[WILandRootVC alloc] init];   // v1.2.84 禁转：不参与系统旋转转场
    rvc.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = rvc;

    WILandCapsuleButton *cap = [[WILandCapsuleButton alloc] initWithFrame:CGRectMake(0, 0, WI_LAND_SIZE, WI_LAND_SIZE)];
    cap.backgroundColor = [UIColor blackColor];
    cap.layer.cornerRadius = WI_LAND_SIZE / 2.0;
    cap.clipsToBounds = YES;
    cap.wiTapBlock = ^{
        NSString *b = WILandBid;
        if (!b) return;
        WIInvalidatePill(b);    // 竖屏同款顺序（v1.2.21 竞态铁律：先 invalidate 再 launch）
        // v1.2.128 A 方案：与竖屏 tap 同款——激活延后一个 runloop turn，拆元素与 App
        // 激活转场错峰（僵尸药丸竞态修复，详见文件头 v1.2.128 总览）
        dispatch_async(dispatch_get_main_queue(), ^{
            // v1.2.105：只走原生 actionRunner（1.2.104 实测唯一命中链）；拿不到 action 才冷启动兜底
            if (!WIActivateNativeNotification(b)) WILaunchApp(b);
        });
        WILandHide();
    };
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake((WI_LAND_SIZE - 24.0) / 2.0, (WI_LAND_SIZE - 24.0) / 2.0, 24, 24)];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.clipsToBounds = YES;
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake((WI_LAND_SIZE - 10.0) / 2.0, (WI_LAND_SIZE - 10.0) / 2.0, 10, 10)];
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 5;
    dot.clipsToBounds = YES;
    dot.tag = 102;              // 复用 WIFetchIconAsync 的"图标到位即隐藏同层 102"机制
    [cap addSubview:iv];
    [cap addSubview:dot];
    [rvc.view addSubview:cap];

    WILandIconView = iv; WILandDotView = dot; WILandCapsule = cap; WILandWindow = w;
}


static void WIUpdateLandscapeIsland(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ WIUpdateLandscapeIsland(); });
        return;
    }
    @try {
        if (!WISBReady || !WIPrefEnabled || !WIPrefShowInLandscape ||
            !WIIsLandscapeNow() || WIIsUILocked()) { WILandHide(); return; }
        NSString *bid = WILandPickBid();
        if (!bid) { WILandHide(); return; }
        WILandEnsureWindow();
        WILandBid = bid;
        // ⭐ v1.2.83 落点 = 【坐标空间闭环换算】(WILandPlaceWindow)——不再假设宿主 scene 恒不转：
        //   v1.2.82"center=物理面板坐标直设"在方向锁关(设备旋转)成立；但方向锁开 + App 全屏强制
        //   旋转时宿主被翻转 → 直设渲染到错位点(老板实锤锁关正常/锁开乱；SOISM 同病)。现在把
        //   目标物理点(WILandX/WILandY, fixedCoordinateSpace)经系统坐标空间 API 折算成窗口 center，
        //   宿主转不转都收敛同一物理点；胶囊方向 = base(fo) - hostAngle(宿主已转部分不双转)。
        // 布局铁律：transform 下不用 frame setter → window 用 bounds+center 显式赋值。
        CGFloat cx = WILandX;
        CGFloat cy = WILandY;
        // clamp 防冲出物理面板（调数字手滑也不消失）
        const CGFloat half = WI_LAND_SIZE / 2.0;
        cx = cx < half ? half : (cx > WI_PANEL_W - half ? WI_PANEL_W - half : cx);
        cy = cy < half ? half : (cy > WI_PANEL_H - half ? WI_PANEL_H - half : cy);
        WILandX = cx; WILandY = cy;   // 回写 clamp 结果，place 用同一组值
        WILandWindow.bounds = CGRectMake(0, 0, WI_LAND_SIZE, WI_LAND_SIZE);
        WILandCapsule.bounds = CGRectMake(0, 0, WI_LAND_SIZE, WI_LAND_SIZE);
        WILandCapsule.center = CGPointMake(half, half);
        WILandWindow.hidden = NO;            // 先显示再定位：换算基于真实挂载几何
        WILandPlaceWindow();                 // 闭环定位 + 胶囊方向（含宿主翻转补偿）
        // 图标：只读缓存（主线程零 IO）；换 bid 时把旧槽位摘掉，防止别的 App 图标刷到本视图
        if (WILandSlotBid && ![WILandSlotBid isEqualToString:bid]) {
            WIStateLock(); [WIIconSlots[WILandSlotBid] removeObject:WILandIconView]; WIStateUnlock();   // v1.2.124：状态锁
            WILandSlotBid = nil;
        }
        WIStateLock(); BOOL wiHasLandSlot = [WIIconSlots[bid] containsObject:WILandIconView]; WIStateUnlock();   // v1.2.124：状态锁
        if (!wiHasLandSlot) {
            WIRegisterIconSlot(bid, WILandIconView);
            WILandSlotBid = bid;
        }
        WIStateLock(); UIImage *img = WIIconCache[bid]; WIStateUnlock();   // v1.2.124：状态锁
        WILandIconView.image = img;
        WILandDotView.hidden = (img != nil);
        if (!img) WIFetchIconAsync(bid);   // 幂等；到位后经槽位自动刷图并隐藏蓝点
    } @catch (id e) { WILog(@"LAND exception: %@", e); }
}

// v1.2.8（老板定档）：取消强制上岛——被 alert/呈现压着就不动它，框架自然拉回，避免打断通知显示。

// WIBundleIDOfRequest 已删（v1.2.22）：唯一调用方 banner hook 删除后成 dead code。
// bulletin 路取 bid 走 bulletin.sectionID（见 BBServer hook）。

// =====================================================================
// ---------- 药丸两侧缝隙：机理存档（v1.2.116~123 八轮探针实测定论，勿再踩） ----------
// 右侧 13.7pt：框架给 trailing label 的**固定右 inset**，与胶囊宽无关（xin 胶囊 185 /
// qy 胶囊 189 两种宽度下 rightGap 恒 13.7 实锤）。八轮尝试全部证伪：transform（119）/
// 段宽+6（120，胶囊宽纹丝不动）/outsets 收紧（121，xin 只窄 4/qy 没动，框架部分采纳
// 不可预测）/setFrame: 拦截（122，我们赋值路径能拦但框架摆放路径不走 UIView setFrame:，
// 且该子类还引发大窗数字钉中间的回归）。v1.2.123 老板定档：右边保持系统默认，全部放弃。
// 左侧：框架只重设**容器** frame、不动容器内子视图 ⇒ 图标在 leading 容器内偏移
// （WIPillIconFrame 的 WI_ICON_SHIFT_LEFT）是唯一活下来的缝隙手段。
// 本版（124）探针整体删除——使命完成；preferredEdgeOutsets... 不再被 hook，
// 框架自动回落原生实现（v1.2.123 起该 hook 已是纯只读，删除行为零变化）。
// ⚠️ 以上是 124 的历史状态：132 在 D 档内重新实现了该方法（只收 trailing 侧），
// 但 132 实机日志证明它对药丸总宽 W 零影响（W 恒 185.00）→ 133 再次删除，此路封死。
// ⚠️ 本段 122 的教训仍然有效：框架摆放路径不走 UIView setFrame:、子类拦截会引发大窗回归。
//    133 的 W 档因此只在 compact 宽度区间(120~300)主动赋值 frame，且带 W0 缓存防累积。

// =====================================================================
// Hook 原生原型 activity 元素类（v1.0.4 实测命中路径）
// =====================================================================
%hook SBPrototypeAdvancedActivityElementViewProvider

// 框架下发呈现模式：mode=2 药丸显示（v1.0.4 实测）
// v1.2.7：日志实锤 alert 收起瞬间 = 我们元素 DOWN→UP 配对（alert 压制我们元素，收起即回归）
// → UP(mode=2 r=1) 也触发 flush；DOWN 记录 + 6s 强制拉起；其余组合去重打点（找 alert 元素本尊信号）
- (void)setLayoutMode:(long long)mode reason:(long long)reason {
    %orig(mode, reason);
    // v1.2.40 安全审计修复：本 hook 的调用线程不受我们控制（框架布局线程/主线程都可能来），
    // 旧版直接读写 WILastMode/WIModeSeen 字典 = 跨线程并发读写 NSMutableDictionary，
    // 与每帧读这些字典的视图 getter（主线程）相撞 → 偶发安全模式（v1.2.19 同类裸读写实锤过）。
    // 修复：associated object 读（线程安全）拿 bid 后，全部状态操作收口主线程。
    NSString *bid = WIBidOf(self);
    if (!bid) return;   // 非我们注册的实例（框架自建 provider）：一律不介入
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // v1.2.124：读改写一次取锁（本块在主线程，但布局线程的 getter 会读 WILastMode）
            WIStateLock();
            NSNumber *old = WILastMode[bid];
            WILastMode[bid] = @(mode);
            WIStateUnlock();
            if (!old || [old longLongValue] != mode) {
                // v1.2.59 模式门禁（双岛长按乱根因修复）：只有"进大窗(3)"和"从大窗退出"才动
                // 视图；mode 0/1/-1 且此前不在大窗 = 框架正常调度/压制（双岛时另一方被压是常态），
                // 一律不碰。旧版对所有非 3 模式跑 else 分支：双岛时一方展开、另一方被压(mode=0)，
                // 我们对被压岛强行 unhide pill + snap 改 frame → 框架重新调度 → 两岛每 1-2s 交替
                // 展开/压制（16:53 日志 qy3→xin3→qy3 实锤），长按卡片跟着翻 = 老板实锤"双岛长按
                // 展开乱"（v1.2.8"被压不动"定档扩展到视图同步层）
                BOOL wasExp = (old && [old longLongValue] == 3);
                BOOL exp = (mode == 3);
                if (mode == 1 || mode == 2) WIUpdatePillForMode(bid, mode);
                WIStateLock();   // v1.2.124：两个登记表读一次取锁
                UIView *lead = WILeadViews[bid];
                UIView *pill = WIPillViews[bid];
                WIStateUnlock();
                if (exp) {
                    // 进大窗：填最新内容 + minimalView 药丸视图藏起（防双图标第二来源）
                    if (pill) pill.hidden = YES;
                    if (lead) {
                        UIImageView *iv = (UIImageView *)[lead viewWithTag:101];
                        UIView *dot = [lead viewWithTag:102];
                        [UIView performWithoutAnimation:^{   // v1.2.58 预钉定版：无动画直写
                            if (iv) iv.frame = CGRectMake(33, 8, 24, 24);
                            if (dot) dot.frame = CGRectMake(40, 15, 10, 10);
                            UILabel *senderLb = (UILabel *)[lead viewWithTag:105];
                            if (senderLb) {
                                WIStateLock(); NSString *sn = WILastSender[bid]; WIStateUnlock();   // v1.2.124：状态锁
                                sn = sn ?: @"";
                                if (![senderLb.text isEqualToString:sn]) senderLb.text = sn;
                                senderLb.hidden = NO;
                            }
                            UILabel *timeLb = (UILabel *)[lead viewWithTag:104];
                            if (timeLb) {
                                WIStateLock(); NSDate *snapTime = WILastMsgTime[bid]; WIStateUnlock();   // v1.2.124：状态锁
                                timeLb.text = WITimeString(snapTime);
                                timeLb.hidden = NO;
                            }
                            UILabel *msgLb = (UILabel *)[lead viewWithTag:103];
                            if (msgLb) {
                                WIStateLock(); NSString *t = WILastMsg[bid]; WIStateUnlock();   // v1.2.124：状态锁
                                t = t ?: @"";
                                if (![msgLb.text isEqualToString:t]) msgLb.text = t;
                                msgLb.hidden = NO;
                            }
                        }];
                    }
                } else if (wasExp) {
                    // 从大窗退出（3→1/2/0）：容器复位 + label 藏回 + 药丸视图恢复
                    if (pill) pill.hidden = NO;
                    if (lead) {
                        UIImageView *iv = (UIImageView *)[lead viewWithTag:101];
                        UIView *dot = [lead viewWithTag:102];
                        [UIView performWithoutAnimation:^{   // v1.2.58 预钉定版：无动画直写
                            if (iv) iv.frame = WIPillIconFrame();   // v1.2.119：复位也走同一来源（含左移量）
                            if (dot) dot.frame = CGRectMake((WI_LEAD_PILL_W - 10.0) / 2.0, 11, 10, 10);
                            UILabel *timeLb = (UILabel *)[lead viewWithTag:104];
                            if (timeLb) timeLb.hidden = YES;
                            UILabel *senderLb = (UILabel *)[lead viewWithTag:105];
                            if (senderLb) senderLb.hidden = YES;
                            UILabel *msgLb = (UILabel *)[lead viewWithTag:103];
                            if (msgLb) msgLb.hidden = YES;
                            WISnapToPill(lead, objc_getAssociatedObject(self, &kWITrailingKey));   // 瞬时归位+计数防跳
                        }];
                    }
                }
                // 其余（mode 0/1/-1 且此前不在大窗）：一律不动——框架调度，勿扰
            }
            if (mode == 2 && reason == 1) {
                WILog(@"NATIVE-EL pill UP bid=%@", bid);
                WIFlushPendingPills();   // alert 收起/元素回归 → 待注册的常驻立刻上屏
                // v1.2.124：v1.2.116~123 的几何探针（0.8s 延迟抓取 + sGeomDone 去重集）
                // 已随缝隙工作定档整体删除——UP 分支只剩 flush，零延迟零额外调度。
            } else if (mode == 0 && reason == 4) {
                WILog(@"NATIVE-EL pill DOWN bid=%@", bid);
                // v1.2.8（老板定档）：被压就不动它——alert 显示期（3-5s）结束后框架自然拉回，
                // 不做任何强制上岛，避免打断通知显示。2s 兜底注册 + UP flush 已覆盖时序。
            }
            // v1.2.46：mode 0/-1 一律不动（v1.2.8 老板定档恢复）。v1.2.45 的 DISMISSED
            // 裸清表实锤是安全模式元凶：alert 压制(mode=-1 reason=0)也会命中（13:54:16 日志），
            // 在框架仍追踪元素时释放我们的强引用 → 元素/assertion 提前释放 →
            // 转场结束 purge 时 _invalidatedAssertionForElement: objc_retain 已释放对象 → SIGBUS
            //（21:51:46 崩溃栈实锤）。划掉场景改由 WIRegisterPill 死元素检测 + assertion
            // invalidate hook（框架正式作废后才清，账本一致）承担。
        } @catch (id e) {}
    });
}

// ============ v1.2.88/90 药丸尺寸协商（老板定版"只包住图标"）============
// 根因（dump 实锤 SBPrototypeAdvancedActivityElementViewProvider.h:40）：
// 段容器宽度【不由我们 view 的 frame 决定】，而是框架经 SAUILayoutSpecifying 的
// sizeThatFitsSize:forProvidedView:inLayoutMode: 询问元素"这个 view 想多大"。
// v1.2.90 真凶定位（日志实锤框架只问 LEAD/TRAIL、minimal 零次）：药丸宽度 = 两段之和。
//   · leading 段  → 返回 WI_LEAD_PILL_W（图标 24 + 左右各 1pt）
//   · trailing 段 → 返回计数文本实际渲染宽（v1.2.91 老板定版 B；无计数/隐藏 = 0）
//   · 大窗(3)与其它 view 一律返回原值（卡片布局归框架，不碰）
// v1.2.91 加固：① 删掉 PILLSIZE 诊断打点（使命完成——本方法每帧被调，格式化+落盘纯浪费）；
//   ② 视图一律经 associated object 取（线程安全），不再读 WIPillViews 状态字典——本回调线程
//   不受控，跨线程读写可变字典是 v1.2.40 实锤过的安全模式根因；
//   ③ 删掉已证伪的 minimal 自适应分支（框架从不询问它）。
- (CGSize)sizeThatFitsSize:(CGSize)suggested forProvidedView:(UIView *)v inLayoutMode:(long long)mode {
    (void)suggested;                       // 框架建议尺寸不参与决策（我们按内容返宽）
    CGSize orig = %orig;
    // v1.2.97 优化：只有药丸态(mode=2)参与宽度协商 → 其余模式直接原样返回，
    // 连下面两次 associated object 读取都省掉（本方法每帧被框架调用，v1.2.89 实测单会话 174 次）。
    if (mode != 2) return orig;
    UIView *lead = objc_getAssociatedObject(self, &kWILeadingKey);
    UILabel *trail = objc_getAssociatedObject(self, &kWITrailingKey);
    if (!lead && !trail) return orig;      // 非我们的元素：完全沿用框架默认实现
    CGFloat hh = (orig.height > 1.0) ? orig.height : WI_PILL_H;   // 高度返 0 框架无所适从
    if (v == lead) return CGSizeMake(WI_LEAD_PILL_W, hh);
    if (v == (UIView *)trail) {            // 计数段：数字实际渲染宽（隐藏/无文本 = 0）
        if (trail.hidden || ![trail.text length]) return CGSizeMake(0.0, hh);
        // v1.2.121：回到纯数字宽——120 实测段宽协商对胶囊总宽零影响（189 纹丝不动），
        // 右边缝隙老板 123 定档放弃（保持系统默认），这里只表达内容尺寸
        return CGSizeMake(WITrailWidthForText(trail.text), hh);
    }
    return orig;
}

// ⛔ v1.2.133：preferredEdgeOutsetsForLayoutMode:suggestedOutsets:maximumOutsets: 整体删除。
// v1.2.132 实机日志实锤这条元素层协议对药丸总宽 W 零影响：返回值从 -18.00 改到 -12.33，
// 但 GAP-D LAYOUT 的 W 恒 185.00（pad 8/6/2 三档全一样）。加上 v1.2.120「段宽协商对总宽
// 零影响」、v1.2.121「outsets 只被部分采纳」，元素层两次半实锤 → 此路封死，别再回来试。
// 框架回落原生实现（行为零变化）。134 起真正动 W 的落点见下方 R / M 两档（133 的 W/S 已判死刑）。

// 药丸（最小态）视图：图标 + 计数（直接返回自己的紧凑视图，v1.1.0 实测药丸由 leading+trailing 拼成）
// 注意：本 getter 每帧布局都会被调（日志实测每秒几十次），里面严禁做日志/IO/系统调用
- (id)minimalView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;   // v1.2.59 铁律：框架自建实例（无我们 bid 标记）一律走原生内容

    // v1.2.124：锁内读；构建放锁外（WIBuildPillView 内部自取锁，持锁调用会死锁）；
    // 写回再取锁。双线程同时构建时后写覆盖前写，被覆盖实例失去引用自然回收，
    // 框架只消费 getter 返回值，一致性无虞。
    WIStateLock();
    UIView *v = WIPillViews[bid];
    WIStateUnlock();
    if (!v) {
        v = WIBuildPillView(bid);
        WIStateLock();
        WIPillViews[bid] = v;
        WIStateUnlock();
    }
    return v;
}

// 药丸左段：来源 App 图标
// v1.2.51 哑 getter 铁律：这里只负责"首次建容器+一次性装内容"，绝不按 mode 做任何
// 重建/复位逻辑——框架收起/展开不保证再调本 getter（IMG_5862 实锤），依赖它同步状态
// 必然失步。mode 同步全部由 setLayoutMode hook 事件驱动承担（见上）
- (id)leadingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;   // v1.2.59 铁律：框架自建实例一律走原生内容（否则双岛空白卡）
    UIView *v = objc_getAssociatedObject(self, &kWILeadingKey);
    if (!v) {
        v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, WI_LEAD_PILL_W, 32)];   // v1.2.90：药丸态 leading 段宽
        v.backgroundColor = [UIColor clearColor];
        // v1.2.119：必须不裁剪——图标要向左溢出容器 7pt 才能贴到胶囊左缘（整条视图链 clips=0，实测不裁）
        v.clipsToBounds = NO;
        objc_setAssociatedObject(self, &kWILeadingKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        WIInstallLeadingContent(v, bid);
    }
    // v1.2.124：登记读写收进状态锁（本 getter 在布局线程，WIUpdatePill 在主线程读）
    WIStateLock();
    if (WILeadViews[bid] != v) WILeadViews[bid] = v;
    WIStateUnlock();
    return v;
}

// 药丸右段：未读计数（v1.2.0：直接返回自己视图，替换原生 "Star Demo" 文字）
// v1.2.36：showCount 关 → 不显示数字，图标段照常
// v1.2.37：占位必须是 UILabel（安全模式实锤：框架 _updateLabel:forLayoutMode: 对
// trailing 段发 label 消息，普通 UIView 不认识选择器 → SIGABRT 三连崩）
// v1.2.46：显隐判定读框架元素实时 layoutMode（WILiveMode），不依赖自维护状态表
// v1.2.50 单实例铁律（IMG_5861 实锤）：v1.2.46 的"独立空占位键"在 mode 切换时给框架
// 换了不同实例，框架缓存旧计数 label 继续显示 = 幽灵"7"。修法：永远返回同一个 label，
// 无计数态用 hidden=YES + 零宽表达，计数态当场恢复宽度和文本——实例恒一，无残留
- (id)trailingView {
    NSString *bid = WIBidOf(self);
    if (!bid) return %orig;
    long long liveMode = WILiveMode(self);
    // v1.2.51：大窗(3)也显示计数（老板定版布局：大窗右上角放计数，时间显示已下线）
    // v1.2.61：大窗计数继续用原生这个 label（不新建），只由转场回调把它的落点从
    // 灵动岛药丸位置（被摄像头挡住显示不全，老板截图实锤"白点就是 1"）挪到
    // 时间正下方、与发送人同行的位置
    BOOL showCnt = (WIPrefShowCount && (liveMode == 2 || liveMode == 3));
    UILabel *lb = objc_getAssociatedObject(self, &kWITrailingKey);
    if (!lb) {
        lb = (UILabel *)WIBuildCountView(bid);
        objc_setAssociatedObject(self, &kWITrailingKey, lb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!showCnt) {
        // 隐藏态：清缓存键（恢复显示时必然重建），hidden + 零宽表达
        objc_setAssociatedObject(lb, &kWITrailCountKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!lb.hidden || lb.frame.size.width != 0) {
            lb.hidden = YES;
            CGRect hf = lb.frame;
            if (hf.size.width != 0) { hf.size.width = 0; lb.frame = hf; }
        }
        return lb;
    }
    // ⭐ v1.2.91 CPU：本 getter 每帧被布局调（每秒几十次）。计数与显隐都没变 → 直接返回，
    // 跳过 stringWithFormat + Core Text 测量 + frame 写（v1.2.40"没变不动"纪律的延伸）。
    // 缓存键 = 已渲染的计数值；隐藏态会清空，所以恢复显示时必然重建。
    WIStateLock(); NSInteger count = [WICounts[bid] integerValue]; WIStateUnlock();   // v1.2.124：状态锁（布局线程读）
    if (count < 1) count = 1;
    NSNumber *cached = objc_getAssociatedObject(lb, &kWITrailCountKey);
    if (cached && [cached integerValue] == count && !lb.hidden) return lb;
    if (lb.hidden) lb.hidden = NO;
    NSString *t = ([bid isEqualToString:@"unknown"]) ? @"●" : [NSString stringWithFormat:@"%ld", (long)count];
    if (![lb.text isEqualToString:t]) lb.text = t;
    // v1.2.91 定版B：药丸态(2)宽度 = 数字实际渲染宽（一位数比原固定 20 更窄），与
    // sizeThatFits 协商同源；大窗态(3)的落点/宽度由转场回调与 _updateLabel: 专门摆位
    //（贴时间行右缘），本 getter 不接管几何，免与它们互相覆盖。
    if (liveMode == 2) {
        // v1.2.121：label 宽 = 数字内容宽（120 的 +6 实锤被框架每帧重设掉，无效；
        // 123 右边缝隙整体放弃，这里只保证内容宽准确）
        CGFloat tw = WITrailWidthForText(t);
        CGRect f = lb.frame;
        if (fabs(f.size.width - tw) > 0.5) { f.size.width = tw; lb.frame = f; }
    }
    objc_setAssociatedObject(lb, &kWITrailCountKey, @(count), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return lb;
}

// v1.2.62：大窗计数变大字的根因——框架切布局模式时经本方法重设 trailing 字体/文本
//（dump 实锤方法存在；v1.2.37 崩溃实锤它会向 trailing 发 label 消息），大窗态给的是
// 原生大号字体 → 老板实锤"数字太大"。修法：框架改完我们就改回来——大窗(3)用发送人
// 同款字体（老板定版"和发消息人一样大"），其余模式恢复药丸字体。恒一 label 不换实例
- (void)_updateLabel:(id)arg0 forLayoutMode:(long long)mode {
    %orig;
    NSString *bid = WIBidOf(self);
    if (!bid) return;
    UILabel *tlb = objc_getAssociatedObject(self, &kWITrailingKey);
    if (!tlb || tlb != arg0) return;   // 只管我们自己的计数 label
    if (mode == 3) {
        UIView *lead = objc_getAssociatedObject(self, &kWILeadingKey);
        UILabel *senderLb = (UILabel *)[lead viewWithTag:105];
        UIFont *f = senderLb.font ?: [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        if (tlb.font != f) tlb.font = f;
        tlb.textAlignment = NSTextAlignmentRight;
        // v1.2.63：颜色/透明度跟时间 label 现取（老板实锤计数纯白、时间带 0.72 透明显灰，
        // 两色必须统一）——不加单独一套色值
        UILabel *timeLb = (UILabel *)[lead viewWithTag:104];
        if (timeLb) { tlb.textColor = timeLb.textColor; tlb.alpha = timeLb.alpha; }
    } else {
        UIFont *pf = WIPillFont();
        if (tlb.font != pf) tlb.font = pf;
        tlb.textAlignment = NSTextAlignmentLeft;   // v1.2.123：药丸态对齐回系统默认（右移已放弃）
        tlb.textColor = [UIColor whiteColor];
        tlb.alpha = 1.0;   // 药丸态恢复原生纯白
    }
}

// 唯一标识
- (id)elementIdentifier {
    NSString *bid = WIBidOf(self);
    if (bid) return [NSString stringWithFormat:@"com.notifisland.persist.%@", bid];
    return %orig;
}

// 锁屏也显示（常驻）——v1.2.45：跟"锁屏显示常驻"开关（默认开=现状；关=锁屏不显示）
// v1.2.46：打点确认框架是否真的来问（老板实测开关关了锁屏仍显示，需定位真正闸门）
- (BOOL)_canShowWhileLocked {
    NSString *lsBid = WIBidOf(self);
    if (lsBid) {
        return WIPrefShowOnLockscreen;
    }
    return %orig;
}

// 点击事件（v1.1.0 日志实测：框架只发 event=0，原生原型对 0 的默认行为是展开大岛）
// v1.2.0：拦截 event=0 → 跳 App + 下屏，return YES 不走 %orig（阻止展开）
- (BOOL)handleElementViewEvent:(long long)event {
    NSString *bid = WIBidOf(self);
    if (bid) {
        WILog(@"NATIVE-EL handleElementViewEvent=%lld bid=%@", event, bid);
        dispatch_async(dispatch_get_main_queue(), ^{
            // v1.2.21：先 invalidate（主线程同步完成，框架 assertion 清干净）再 launch——
            // 反过来时 launch 在后台队列与 invalidate 同时动框架 assertion 体系，
            // v1.2.20 实机 12:53:04 点药丸后安全模式（launched via 未打出 = 崩在竞态窗口）
            WIInvalidatePill(bid);
            // v1.2.128 A 方案：激活挪到下一个 runloop turn——invalidate 与 App 激活转场
            // 同帧撞车时，框架的拆元素处理会被转场打断/丢失（老板 10-25 实锤：点药丸开
            // App 后药丸不消失、锁一下屏才消失；全天 53 次 tap 4 次僵尸）。铁律不变：
            // invalidate 仍先行且主线程同步完成，launch 只晚一个 turn，比原来更不撞。
            dispatch_async(dispatch_get_main_queue(), ^{
                // v1.2.105：只走原生 actionRunner（1.2.104 实测唯一命中链）；拿不到 action 才冷启动兜底
                if (!WIActivateNativeNotification(bid)) WILaunchApp(bid);
            });
        });
        return YES;
    }
    return %orig(event);
}

// v1.2.52 根因修复（老板实锤"展开多大药丸就多宽"）：本回调收起方向也会带着尺寸再进
// 一次，v1.2.51 无守卫盲目拉宽 → LEAD-SYNC 复位 32x32 执行了又被这里覆盖回全宽。
// 修法：异步执行时按实时 mode 决定——大窗(3)拉宽+摆消息；否则一律复位 32x32+藏消息
- (void)contentProviderWillTransitionToSize:(CGSize)size inContainerView:(id)containerView transitionCoordinator:(id)coordinator {
    %orig;
    NSString *bid = WIBidOf(self);
    if (!bid) return;
    UIView *v = objc_getAssociatedObject(self, &kWILeadingKey);
    if (!v) return;
    CGSize s = size;
    // v1.2.55 主线程同步（异步=连锁转场慢滑根因）；v1.2.58 预钉：无动画直写 model 值
    void (^work)(void) = ^{
        [UIView performWithoutAnimation:^{
        UILabel *msgLb = (UILabel *)[v viewWithTag:103];
        // v1.2.69：副岛假展开修复（18:37:14 探针实锤 xin 407x112 live=3 → 下一帧 37x37 live=3）
        // 框架给副岛发了大卡尺寸又立刻收回小圆点，layoutMode 却仍报 3 → 我们按 407 宽摆的
        // 图标/文字塞进 37x37 容器 → 半个图标+空白=副岛"一直有问题"（同 v1.2.60 陷阱）。
        // 改为尺寸驱动：只有 mode==3 且尺寸真的是大卡才按大窗摆。大窗实测 407x112，
        // 小岛/药丸/被压态最高仅 39（133x39、170x39、159x37、37x37），门槛取 100x60 余量充足
        BOOL bigCard = (s.width >= 100.0 && s.height >= 60.0);
        if (WILiveMode(self) == 3 && bigCard) {
            // v1.2.73：卡片实测宽度记录（黑卡真身 407x112）——副岛假展开摆位要用卡宽，
            // 参数只报 37x37 不可信，任何岛报大卡时更新全局
            //（v1.2.91：高度只写不读，字段已删）
            WICardWidth = s.width;
            CGRect f = v.frame;
            f.size = s;
            // v1.2.67（老板定版"直接让容器原点不要变"）：展开时把容器原点一并钉死左上角。
            // 药丸态容器是 32x32，双岛场景框架按更高的卡片布局会把它往下放（origin.y>0），
            // 只改 size 不改 origin → 偏移残留 → 我们锚顶的内容整包下沉（单岛不漂双岛漂）。
            // 这里只是给容器 frame 赋个值，没有子类、没有 layoutSubviews、没有兜底补偿
            f.origin = CGPointZero;
            v.frame = f;
            if (msgLb) {
                // v1.2.56：消息下移让位发送人行（y 28→56），最多两排不变
                // v1.2.57：x 12→18 与图标对齐（老板实机截图定版：消息太靠左不好看）
                msgLb.frame = CGRectMake(33, 56, s.width - 45, MAX(18, s.height - 62));
                WIStateLock(); NSString *t = WILastMsg[bid]; WIStateUnlock();   // v1.2.124：状态锁
                t = t ?: @"";
                if (![msgLb.text isEqualToString:t]) msgLb.text = t;
            }
            UILabel *senderLb = (UILabel *)[v viewWithTag:105];
            if (senderLb) {
                senderLb.frame = CGRectMake(33, 38, s.width - 45, 16);
                WIStateLock(); NSString *sn = WILastSender[bid]; WIStateUnlock();   // v1.2.124：状态锁
                sn = sn ?: @"";
                if (![senderLb.text isEqualToString:sn]) senderLb.text = sn;
            }
            // v1.2.54：时间 label 钉右上角（按真实卡宽）+ 刷新内容；v1.2.55 左移 20pt（老板定版）
            UILabel *timeLb = (UILabel *)[v viewWithTag:104];
            if (timeLb) {
                timeLb.frame = CGRectMake(s.width - 116, 10, 94, 16);
                WIStateLock(); NSDate *cpTime = WILastMsgTime[bid]; WIStateUnlock();   // v1.2.124：状态锁
                NSString *ts = WITimeString(cpTime);
                if (![timeLb.text isEqualToString:ts]) timeLb.text = ts;
            }
            // v1.2.62（老板定版"跟着发件人走，不要单独一套"）：不再写死 y=30，
            // y/字体全部从发送人 label 现取——y 与发送人行垂直居中，右缘与时间
            // label 右缘对齐，中间自然空出消息区。尺寸仍保持原生 20x32 不动
            //（v1.2.53 实锤动宽度框架就不摆它）
            UILabel *tlb = objc_getAssociatedObject(self, &kWITrailingKey);
            if (tlb) {
                UILabel *senderLb = (UILabel *)[v viewWithTag:105];
                UILabel *timeLb = (UILabel *)[v viewWithTag:104];
                CGRect sf = senderLb ? senderLb.frame : CGRectMake(33, 38, s.width - 45, 16);
                if (senderLb && tlb.font != senderLb.font) tlb.font = senderLb.font;   // 和发送人一样大
                // v1.2.63：颜色/透明度跟时间 label 现取（时间=白字0.72透明显灰，计数原来
                // 纯白显白，老板实锤必须统一）
                if (timeLb) { tlb.textColor = timeLb.textColor; tlb.alpha = timeLb.alpha; }
                CGRect tf = tlb.frame;
                tf.size = CGSizeMake(20, 32);
                tf.origin.y = sf.origin.y + (sf.size.height - tf.size.height) / 2.0;   // 跟发送人行走
                tf.origin.x = (timeLb ? CGRectGetMaxX(timeLb.frame) : s.width - 22) - tf.size.width;  // 右缘跟时间对齐（时间已左移10）
                tlb.frame = tf;
                if (fabs(tlb.transform.tx) > 0.1) tlb.transform = CGAffineTransformIdentity;   // v1.2.119：大窗不带药丸右移
            }
        } else if (WILiveMode(self) == 3) {
            // v1.2.73 副岛假展开定版（老板拍板"位置摆成展开状态那种：左边图标 右上角计数"）。
            // 卡实测 407x112（71 real 探针实锤：黑卡=框架卡片，参数只报 37x37）。
            // 图标 (18,8) 与主岛展开一致（垂直居中=y40 撞摄像头，老板实锤"垂直居中是摄像头"）；
            // 计数放右上角时间槽（cw-52,8，主岛时间实测该区可见，摄像头在卡中部）
            UILabel *tlb = objc_getAssociatedObject(self, &kWITrailingKey);
            WISnapToPill(v, tlb);
            [UIView performWithoutAnimation:^{
                CGRect f = v.frame;
                f.origin = CGPointMake(29.0, 4.0);   // 图标在 v 内 (4,4) → 绝对 (33,8) 与主岛展开一致(左内容+15pt)
                v.frame = f;
                if (tlb) {
                    CGRect tf = tlb.frame;
                    tf.origin.x = WICardWidth - 42.0;   // 右上角时间槽左移10pt(离右缘远一点)
                    tf.origin.y = 8.0;
                    tf.size = CGSizeMake(20.0, 32.0);
                    tlb.frame = tf;
                    if (fabs(tlb.transform.tx) > 0.1) tlb.transform = CGAffineTransformIdentity;   // v1.2.119：假展开同样清偏移
                }
            }];
        } else {
            WISnapToPill(v, objc_getAssociatedObject(self, &kWITrailingKey));   // 收起方向：立即回药丸尺寸+计数防跳
        }
        }];   // v1.2.58 performWithoutAnimation 收口
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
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
    // v1.2.45：跟"锁屏显示常驻"开关——默认开=不抑制（现状）；关=锁屏 coversheet 一并压掉
    // v1.2.48：LOCK-GATE 诊断打点删除（老板实锤锁屏开关已生效，打点使命完成）。本方法被
    // 框架每秒几十次轮询调用，打点在场=持续格式化字符串+落盘的纯 CPU 浪费，还淹没关键事件
    return !WIPrefShowOnLockscreen;
}
%new
- (BOOL)shouldSuppressElementWhilePresentingAppWithBundleId:(id)bid {
    // v1.2.17：一律回 NO，零副作用。v1.2.16 的"可见+框架问询=用户打开 App"是误判机器：
    // 药丸自己显示在岛上时框架也会带着它自己的 bid 来问（自己呈现自己也算 presenting），
    // UP 同秒 SUPPRESS-activate→INVALIDATED→DOWN，qy/xin 全部自杀（日志 11:38:36、
    // 11:39:31、11:56:05 三连实锤）。此回调语义上无法区分"用户打开 App"。
    // "用户打开 App 下岛"由 FBScene activateWithTransitionContext: hook 精准承担（已有通道）。
    return NO;
}

%end

// ---------- PiP 蹭车观察（已废弃） ----------
// v1.2.11 拆+重注册死元素 → invalidate 的 transition 打断 PiP 录制（实机证伪）。
// v1.2.12 改零动作只观察；v1.2.45 老板定档：PiP 不再观察，探针通道整体废弃。
// ---------- v1.2.45：assertion 失效 hook（用户划掉药丸的第二保险通道） ----------
// 用户在岛上滑动划掉常驻药丸时框架经此通道废 assertion（setLayoutMode 的 DISMISSED
// 检测为主通道，这里兜底防框架走旁路）。反查是我们元素的 assertion 就清全部状态，
// 否则死 assertion 残留 → 下次通知 WIRegisterPill 见"已有"跳过 → 永不常驻（老板实锤 bug）。
%hook SAUIElementAssertion
- (void)invalidateWithReason:(id)reason layoutModeChangeReason:(NSInteger)changeReason {
    %orig;
    // 回调线程不受控（框架可能任意线程调）——反查与清理全部收口主队列，
    // 防与主线程的状态表读写相撞（v1.2.40 跨线程字典读写实锤过会崩）
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // v1.2.126：allKeys 快照收进锁（旧版锁外调 allKeys = v1.2.124 flush 快照
            // 模式不一致的漏网点；本块虽在主线程，统一策略 + 静态可验证）
            WIStateLock(); NSArray *wiAssertKeys = [WIAssertions allKeys]; WIStateUnlock();
            for (NSString *bid in wiAssertKeys) {
                WIStateLock(); BOOL wiAssertionIsSelf = (WIAssertions[bid] == self); WIStateUnlock();   // v1.2.124：状态锁
                if (wiAssertionIsSelf) {
                    WILog(@"ASSERT-INVALIDATED bid=%@ reason=%@", bid, reason);
                    WICleanupPillState(bid);
                    break;
                }
            }
        } @catch (id e) {}
    });
}
%end

// ---------- 设置页状态（v1.2.35：jbroot 绝对路径直读 plist 文件，Choicy 同款） ----------
// plist: <jbroot>/var/mobile/Library/Preferences/com.huhansibuxin.notificationislandpersist.plist
//   enabled      总开关（默认 YES）
//   logging      调试日志（默认 NO）
//   enabledApps  常驻 App bid 数组（AltList ATLApplicationListMultiSelectionController 写入）；
//                key 不存在（从未打开过选择页）时默认微信/QQ 常驻，key 一旦存在以数组为准
// v1.2.28-34 踩坑史（读侧）：NSUserDefaults suiteName 在 roothide 隐根下读不到——
// 设置进程（RootHidePatcher 处理过）把域文件写进 jbroot 随机串内部，SB 的 cfprefsd
// suiteName 通道看的是 rootfs 层空域（实锤：jbroot 里 enabledApps 已存好，SB 仍报
// not whitelisted）。Choicy 自己的 Tweak.c 也不用 suiteName，用 JBROOT_PATH 拼绝对
// 路径直读文件——照抄。文件直读无 cfprefsd 缓存，Darwin 通知触发重读即热加载。
#define WIPREFS_DOMAIN     @"com.huhansibuxin.notificationislandpersist"
static NSMutableSet<NSString *> *WIPersistentBIDs = nil; // 白名单：允许常驻的 bid（WIPrefEnabled/WIPrefLogging 定义在文件头日志区）

// 运行时定位 prefs plist：dladdr 自定位本 dylib 真实加载路径（<jbroot>/usr/lib/TweakInject/…）
// 掐出越狱根，Relaxin 重启随机串自动适配（v1.2.33 prefs bundle 已用同款逻辑实测可用）；
// 掐不出来兜底 /var/jb 符号链接。绝不硬编码 jbroot 系路径。
static NSString *WIJbrootPrefsPath(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *jbroot = nil;
        Dl_info info;
        if (dladdr((void *)&WIJbrootPrefsPath, &info) && info.dli_fname) {
            NSString *selfPath = [NSString stringWithUTF8String:info.dli_fname];
            NSRange r = [selfPath rangeOfString:@"/usr/lib/TweakInject/"];
            if (r.location != NSNotFound) jbroot = [selfPath substringToIndex:r.location];
        }
        if (!jbroot) jbroot = @"/var/jb"; // 兜底符号链接（rootless 直通，roothide 兼容 shim）
        path = [jbroot stringByAppendingFormat:@"/var/mobile/Library/Preferences/%@.plist", WIPREFS_DOMAIN];
        WILog(@"PREFS path resolved: %@", path);
    });
    return path;
}

static void WIReadPrefs(void) {
    @try {
        // v1.2.35：直读 jbroot 内 plist 文件（设置侧 AltList/开关经 cfprefsd 落盘后此文件即权威）
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:WIJbrootPrefsPath()];
        id en = d[@"enabled"];
        WIPrefEnabled = en ? [en boolValue] : YES;
        id lg = d[@"logging"];
        WIPrefLogging = lg ? [lg boolValue] : NO;
        // v1.2.36：药丸样式开关（缺键默认开——历史行为）
        id sc = d[@"showCount"];
        WIPrefShowCount = sc ? [sc boolValue] : YES;
        // v1.2.45：锁屏显示常驻（默认开=现状行为）
        id sl = d[@"showOnLockscreen"];
        WIPrefShowOnLockscreen = sl ? [sl boolValue] : YES;
        // v1.2.75：横屏常驻副岛（默认开=横屏补一个只带图标的小岛；关=横屏什么都不显示）
        id lsc = d[@"showInLandscape"];
        WIPrefShowInLandscape = lsc ? [lsc boolValue] : YES;
        // v1.2.134：D / R / M 三个独立开关 + 一个共用的右留白数值（钳 0~12，防 107/108 撑屏重演）
        id gd = d[@"gapModeD"];  WIPrefGapD = gd ? [gd boolValue] : NO;
        id gr = d[@"gapModeR"];  WIPrefGapR = gr ? [gr boolValue] : NO;
        id gm = d[@"gapModeM"];  WIPrefGapM = gm ? [gm boolValue] : NO;
        id gdp = d[@"gapDPad"];
        if ([gdp respondsToSelector:@selector(doubleValue)]) {
            double v = [gdp doubleValue];
            if (v >= 0.0 && v <= 12.0) WIGapDPad = v;
        }
        WIGapLogBudget = 60;   // 每切一次开关重开诊断额度
        WILog(@"GAP-CFG D=%d R=%d M=%d pad=%.1f origPad=%.2f delta=%.2f",
              WIPrefGapD, WIPrefGapR, WIPrefGapM, WIGapDPad, WIGapOrigPad, WIGapDelta());
        // 切开关/改数值后请求一次岛布局：R 需要框架重新 setFrame，M 需要重算 mask。
        // 只发一次 setNeedsLayout（事件驱动），绝不起定时器/heartbeat。
        if (WIGateOpen && WIApertureVC) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @try { [[WIApertureVC view] setNeedsLayout]; } @catch (id e) {}
            });
        }
        // v1.2.97：上岛延迟秒数（键不存在 = 保持默认 2.0；数字/字符串都收，范围钳 1~60）
        id dl = d[@"delay"];
        if ([dl respondsToSelector:@selector(doubleValue)]) {
            double dv = [dl doubleValue];
            if (dv >= 1.0 && dv <= 60.0) WIPrefDelay = dv;
        }
        // v1.2.82：横屏岛落点 = 物理面板坐标（数字=竖幅截图逻辑坐标 /3 直读；v1.2.79 的
        // landscapeRightInset/TopInset 语义与公式拧 180° 已废弃，换 landscapeX/Y 直观语义）
        id lx = d[@"landscapeX"];
        if ([lx isKindOfClass:[NSString class]] && [lx length]) {
            CGFloat v = [lx floatValue];
            if (v >= 0.0 && v <= 430.0) WILandX = v;
        }
        id ly = d[@"landscapeY"];
        if ([ly isKindOfClass:[NSString class]] && [ly length]) {
            CGFloat v = [ly floatValue];
            if (v >= 0.0 && v <= 932.0) WILandY = v;
        }
        // v1.2.124：白名单重建收进状态锁——本函数在 ctor（NC hook 装好后）执行，
        // 与通知线程的 containsObject 读（1975 行）存在理论竞态窗口
        WIStateLock();
        [WIPersistentBIDs removeAllObjects];
        // AltList 多选页把"开着开关的 App bid 数组"整体写进 enabledApps：
        // 键值一变（Darwin 通知触发重读）→ 白名单即时更新，选中即常驻、取消即不常驻
        NSArray *apps = d[@"enabledApps"];
        if ([apps isKindOfClass:[NSArray class]] && apps.count) {
            for (NSString *b in apps) {
                if ([b isKindOfClass:[NSString class]] && b.length) [WIPersistentBIDs addObject:b];
            }
        } else {
            // 选择页从未保存过：默认微信 + QQ 常驻（老板指定）
            [WIPersistentBIDs addObjectsFromArray:@[ @"com.tencent.xin", @"com.tencent.mqq" ]];
        }
        WIStateUnlock();
    } @catch (id e) {}
}

// v1.2.128：prefs 热生效（老板 10-25 实锤要求"日志开关必须生效，关闭时不要让它写"）。
// 机制：VNODE dispatch source 事件驱动监听 jbroot plist——零轮询零定时器，只在文件被
//   写/替换时醒来。设置页（AltList）经 cfprefsd 落盘是"写临时文件 + rename 原子替换"：
//   旧 inode 收 EV_RENAME/EV_DELETE → 取消旧源（cancel handler 关旧 fd）、按路径重开
//   新源，并立刻补读一次（新文件此刻已就位）；EV_WRITE/EV_ATTRIB → 直接重读。
// ⚠️ 安全边界（与 v1.2.38 事故的区别）：本路径只重读 pref 变量、零视图操作、不拆药丸。
//   v1.2.38 下线的"整套热刷新"死在"重读后立刻 INVALIDATE 拆当前药丸"（Star Demo 回退
//   + 图标残留实锤），本次刻意不碰任何视图，故 logging 等开关切了立即生效、不 Respring。
//   白名单重建沿用 WIReadPrefs 内部的状态锁（v1.2.124 起重建全程持锁，任意队列调用安全）。
// 装载期（ctor）装一次；plist 不存在（从未保存过设置）则不装，维持装载期默认值。
static void WIArmPrefsWatch(void) {
    NSString *path = WIJbrootPrefsPath();
    if (![path length]) return;
    // iOS SDK 无 O_EVPONLY（macOS 专有）→ O_RDONLY：plist 在 mobile 家目录、SpringBoard
    // 同 uid（501）可读；VNODE 源用读 fd 监听写/替换事件没有问题
    int fd = open([path fileSystemRepresentation], O_RDONLY);
    if (fd < 0) return;   // 文件不存在（从未保存过设置）→ 不装，boot 值生效
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!src) { close(fd); return; }
    dispatch_source_set_event_handler(src, ^{
        unsigned long f = dispatch_source_get_data(src);
        if (f & (DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE)) {
            // 原子替换：旧 inode 作废 → 取消旧源、重开新路径；rename 完成时新文件已就位，补读一次
            dispatch_source_cancel(src);
            WIArmPrefsWatch();
            WIReadPrefs();
            WILog(@"PREFS-RELOAD (plist replaced) logging=%d enabled=%d", WIPrefLogging, WIPrefEnabled);
            return;
        }
        WIReadPrefs();
        WILog(@"PREFS-RELOAD logging=%d enabled=%d showCount=%d", WIPrefLogging, WIPrefEnabled, WIPrefShowCount);
    });
    dispatch_source_set_cancel_handler(src, ^{ close(fd); });
    dispatch_resume(src);
}

// v1.2.38：实时生效整套下线（老板拍板"做不到就注销生效"）——实测切开关热刷新
// INVALIDATE 拆药丸会引发原生 Star Demo 回退 + 图标残留错乱；prefs 只在加载时读一次，
// 修改设置后注销（Respring）生效，链路简单可靠。
// v1.2.128 修订：logging 等标量开关改为 vnode 热生效（见 WIArmPrefsWatch）——当年的事故
// 根因是"重读后拆药丸"的视图联动，本次只重读变量不碰视图，故安全。涉及拆药丸/重排的
// 语义（白名单增删后的呈现变化）仍以下一事件自然消化，不做强制刷新。

// ---------- Hook 通知到达（只读，不改原生显示） ----------
// 通知到达统一入口（v1.2.19：计数只走 bulletin 这一路；banner 路不带 count）。
// v1.2.18 实机日志钉死：每条真实消息 bulletin 先入库、banner 后到，双路都计数 = 翻倍。
// v1.2.28：黑名单删除——白名单语义天然覆盖（不在 enabledApps = 不常驻），无需第二张网。
static void WINotificationArrived(NSString *bid, BOOL count) {
    if (!bid || ![bid length]) bid = @"unknown";
    if (!WIPrefEnabled) return; // 总开关关：全链路零痕迹
    WIStateLock(); BOOL wiWhitelisted = [WIPersistentBIDs containsObject:bid]; WIStateUnlock();   // v1.2.124：状态锁（本函数线程不受控）
    if (!wiWhitelisted) { // v1.2.25：白名单外不常驻（老板语义：打开=常驻，关闭=不常驻）
        WILog(@"NOTIF skipped bid=%@ (not whitelisted)", bid);
        return;
    }
    if (count) {
        // v1.2.124：读改写一次取锁（本函数线程不受控，与主线程/布局线程的访问互斥）
        WIStateLock();
        NSInteger c = [WICounts[bid] integerValue] + 1;
        WICounts[bid] = @(c);
        WIStateUnlock();
        WILog(@"NOTIF arrived bid=%@ count=%ld", bid, (long)c);
    }
    // v1.2.2：收到通知立刻后台预取图标（DYN 同款时机——视图 getter 零重活的前提）
    WIFetchIconAsync(bid);
    WIStateLock(); BOOL wiHasAssertion2 = (WIAssertions[bid] != nil); WIStateUnlock();   // v1.2.124：状态锁
    if (wiHasAssertion2) {
        // v1.2.47：划掉检测前移（v1.2.46 修复失效的根因）——v1.2.46 把死元素检测放在
        // WIRegisterPill 里，但本入口在残留 assertion 存在时直接 WIUpdatePill 后提前
        // return，WIRegisterPill 根本不会被调（STALE-DEAD 全天零条实锤）。用户划掉药丸
        // 后框架走自己的拆除通道（不走我们 hook 的 assertion invalidate，ASSERT-INVALIDATED
        // 全天零条），表里残留死 assertion → 后续每条通知都在给已脱离视图树的死视图刷数字，
        // 永不再常驻，必须打开一次 App（SCENE-FOREGROUND → WIInvalidatePill）才恢复。
        // 修法：通知入口先行判定药丸视图已脱离视图树（window==nil）= 元素已被划掉，
        // 立即走框架正式作废通道清账本，再走正常注册重建。判定口径与 v1.2.46 一致
        //（视图缺失≠死亡：元素可能已注册但还没被框架首次布局要视图，不误杀）。
        WIStateLock(); UIView *oldPill = WIPillViews[bid]; WIStateUnlock();   // v1.2.124：状态锁
        if (oldPill && oldPill.window == nil) {
            // v1.2.49：计数保留判定（老板实测"发着发着清零重计"根因）——WILastMode 0/-1 =
            // 元素是框架压制期拆的（非用户划掉），计数必须延续；2/1/3 = 药丸可见时消失 =
            // 用户划掉（已处理），维持"从 1 重计"原语义。快照在作废前取，作废清账后回填
            WIStateLock(); long long lm = WILastMode[bid] ? [WILastMode[bid] longLongValue] : 99; WIStateUnlock();   // v1.2.124：状态锁
            // v1.2.127：lm==99 = 框架从未调度过本元素 = "注册后等呈现"的正常窗口
            // （alert 显示期元素被压不上屏 / 框架尚未首次布局）。没上过屏的元素用户
            // 无从划掉 ⇒ 绝不是死元素。旧版把 lm==99 一并判死：连发消息时"注册后
            // 2s 内又来通知"必中（13:28:29 实锤两连发触发两轮无谓 invalidate+
            // re-register，计数被清成 (null) 再重计；且 invalidate 与框架转场
            // 竞态是 v1.2.45 SIGBUS 实锤过的崩点）。lm==99 落到下方 WIUpdatePill
            // 等框架呈现（alert 收起 → setLayoutMode(2,1) → UP → flush 自然上屏）。
            if (lm != 99) {
                BOOL keepCount = (lm == 0 || lm == -1);
                WILog(@"STALE-DEAD on notif bid=%@ (view detached, lastMode=%lld), invalidate + re-register", bid, lm);
                dispatch_async(dispatch_get_main_queue(), ^{
                    @try {
                        WIStateLock(); NSNumber *savedCount = keepCount ? WICounts[bid] : nil; WIStateUnlock();   // v1.2.124：状态锁
                        WIInvalidatePill(bid);
                    if (savedCount) { WIStateLock(); WICounts[bid] = savedCount; WIStateUnlock(); }   // v1.2.124：状态锁
                    WIRegisterPill(bid);
                } @catch (id e) { WILog(@"STALE-DEAD re-register exception: %@", e); }
            });
                return;
            }   // if (lm != 99)：lm==99 不判死，落到下方 WIUpdatePill 等框架呈现
        }
        dispatch_async(dispatch_get_main_queue(), ^{ WIUpdatePill(bid); });
        return;
    }
    // v1.2.8：兜底 6s→2s（老板定档）。2s 注册时自身 alert 通常还在显示，药丸被框架压着
    // 不抢屏；alert 收起瞬间框架自然把它 UP——正好实现"alert 收回时上岛"。
    // v1.2.97：改读加载期静态量（原来这里每条通知都走一次注定为 nil 的 NSUserDefaults 跨进程查询）
    NSTimeInterval delay = WIPrefDelay;
    if (delay < 1.0) delay = 1.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WIRegisterWhenReady(bid, 0); });
}

// ---------- banner hook 已删（v1.2.22）：v1.2.21 实机 NOTIF/BULLETIN 34/34 完美配对，
// bulletin 先到且全量覆盖（计数+图标预取+注册全做了），banner 路只剩重复劳动，零功能损失。

// ---------- 锁屏通知（v1.2.18）：锁屏消息不走 banner destination（老板实测药丸不注册），
// 全量通知的入库总口是 BBServer _addBulletin:（锁屏+banner 都过）。
// v1.2.19：计数职责全归这里（全量唯一入库口，天然无重复），去重时间窗方案删除——
// v1.2.18 实机：bulletin 比 banner 先到，"banner 先到拦 bulletin"方向反了，永远拦不住。
%hook BBServer

- (id)_addBulletin:(id)bulletin {
    WISetupNCHooks();   // v1.2.104：首个通知到达时兜底安装（%ctor 时类可能还没加载）
    id r = %orig;
    @try {
        NSString *bid = WIStrSel(bulletin, @"sectionID");
        // v1.2.49：消息内容捕获——BBContent {title, subtitle, message}（dump 实锤），
        // 微信 title=发送人、message=正文；大窗信息卡下行显示用。
        // ⭐ v1.2.91：v1.2.28 的 primaryAttachment 头像捕获整段删除——老板实机确认该路从未
        // 取到图，但每条通知都要多走 primaryAttachment KVC + 主线程登记，属纯空消 CPU。
        NSString *msgText = nil;
        NSString *senderText = nil;   // v1.2.56：发送人（BBContent.title，微信=发送人昵称）
        @try {
            id content = [bulletin valueForKey:@"content"];
            if (content) {
                id m = [content valueForKey:@"message"];
                if ([m isKindOfClass:[NSString class]] && [m length]) msgText = m;
                id t = [content valueForKey:@"title"];
                if ([t isKindOfClass:[NSString class]] && [t length]) senderText = t;
                if (!msgText && senderText) msgText = senderText;  // 无正文时标题兜底（原逻辑）
            }
        } @catch (id e) {}
        // v1.2.105：这里原有的 defaultAction.launchURL / bulletin.context 抓取整段删除——
        // 实机日志证明所有 App（含微信）都是 hasLaunchURL=NO，方案 A（深链）从未生效；
        // 点按跳私聊改走 WIActivateNativeNotification（原生 actionRunner）。
        // v1.2.24：_addBulletin 回调在后台线程——药丸全部状态字典收口主线程
        // （v1.2.19 跨线程裸读实锤会安全模式，同类隐患在此根除）。这里只入队不等待，
        // 主线程做的都是字典操作+入队，毫秒级，不卡 SB。
        dispatch_async(dispatch_get_main_queue(), ^{
            // v1.2.125：白名单+总开关预判定前移到写状态之前。旧版无脑写 WILastMsg 三兄弟，
            // 而读方只有白名单 App 的 leading 视图（非白名单 bid 永远没有我们的元素）；
            // 非白名单 bid 又永不走 WICleanupPillState（没药丸可清）⇒ 条目只进不出
            // = 无界增长，且每条非白名单通知（shortcuts/系统/其他 App）白做 3 次字典写
            // + 1 次锁。现在预判定不过的直接进 WINotificationArrived（skip 日志打点
            // 照旧打在它里面，外部可观测行为零变化）。
            BOOL wiPersist = WIPrefEnabled;
            if (wiPersist) {
                WIStateLock(); wiPersist = [WIPersistentBIDs containsObject:bid]; WIStateUnlock();   // v1.2.125：预判定
            }
            if (wiPersist) {
                // v1.2.49：大窗信息卡内容源登记（每条覆盖，主线程写）
                // v1.2.124：三个容器写一次取锁（本块在主线程，与布局线程的读方互斥）
                WIStateLock();
                if ([msgText length]) WILastMsg[bid] = msgText;
                if ([senderText length]) WILastSender[bid] = senderText;   // v1.2.56 发送人
                WILastMsgTime[bid] = [NSDate date];
                WIStateUnlock();
            }
            // v1.2.48：与 NOTIF arrived/skipped 完全重复的 BULLETIN arrived 行打点删除
            //（白名单外的 bulletin 此前每条都白打一行，日志刷屏）
            WILog(@"BULLETIN msg len=%ld bid=%@ first=%@",
                                     (long)[msgText length], bid,
                                     [msgText length] ? [msgText substringToIndex:MIN((NSUInteger)20, [msgText length])] : @"-");
            WINotificationArrived(bid, YES);
        });
    } @catch (id e) { WILog(@"BBServer addBulletin exception: %@", e); }
    return r;
}

%end

// ---------- 捕获 SBSystemApertureViewController ----------
// v1.2.68：v1.2.62~67 的"副岛长按禁用"整套机件全部删除——老板实测它把"打开 App 自动
// 下岛"一起连坐干掉了（长按闸门所在的手势/计时器回调是元素交互的公共路径，禁一个动作
// 会连坐点击链路）。长按行为恢复原生：主岛副岛都能长按展开。
// =====================================================================
// v1.2.134：D（框架 padding 定向压小）+ R（入口收宽）+ M（mask 裁右边）
// ---------------------------------------------------------------------
// 框架反汇编（SAUIElementView.m）+ iOS16 runtime header 双向实锤：
//   -_paddingForView:fromProvider:inLayoutMode: 默认写死 12.0（host 可用
//   concentricPaddingForProvidedView:fromViewProvider: 覆盖；本机实测 13.67）；
//   layoutSubviews 用它把 trailing view 右对齐摆进药丸：x = 可用区右边界 - view宽。
// v1.2.131 实机：只改 padding → 右空白减多少、挖孔侧就多多少（零和换边）。
// v1.2.132 实机：元素层 outsets 改不动药丸总宽 W（恒 185.00）→ 已删。
// v1.2.133 实机：W（layoutSubviews 事后改 frame）永久布局脏循环 ⇒ SB jetsam 注销；
//                S（整岛 sensorRegionSize）几何达标但左右对称收 ⇒ 锁屏解锁图标被裁。
// v1.2.134 只做元素级、只收右边、零布局循环：R 在 setFrame:/setBounds: 入口收宽，
//          M 用 layer mask 裁右边缘（padding 保持原生让数字留在贴挖孔位）。
// 编译期最小声明（铁律：私有类只有 Logos 前向声明时取不到属性/方法）。
// =====================================================================
@interface SAUIElementView : UIView
- (id)elementViewProvider;
- (id)leadingTransformView;
- (id)trailingTransformView;
- (double)_paddingForView:(id)view fromProvider:(id)provider inLayoutMode:(long long)mode;
@end

// 档 D 走运行时 swizzle 而不是 Logos %hook：私有方法万一在某个 16.x 上缺席，
// %hook 会把方法"加"到类上而 %orig 指向空 IMP → 启动即安全模式（本项目踩过多次）。
// 这里先判类/方法存在再换 IMP；缺席就只记一行日志、整档静默失效，绝不崩。
// 装载期（ctor）装一次 + SBSystemApertureViewController viewDidLoad 再兜一次，幂等。
typedef double (*WIGapPaddingFn)(id, SEL, id, id, long long);
static WIGapPaddingFn WIGapOrigPadding = NULL;

static double WIGapPaddingHook(id self, SEL _cmd, id view, id provider, long long mode) {
    double orig = WIGapOrigPadding ? WIGapOrigPadding(self, _cmd, view, provider, mode) : 12.0;
    if (!WIGateOpen || !WIGapPaddingActive()) return orig;
    if (mode != 2) return orig;
    if (WIBidOf(provider) == nil) return orig;
    id lead = objc_getAssociatedObject(provider, &kWILeadingKey);
    if (view == lead) return orig;                 // 左边保持系统默认（v1.2.123 定档）
    id trail = objc_getAssociatedObject(provider, &kWITrailingKey);
    BOOL hit = (view == trail);
    static unsigned sDHit = 0, sDMiss = 0;
    if (!hit) {
        sDMiss++;
        if (sDMiss <= 3 && WIGapLogAllow()) {
            WILog(@"GAP-D MISS mode=%lld view=%@ orig=%.2f", mode, NSStringFromClass([view class]), orig);
        }
        return orig;
    }
    sDHit++;
    // v1.2.134：只认药丸态原生同心 padding（12~15）。133 日志实锤非药丸/锁屏态
    // 会给 8.67（GAP-D HIT #1320 orig=8.67），旧版无脑覆盖 WIGapOrigPad 会把 delta 算错。
    if (orig >= 12.0 && orig <= 15.0) WIGapOrigPad = orig;
    // M 档：padding 保持原生 ⇒ 框架把数字摆在原生贴挖孔位 161.33，右边由 mask 裁。
    // 其余档（D / R）：返回 pad，与收窄后的右边缘配合得到右留白 = pad。
    double ret = WIGapMIsOn() ? WIGapOrigPad : WIGapDPad;
    if ((sDHit <= 3 || sDHit % 120 == 0) && WIGapLogAllow()) {
        WILog(@"GAP-D HIT #%u orig=%.2f -> %.2f M=%d", sDHit, orig, ret, WIGapMIsOn());
    }
    return ret;
}

static void WISetupGapDPadding(void) {
    if (WIGapOrigPadding) return;   // 已装，幂等
    Class c = NSClassFromString(@"SAUIElementView");
    if (!c) { WILog(@"GAP-D class missing (skip)"); return; }
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"_paddingForView:fromProvider:inLayoutMode:"));
    if (!m) { WILog(@"GAP-D method missing (skip)"); return; }
    WIGapOrigPadding = (WIGapPaddingFn)method_setImplementation(m, (IMP)WIGapPaddingHook);
    WILog(@"GAP-D swizzle installed enc=%s", method_getTypeEncoding(m));
}

// ---------- v1.2.134 档 R：框架设 frame/bounds 的「入口」收宽（元素级、只收右边） ----------
// 133 W 的死因：在 layoutSubviews 末尾改 self.frame ⇒ UIKit 永久判定布局脏 ⇒ 每帧拉锯
// ⇒ SpringBoard highwater 被 jetsam 杀。这里改为框架设值时就给收窄后的 width，
// 框架随后用新 bounds 自己摆 trailing：没有事后覆盖、没有额外布局触发。
// origin.x / bounds.origin 一律不动 ⇒ 左边缘与左图标完全不动，只收右边。
// target = W0 - delta 是绝对赋值而非基于传入值 ⇒ 回读 / setFrame→setBounds 双入口
// 重复调用都不会累加。compact 宽闸门 120~300：展开 407 / minimal 36.67 一律原样放行
//（122 大窗回归铁律）。
typedef void (*WISetRectFn)(id, SEL, CGRect);
static IMP WIGapOrigSetFrame  = NULL;
static IMP WIGapOrigSetBounds = NULL;
static char kWIRBaseWKey;      // 该元素首次见到的原生 compact 宽 W0
static char kWIMaskRightKey;   // M 档：上一次写入 mask 的右边缘，值不变则零操作
static char kWIMaskOrigKey;    // M 档：接管前系统自带的 mask，关闭时原样还原

static double WIGapTargetWidth(id self, double incoming) {
    if (!WIGateOpen || !WIPrefGapR) return incoming;
    if (incoming < 120.0 || incoming > 300.0) return incoming;
    id provider = [self elementViewProvider];
    if (WIBidOf(provider) == nil) return incoming;
    double delta = WIGapDelta();
    if (delta <= 0.0) return incoming;
    NSNumber *base = objc_getAssociatedObject(self, &kWIRBaseWKey);
    double b = base ? [base doubleValue] : incoming;
    // 自愈：传入宽比理论目标还小 ⇒ base 记成了已收窄的值，反推修正，绝不累加。
    if (incoming < b - delta - 1.0) b = incoming + delta;
    if (!base || fabs(b - [base doubleValue]) > 0.5) {
        objc_setAssociatedObject(self, &kWIRBaseWKey, @(b), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    double target = b - delta;
    if (target < 100.0) return incoming;
    return target;
}

static void WIGapSetFrameHook(id self, SEL _cmd, CGRect f) {
    double inW = f.size.width;
    f.size.width = WIGapTargetWidth(self, inW);
    static unsigned sR = 0;
    if (f.size.width != inW && (++sR <= 3 || sR % 240 == 0) && WIGapLogAllow()) {
        WILog(@"GAP-R FRAME #%u w %.2f -> %.2f x=%.2f", sR, inW, f.size.width, f.origin.x);
    }
    if (WIGapOrigSetFrame) {
        ((WISetRectFn)WIGapOrigSetFrame)(self, _cmd, f);
    } else {
        static BOOL sWarnedF = NO;   // 装配逻辑保证不会走到，兜底防其它 tweak 抢改 IMP 时静默白屏
        if (!sWarnedF) { sWarnedF = YES; WILog(@"GAP-R FRAME orig IMP missing (skip set)"); }
    }
}

static void WIGapSetBoundsHook(id self, SEL _cmd, CGRect b) {
    double inW = b.size.width;
    b.size.width = WIGapTargetWidth(self, inW);
    static unsigned sB = 0;
    if (b.size.width != inW && (++sB <= 3 || sB % 240 == 0) && WIGapLogAllow()) {
        WILog(@"GAP-R BOUNDS #%u w %.2f -> %.2f o=(%.2f,%.2f)", sB, inW, b.size.width,
              b.origin.x, b.origin.y);
    }
    if (WIGapOrigSetBounds) {
        ((WISetRectFn)WIGapOrigSetBounds)(self, _cmd, b);
    } else {
        static BOOL sWarnedB = NO;
        if (!sWarnedB) { sWarnedB = YES; WILog(@"GAP-R BOUNDS orig IMP missing (skip set)"); }
    }
}

// class_addMethod 优先：SAUIElementView 若自身没实现 setFrame:/setBounds:，
// 直接在子类加 override 并保存父类 IMP，**绝不改 UIView 的实现**（防全局污染）。
// 仅当它自己已有实现时才 method_setImplementation 换它自己的 Method。
static void WIGapInstallRectMethod(Class c, SEL sel, IMP hook, IMP *outOrig, NSString *tag) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) { WILog(@"GAP-R %@ method missing (skip)", tag); return; }
    const char *enc = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);
    if (class_addMethod(c, sel, hook, enc)) {
        *outOrig = orig;
        WILog(@"GAP-R %@ override added (super IMP saved)", tag);
    } else {
        IMP prev = method_setImplementation(m, hook);
        if (prev) {
            *outOrig = prev;
            WILog(@"GAP-R %@ existing method swapped", tag);
        } else {
            method_setImplementation(m, orig);
            WILog(@"GAP-R %@ swap failed (restored)", tag);
        }
    }
}

static void WISetupGapRFrames(void) {
    if (WIGapOrigSetFrame || WIGapOrigSetBounds) return;   // 幂等
    Class c = NSClassFromString(@"SAUIElementView");
    if (!c) { WILog(@"GAP-R class missing (skip)"); return; }
    WIGapInstallRectMethod(c, @selector(setFrame:),  (IMP)WIGapSetFrameHook,  &WIGapOrigSetFrame,  @"setFrame:");
    WIGapInstallRectMethod(c, @selector(setBounds:), (IMP)WIGapSetBoundsHook, &WIGapOrigSetBounds, @"setBounds:");
}

%hook SAUIElementView

// 档 M（备用）：只设 layer.mask 裁右边缘，绝不碰 frame/bounds/任何子视图 frame。
// 133 W 的 jetsam 死因就是「layoutSubviews 里写 self.frame」；mask 是纯渲染层属性，
// 赋值不触发 UIKit 布局脏标记 ⇒ 零循环。M 档下 padding 保持 origPad，
// 框架把数字摆在原生贴挖孔位 x=161.33，mask 右边缘 = x + tw + pad ⇒ 右留白 = pad。
// 胶囊形 mask 圆角 = H/2，左边缘与左圆角完全保持原生；设置前保存系统原 mask、关闭时还原，
// 只在「我们自己设过」时才动 layer.mask（有 kWIMaskRightKey 标记）。
- (void)layoutSubviews {
    %orig;
    if (!WIGateOpen) return;
    id provider = [self elementViewProvider];
    if (WIBidOf(provider) == nil) return;
    CALayer *ly = [self layer];
    double W = [self bounds].size.width;
    double H = [self bounds].size.height;
    BOOL compact = (W > 120.0 && W < 300.0 && H > 20.0 && H < 60.0);
    NSNumber *applied = objc_getAssociatedObject(self, &kWIMaskRightKey);

    if (!WIGapMIsOn() || !compact) {
        if (applied) {   // 只还原我们设过的 mask，系统自带 mask 一律不碰
            id origMask = objc_getAssociatedObject(self, &kWIMaskOrigKey);
            ly.mask = origMask;
            objc_setAssociatedObject(self, &kWIMaskRightKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(self, &kWIMaskOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (WIGapLogAllow()) WILog(@"GAP-M MASK restore W=%.2f H=%.2f", W, H);
        }
        return;
    }

    UIView *tv = [self trailingTransformView];
    if (!tv) return;
    double tx = tv.frame.origin.x;
    double tw = tv.frame.size.width;
    if (tw <= 0.0) return;
    double right = tx + tw + WIGapDPad;
    if (right >= W - 0.5) {          // 没有可裁的余量：撤掉自己的 mask
        if (applied) {
            id origMask = objc_getAssociatedObject(self, &kWIMaskOrigKey);
            ly.mask = origMask;
            objc_setAssociatedObject(self, &kWIMaskRightKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(self, &kWIMaskOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    if (applied && fabs([applied doubleValue] - right) < 0.5) return;   // 已一致：零操作

    if (!applied) {                  // 首次接管：留存系统原 mask 供关闭时还原
        id origMask = ly.mask;
        if (origMask) objc_setAssociatedObject(self, &kWIMaskOrigKey, origMask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 恒新建自己的 mask，绝不复用/覆写系统可能自带的 CAShapeLayer（否则关开关时还原不回去）。
    // 只在 right 变化时执行，频率极低，新建一个 layer 无成本。
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = CGRectMake(0, 0, right, H);
    mask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, right, H)
                                          cornerRadius:H / 2.0].CGPath;
    ly.mask = mask;
    objc_setAssociatedObject(self, &kWIMaskRightKey, @(right), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (WIGapLogAllow()) {
        WILog(@"GAP-M MASK W=%.2f H=%.2f trail(x=%.2f w=%.2f) right=%.2f pad=%.2f cut=%.2f",
              W, H, tx, tw, right, WIGapDPad, W - right);
    }
}

%end

%hook SBSystemApertureViewController


- (void)viewDidLoad {
    %orig;
    WIApertureVC = self;
    WISetupGapDPadding();  // v1.2.134 档 D 兜底装配（ctor 时类未加载过也不怕，幂等）
    WISetupGapRFrames();   // v1.2.134 档 R 兜底装配（class_addMethod 判空 + 幂等）
    WILog(@"captured SBSystemApertureViewController (class=%@)", NSStringFromClass([(id)self class]));
    // v1.2.1：SB 完全启动后才装配 KVO / 放行注册（v1.2.0 在 %ctor 极早期装配实测引发启动挂死）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WISBReady = YES;
        WILog(@"SB ready gate OPEN");
        WIBoostIslandWindow();   // v1.2.92：原生灵动岛 window 提权（幂等，兜 hook 之前已存在的窗口）
    });
}

// ============ v1.2.92 第二保险：元素抑制豁免（v1.2.93 实证为真因路线） ============
// 现象 = 前台 App 隐藏状态栏时，系统走"system chrome suppression"主动抑制 aperture 元素
// → 原生灵动岛（高德导航 / 倒计时 / 计时器 / 录音）整片消失（window 仍在、无内容）。
// 本方法是"某个元素是否该被抑制"的最终裁决点：
//   allows=YES 表示本次抑制的理由正是"系统 chrome 抑制"——此时直接放行（返回 NO）→
//   元素不被抑制 → 原生灵动岛继续显示。日志实测本路线单周期命中 23 次（SceneElement /
//   StatusBarPillElement），即老板看到的功能生效来源。
// 安全约束：① 锁屏时不豁免（保持系统锁屏原行为）；② 非 iOS16 闸门关闭直接走原逻辑。
- (BOOL)_shouldSuppressElement:(id)element allowsSuppressionForSystemChromeSuppression:(BOOL)allows {
    BOOL r = %orig;
    if (!WIGateOpen || !r || !allows) return r;
    if (WIIsUILocked()) return r;
    return NO;
}

%end

// ============ v1.2.92 原生灵动岛提权：承载 Live Activity 的 window ============
// 需求（老板定版）：高德地图的 Live Activity（系统原生灵动岛）在前台 App 隐藏状态栏时不显示 →
// 不去研究前台 App 侧如何压制，直接在 SpringBoard 侧把承载灵动岛的 SBSystemApertureWindow
// 提权到能盖过前台 App 的层级（与横屏常驻岛 window 同款 1100）。
//
// v1.2.93 实证收敛（本周期日志）：
//   ① 真正让原生灵动岛活下来的是 SBSystemApertureViewController 的抑制豁免（23 次命中，
//      覆盖 SceneElement / StatusBarPillElement）——抖音那条"隐藏状态栏 → 系统 chrome 抑制"
//      才是根因链，提权不是。
//   ② 层级侧：系统自己给 aperture window 的最终值本就是 1100（hook 只被调 1 次，传入即
//      1100，我们的提升从未改变过任何值）→ 该 hook 属"未产生改变"的路径，连同只打点的
//      setHidden: 一并删除。
//   ③ 保留 WIBoostIslandWindow()（SB ready 后单次幂等）：实测把创建初期的 0 抬到 1100，
//      成本为 0 且能给"系统尚未设置层级"的窗口期兜底。
// 编译期最小声明（dump SpringBoard/SBSystemApertureWindow.h：SBFSecureTouchPassThroughWindow → UIWindow）
@interface SBSystemApertureWindow : UIWindow
- (void)setWindowLevel:(double)level;
@end

%hook SBSystemApertureWindow

// 只升不降：系统若在某个场景把灵动岛窗口层级降下去，这里兜回 WI_ISLAND_LEVEL
- (void)setWindowLevel:(double)level {
    double boosted = (level < WI_ISLAND_LEVEL) ? WI_ISLAND_LEVEL : level;
    %orig(boosted);
}

%end

// ---------- v1.2.75 横屏常驻副岛：旋转 / 锁屏 两个事件源 ----------
// SpringBoard.noteInterfaceOrientationChanged: —— SOISM v1.5.3 实锤唯一在横屏稳定命中
// 3/4 的触发源（SBWindowSceneStatusBarManager.setStatusBarOrientation: 恒报 1 已证伪）。
// 角度不在这里算，仍在 WIUpdateLandscapeIsland 里读 _frontMostAppOrientation。
%hook SpringBoard
- (void)noteInterfaceOrientationChanged:(long long)orientation duration:(double)duration updateMirroredDisplays:(BOOL)update logMessage:(id)message {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ WIUpdateLandscapeIsland(); });
    // SOISM v1.6.9 教训：SB 转场冻结 ~0.6-1s 会吃掉当帧这次布局 → 2s 后单次幂等补排
    //（一次 dispatch_after，非轮询；冻结必已结束，重排必生效）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ WIUpdateLandscapeIsland(); });
}
%end

// 锁屏/解锁：iOS 锁屏恒竖屏，且灵动岛 scene 锁屏不渲染 → 全交给 WIUpdateLandscapeIsland
// 的 isUILocked 判定（SOISM v1.6.0 同款：横屏锁屏时 _frontMostAppOrientation 会残留横屏值）
@interface SBLockScreenManager : NSObject
+ (id)sharedInstance;
@end
%hook SBLockScreenManager
- (void)_reallySetUILocked:(BOOL)locked {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ WIUpdateLandscapeIsland(); });
}
%end

// ---------- App 激活下岛（v1.2.21 收敛为单一信号）：SBDeviceApplicationSceneHandle
// 的 client settings 更新回调——App scene 前台/后台切换必经（点图标 resume、显式激活、
// 视频接听全走这里），isEffectivelyForeground=YES 即该 App 到前台 → 有药丸就下岛。
// v1.2.20 的 FBSystemService _activateBundleID: hook 删除：两个会话 ACTIVATE 零有效命中，
// 且该入口与 launch/invalidate 竞态窗口重叠（v1.2.19 裸读字典已实锤会崩），不留崩点。
// ---------- Scene 前台态下岛（v1.2.20 起）：点图标打开"已运行" App 走 resume 路径，
// 不经过 _activateBundleID:（v1.2.19 实机 ACTIVATE 零命中）。
// 编译期最小声明（dump SpringBoard/SBDeviceApplicationSceneHandle.h:54 + SBApplicationSceneHandle.h:21）
@interface SBDeviceApplicationSceneHandle : NSObject
- (BOOL)isEffectivelyForeground;
- (id)application;
@end

%hook SBDeviceApplicationSceneHandle

- (void)_didUpdateClientSettingsWithDiff:(id)diff transitionContext:(id)ctx {
    %orig;
    // v1.2.40 安全审计修复：isEffectivelyForeground/application 是按 iOS16 dump 写的编译期
    // 声明直接调——其他机型/系统小版本若缺这两个方法 = unrecognized selector = 一装就进
    // 安全模式（老板反馈有用户如此）。运行时先验再调，缺方法静默跳过（零功能损失）。
    @try {
        if (![self respondsToSelector:@selector(isEffectivelyForeground)]) return;
        if (![self respondsToSelector:@selector(application)]) return;
        BOOL fg = [self isEffectivelyForeground];
        NSString *bid = WIStrSel([self application], @"bundleIdentifier");
        if (!bid.length) return;
        // v1.2.48：fg/bid 判定后的状态字典守卫全部挪进主队列——本回调线程不受控，
        // 在回调线程裸读 WIAssertions/WICounts 与主线程写方相撞 = v1.2.19/40 实锤过的
        // 跨线程字典读写安全模式隐患，防御性收口
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                // v1.2.22 降噪：无药丸无计数的 App 静默（绝大多数是前台状态栏刷新噪音）
                // v1.2.124：两个字典读一次取锁（分两次读中间状态可能变）
                WIStateLock();
                BOOL wiHasPillState = (WIAssertions[bid] != nil) || ([WICounts[bid] integerValue] >= 1);
                WIStateUnlock();
                if (!fg) return;
                if (!wiHasPillState) return;
                WILog(@"SCENE-FOREGROUND bid=%@", bid);
                WIInvalidatePill(bid);
            } @catch (id e) { WILog(@"SCENE-FOREGROUND exception: %@", e); }
        });
    } @catch (id e) {}
}

%end

%ctor {
    // v1.2.76 iOS 版本闸门（别人 iOS17 装了就安全模式的防护）：全套机制按 iOS16 私有体系实现
    // （SBPrototypeAdvancedActivityElementViewProvider + registerElement:）。iOS17 上 aperture
    // 框架协议已变——注册进去的裸 provider 实例会被框架调到它没实现的方法 → unrecognized
    // selector → SB 启动即崩进安全模式。非 iOS16：完全不装配（装了=没装，绝不崩）。
    // v1.2.91 双保险：除本 return 外，另设全局 WIGateOpen（下方状态就绪后才置 YES）——
    // 注册/通知入口先判闸门；非 iOS16 时即便 Logos 对同名类装上了 hook 也只是空转，
    // 绝不触碰系统状态（"装了=没装"名副其实）。
    NSOperatingSystemVersion wiOSV = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (wiOSV.majorVersion != 16) {
        NSLog(@"[NIP] iOS %lld detected — tweak is iOS16-only, staying inert to avoid safe mode",
              (long long)wiOSV.majorVersion);
        return;
    }
    // v1.2.1：极简 %ctor——只初始化字典（v1.2.0 在此装配 KVO/创建 watcher 实测疑似挂死 SB）
    WIElements   = [NSMutableDictionary dictionary];
    WIAssertions = [NSMutableDictionary dictionary];
    WICounts     = [NSMutableDictionary dictionary];
    WIPillViews  = [NSMutableDictionary dictionary];
    WIIconCache  = [NSMutableDictionary dictionary];
    WIIconSlots  = [NSMutableDictionary dictionary];
    WIFetching   = [NSMutableSet set];
    WIFailedBIDs = [NSMutableSet set];
    WILastMode   = [NSMutableDictionary dictionary];
    WILastMsg = [NSMutableDictionary dictionary];     // v1.2.49 大窗信息卡内容源
    WILastSender = [NSMutableDictionary dictionary];  // v1.2.56 发送人
    WILeadViews = [NSMutableDictionary dictionary];   // v1.2.51 bid -> leading 容器登记（事件驱动同步用）
    WILastMsgTime = [NSMutableDictionary dictionary];
    // v1.2.38：设置页状态装载（jbroot 直读 plist）。只读一次，修改设置后注销生效
    WIPersistentBIDs = [NSMutableSet set];
    WIGateOpen = YES;   // v1.2.91：全部状态就绪 → 开闸（非 iOS16 在上方已 return，闸门保持关闭）
    WISetupNCHooks();   // v1.2.104：优先在装载期装（类已在则立即生效，否则 _addBulletin: 兜底再试）
    WIReadPrefs();
    WIArmPrefsWatch();  // v1.2.128：prefs 热生效（vnode 事件驱动；logging 开关切了立即生效，无需 Respring）
    WISetupGapDPadding();  // v1.2.134 档 D：判空 swizzle（缺席只记日志，绝不崩）；viewDidLoad 再兜一次
    WISetupGapRFrames();   // v1.2.134 档 R：入口收宽 override（class_addMethod，绝不污染 UIView）
    // v1.2.134：元素层 outsets(132) / 事后改 frame W(133) / 整岛 S(133) 三条路已全部封死。
    // 现在由 D(padding) + R(入口收宽) + M(mask 裁右边) 三个独立开关组成，
    // R/M 互斥且都自动带动 D 的 padding 逻辑；全关时行为 = v1.2.130。
    WILog(@"=== NotificationIslandPersist v%@ loaded, springboard pid=%d ===", WI_VERSION, getpid());
    WILog(@"PREFS-BOOT enabled=%d showCount=%d showOnLockscreen=%d showInLandscape=%d landX=%.1f landY=%.1f logging=%d whitelist=%lu",
          WIPrefEnabled, WIPrefShowCount, WIPrefShowOnLockscreen ? 1 : 0, WIPrefShowInLandscape ? 1 : 0,
          WILandX, WILandY, WIPrefLogging, (unsigned long)WIPersistentBIDs.count);
}

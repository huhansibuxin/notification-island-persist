#import "NIPRootListController.h"
#import <dlfcn.h>

// 主列表控制器：页面 specifier 全部由 Resources/Root.plist 静态声明
// （开关走 defaults 域 + PostNotification 的官方机制，无需自定义读写；
//   App 多选子页由 ATLApplicationListMultiSelectionController 提供）。
// v1.2.25 教训：不要直访 _specifiers ivar（崩溃），也不需要重载 specifiers——纯 plist 驱动即可。

// AltList 运行时加载（v1.2.33）：bundle 对 AltList 零链接依赖（dyld 加载永不失败），
// 进页面时把系统安装的那份 AltList.framework dlopen 进设置进程，ATL 类即注册可用。
// 路径不硬编码：先用 dladdr 拿本 bundle 的真实加载路径掐出越狱根（Relaxin 随机 jbroot
// 自动适配，重启变串也不怕），失败再试 /.jbroot、/var/jb 两个符号链接兜底。
// 实测教训（v1.2.29-32）：@rpath/var/jb/.jbroot 硬编码链接全挂——我们 CI 直出的包没有
// RootHidePatcher 转换待遇，jbroot 系路径在设置进程沙盒里既不重映射也大概率不可达。
static void NIPEnsureAltListLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Dl_info info;
        if (dladdr((void *)&NIPEnsureAltListLoaded, &info) && info.dli_fname) {
            NSString *selfPath = [NSString stringWithUTF8String:info.dli_fname];
            NSRange range = [selfPath rangeOfString:@"/Library/PreferenceBundles/"];
            if (range.location != NSNotFound) {
                NSString *jbroot = [selfPath substringToIndex:range.location]; // 真实越狱根（容器随机路径）
                NSString *p = [jbroot stringByAppendingString:@"/Library/Frameworks/AltList.framework/AltList"];
                if (dlopen(p.fileSystemRepresentation, RTLD_LAZY) != NULL) return;
            }
        }
        // 兜底：两个符号链接路径（部分环境沙盒可达）
        if (dlopen("/.jbroot/Library/Frameworks/AltList.framework/AltList", RTLD_LAZY) != NULL) return;
        dlopen("/var/jb/Library/Frameworks/AltList.framework/AltList", RTLD_LAZY);
    });
}

@implementation NIPRootListController

- (instancetype)init {
    NIPEnsureAltListLoaded(); // ATL 类须在本页（及其多选子页）实例化前注册进进程
    return [super init];
}

// Choicy 同款显式加载（CHPListController -specifiers 原样）：默认 specifiers 加载链在
// iOS16 设置进程里不落 plist（实测页面全空），Choicy 显式指定 bundle 重新 load 一次。
// _specifiers 不直访（v1.2.25 直访崩溃），KVC 按名落 ivar。
- (NSArray *)specifiers {
    NSArray *s = [super specifiers];
    if (s.count == 0) {
        s = [self loadSpecifiersFromPlistName:@"Root" target:self bundle:[NSBundle bundleForClass:[self class]]];
        if (s.count) [self setValue:s forKey:@"specifiers"];
    }
    return s;
}

@end

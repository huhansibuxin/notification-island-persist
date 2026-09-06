# NotificationIslandPersist — 实现说明与小点坐实

## 一、需求确认（最终）
- **范围**：所有 App 的通知都上岛常驻（不再限定微信/企业微信/QQ）。
- **时序（核心约束）**：通知原生弹出那几秒**完全不碰**（让原生/你其他插件正常显示）；原生 alert 岛收起**之后**我们才接管续命为常驻小药丸。
- **消失时机**：打开对应 App 即自动下屏（点药丸也能跳 App）。
- **去重**：同一 App 只常驻一个药丸。

## 二、两个待确认小点 —— 已坐实
> 设备是 iOS 16.6.1。本机 `D:\woekbude\springboard-dump\headers\` 就是这台同版本真机 dump 的头，比 SSH grep 二进制更权威（且 Relaxin 把 `/System` 隐藏了，SSH grep 二进制实际走不通，见第三节）。

### 小点1：`registerElement:` 的返回值类型
- `SBSystemApertureController`（SpringBoard 类）声明 `- (id)registerElement:(id)arg0;`（SBSystemApertureController.h:63），且遵循 `<SAElementRegistering>`。
- `SAUISystemApertureManager`（SystemApertureUI.h:431）同样实现 `registerElement:`，内部用 `_elementsToAssertions`(NSMapTable) 把 element 映射到 assertion。
- `SAUIElementAssertion`（SystemApertureUI.h:21，继承 `SAAssertion`）提供 `- (id)invalidateWithReason:(id)arg0 layoutModeChangeReason:(id)arg1;`（:29）。
- **结论**：`registerElement:` 返回的就是 `SAUIElementAssertion *`。**持有它 = 常驻；调用 `invalidateWithReason:layoutModeChangeReason:` = 下屏**。已按此实现。

### 小点2：aperture controller 实例如何拿到
- `SpringBoard` 类（即 SpringBoard 进程的 UIApplication 实例）有 `- (id)systemApertureControllerForMainDisplay;`（SpringBoard.h:484）。`SBWindowScene`/`SBAbstractWindowSceneDelegate` 也都有 `systemApertureController`。
- **结论**：在 SpringBoard 进程里用 `[UIApplication sharedApplication] performSelector:@selector(systemApertureControllerForMainDisplay)]` 直接拿，最省事。已按此实现。

### 附带坐实（来自同版本头）
- 通知入口：`SBNotificationBannerDestination` 的 `- (void)postNotificationRequest:(id)arg0;`（:36）—— 所有横幅通知都走这，我们只读不改。
- 常驻药丸元素必实现：`elementIdentifier` / `minimalView` / `detachedMinimalView` / `hasActivityBehavior`→YES / `isMinimalPresentationPossible`→YES / `preferredLayoutMode` / `elementHost`（参考 `SBSystemApertureStatusBarPillElement` 与 `SBPrototypeBasicActivityElementViewProvider`）。`PerfectDynamiclsland_dylib.h` 也印证自写岛元素实际只实现这组方法。
- 前台切换：`SBWorkspace` 的 `- (void)application:(id)arg0 didBecomeActive:(id)arg1`（多年稳定 hook 点，用于"打开即下屏"）。

## 三、SSH 环境确认结果
- iOS 16.6.1 ✅；`/usr/lib/TweakInject/DynamicX.dylib` 仍在（共存前提：我们注入目标仅 springboard，与 DynamicX 不抢 Filter）。
- SpringBoard 以 **mobile（uid=501）** 运行，对 `/var/mobile/Library` 有写权。
- **`/var/mobile/Library/Logs` 原本不存在** → 已在 `WILog` 里改成先 `createDirectoryAtPath:withIntermediateDirectories:YES` 再写文件，否则诊断日志会静默丢失（已修复）。
- Relaxin 把 `/System` 隐藏（目录下只有 `Library`），SSH `grep` SpringBoard 二进制不可行 —— 因此"小点坐实"改用本地同版本头证据（更权威）。

## 四、实现要点（Tweak.xm）
1. **仅 hook springboard**（`NotificationIslandPersist.plist` Filter = `com.apple.springboard`）。
2. `SBNotificationBannerDestination postNotificationRequest:` 里**只读**取 bundleID + 标题/内容，**不改**原生显示；记录后 `dispatch_after(默认6s)` 才注册药丸（等原生那几秒结束，可调 `defaults` 键 `NotifIslandPersistDelay`）。
3. 自写 `WIPersistentIslandElement`（NSObject），用 `conformsToProtocol:` 声明遵循 `SAElement`/`SAActivityBehavior`/`SAUIElementViewProviding`/`SAUILayoutSpecifying` 等，并实现那组必实现方法 + `forwardInvocation` 兜底防崩；`hasActivityBehavior`→YES 是常驻开关。
4. `SBWorkspace application:didBecomeActive:` 里把对应 bundleID 的药丸 `invalidate` 下屏（双保险还 hook 了 `workspace:applicationWithBundleIdentifier:didBecomeActive:`）。
5. **诊断日志**：`/var/mobile/Library/Logs/NotifIslandPersist.log`，会明确打印 `registerElement` 返回的 `assertionClass`、`systemApertureControllerForMainDisplay` 是否拿到、`NOTIF arrived`/`FRONT app became active`/`REGISTERED`/`INVALIDATED` —— 装上去 SSH `cat` 这份日志即可把两个小点的**运行时行为**也坐实。

## 五、工程文件清单
```
notification-island-persist/
├── Tweak.xm                              # 核心实现（含诊断日志）
├── Makefile                             # rootless/roothide 双变体（THEOS_PACKAGE_SCHEME ?=）
├── control
├── NotificationIslandPersist.plist      # Filter: com.apple.springboard
└── .github/workflows/build.yml          # GitHub Actions 双变体 CI
```

## 六、下一步：构建 + 运行时 SSH 坐实
- **构建**：本机无 theos；两条路 —— (A) 你 `git push` 到 GitHub（我不代推），我已备好双变体 CI，push 后我主动盯 CI，出 deb 给路径你自装； (B) 我也可以在 WSL 里装 theos+SDK 本地构建（有下载/依赖失败风险）。
- **运行时坐实**：deb 装上、respring 后，让任意 App 来条通知 → 等 ~6s → 看灵动岛是否常驻药丸 → 打开该 App 看是否下屏。期间我 SSH `cat /var/mobile/Library/Logs/NotifIslandPersist.log` 读日志，确认两个小点运行时成立。

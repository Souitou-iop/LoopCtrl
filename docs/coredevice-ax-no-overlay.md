# 去掉 “Automation Running”：Pinky 调研与 LoopCtrl 的可行路径

日期：2026-11-08

调研对象：<https://github.com/DIYgod/pinky>，commit `33cbf82`（2026-11-08）。
下文的 `pinky/...` 指该仓库内的路径。

## 结论

有办法，而且不需要连电脑。

“Automation Running” 不是 CoreDevice 带来的，而是 **XCTest 的 testmanagerd
Automation Mode**。Pinky 在 iOS 27 上完全不用 XCTest，所以没有这个遮罩；
它用 CoreDevice 的 DDI 服务完成画面、输入、元素树、启动 App 和打字。

LoopCtrl 的画面和输入其实已经走 CoreDevice，遮罩只来自内嵌的
XCUITest runner（UI 树和回退路径）。把 UI 树从 XCTest 换成 CoreDevice 的
`com.apple.accessibility.axAuditDaemon.remoteAXService`，就能在手机上自托管、
不连电脑、也不显示遮罩。真正需要额外解决的是：去掉 XCTest 之后，App 在后台
靠什么保活。

> 2026-11-08 实现状态：AX FFI、`CoreDeviceAX`、`ax_probe` 和 coredevice
> action handler 已落地并构建通过；iPhone 17 / iOS 27.3 + Shadowrocket
> 回环隧道上，App 内 `ax_probe` 已返回 Settings 的 14 个元素（约 179ms）。
> AXP `objectID` 的 UID 解析 bug 已修复；详见 `docs/route-a-todo.md`。

## 1. Pinky 的做法

Pinky 在 iOS 27 上不安装任何 App，也不用 WebDriverAgent/XCTest。Mac 通过
usbmuxd → `CoreDeviceProxy` → RSD 隧道，直接使用设备 DDI 里的服务：

| 能力 | RSD 服务 |
| --- | --- |
| 元素树 | `com.apple.accessibility.axAuditDaemon.remoteAXService` |
| 触摸/按键 | `com.apple.coredevice.hid.universalhidservice`、`com.apple.coredevice.hid.indigo` |
| 画面 | `com.apple.coredevice.displayservice` |
| 启动 App | `com.apple.coredevice.appservice` |
| 打字/剪贴板 | `com.apple.coredevice.pasteboardservice` |
| 截图 | `com.apple.coredevice.screencaptureservice` |
| 屏幕信息 | `com.apple.coredevice.deviceinfo` |

元素树走的是 AccessibilityPlatformTranslation（AXP）：host 通过 DTX 的
`processDataFromHost:` 发归档后的 `AXPTranslatorRequest`，设备通过
`processDataFromRemoteDevice:` 回 `AXPTranslatorResponse`，带每个元素的
frame、label、value、identifier 和 XCUIElementType。Pinky 的实测：
Settings 0.19 s、Calculator 0.29–0.31 s、桌面 0.32 s，12–23 个元素。
（另一个 `axAuditDaemon.remoteserver` 是 Accessibility Inspector 的老路径，
iOS 27 上不给 frame，只能靠 OCR 定位，不作为主路径。）

参考：

- `pinky/internal/driver/ios/rax.go:18-24`（remoteAXService 与 AXP）
- `pinky/internal/driver/ios/hid.go:21-26`（Indigo）
- `pinky/internal/driver/ios/display.go:14-20`（displayservice）
- `pinky/internal/driver/ios/apps.go:17-20`（appservice）
- `pinky/docs/notes/ios.md` 的 Step 0 表（remoteAXService 给 frame，无 XCTest）

Pinky 没有“隐藏”遮罩的代码；它根本不启用 Automation Mode。

## 2. LoopCtrl 为什么有遮罩

App 把 `LoopCtrlUITests.xctest` 放进自己的 `PlugIns/`，
`InProcessRunner` 在 DDI 挂载后 `dlopen` XCTest，再调用 `_XCTestMain`。
测试包 `Info.plist` 的 `XCTContainsUITests = true` 会让
`XCTestConfiguration.initializeForUITesting = true`；XCTest 启动时执行
`_XCUIInitializeForUITesting` → `-[XCUIDevice enableAutomationMode:]` →
testmanagerd 的 Automation Mode → 系统状态栏的 “Automation Running”。

关键点：

- 遮罩跟的是 **testmanagerd 的会话连接**，不是 App 进程本身。
  `LoopCtrlUITests/AutomationSession.h:9-13` 已经写明：
  `-[XCTestSession invalidate]` 断开 XPC 连接后，最后一个会话会让
  `disableAutomationModeForClient:` 关掉 Automation Mode。
- 现在的 Stop 已经验证了这一点：停服务后遮罩消失，App 和 parked 的测试
  还活着；Start 重新拿回 automation，遮罩回来。
- 画面（`CoreDeviceInput` 的 displayservice）和输入（Indigo）本身不依赖
  XCTest；只有 `page_source` / `find_element` / `wait` / `type` /
  `launch_app` / `screenshot` 等 UI 路径依赖 XCTest。

参考：

- `LoopCtrlApp/Runner/InProcessRunner.swift:142-162`（配置来自测试包）
- `LoopCtrlUITests/AutomationSession.h:9-13`（遮罩 = testmanagerd Automation Mode）
- `LoopCtrlKit/CoreDeviceInput.swift:9-24`（已有的 CoreDevice 输入/画面路径）
- `README.md:468-471`（当前已知限制）

## 3. 真机验证（2026-11-08，iPhone 17，iOS 27.3）

在用户的 iPhone 17（iOS 27.3）上做了三步只读验证：

1. **RSD 服务表里有 AX 服务**：`com.apple.accessibility.axAuditDaemon.remoteAXService`
   出现在 85 个 RSD 服务中（port 51267）。
2. **树能用**：用 Pinky 的 RAX 客户端（USB，同一台设备）walk 桌面，
   21 个元素，321 ms，label/value/identifier/frame 完整（例如
   `“微信” value="2个新项目" frame=(306,478 79x102)`）。
3. **不显示遮罩**：保持 AX 会话打开时用 CoreDevice 截图，状态栏只有时间、
   信号、Wi-Fi、电量，没有 “Automation Running”。

这说明：`remoteAXService` 在 iOS 27.3 上可用，树的质量足够，而且它本身
不触发 Automation Mode。Pinky 的“无遮罩”不是 Mac 特有的魔法。

## 4. 在手机上自托管，差什么？

LoopCtrl 已经具备最难的部分：

- 手机侧用 RemotePairing 记录 + LocalDevVPN 的 `10.7.0.1:49152` 回环，
  连到自己的 `remoted`（RSD）。
- 同一条 RSD 上已经连过 Indigo 和 displayservice，证明 App 进程可以
  使用 DDI 服务。
- `idevice` v0.1.68 已经带 DTX 实现（`idevice/src/services/dvt/message.rs`、
  `remote_server.rs`）和 `ns-keyed-archive`；LoopCtrl 的 xcframework 默认
  `full` features 已包含 `dvt`。
- Rust 侧还已经有 `core_device/pasteboard_service.rs`、
  `core_device/screencaptureservices.rs`、`core_device/app_service.rs`；
  缺的只是 FFI 暴露和 Swift 接线。

所以不需要电脑；需要的是在 `idevice` 的 FFI 里新增一个 AX 客户端：

1. 用 `RsdService` 连 `com.apple.accessibility.axAuditDaemon.remoteAXService`
   （不是 dtservicehub）。
2. 复用 `RemoteServerClient` 的 DTX 通道和 `_notifyOfPublishedCapabilities:`
   握手。
3. 调 `deviceAPIVersion`、`clientNeedsAccessibility: true`。
4. 实现 AXPTranslatorRequest 的 NSKeyedArchiver 编码和
   AXPTranslatorResponse 的解码（可照 Pinky 的 `axp.go` 移植）。
5. 实现 frontmostApp → attributes 的 walk，返回 JSON 或 C 结构。
6. 在 `LoopCtrlKit` 里调用，替换 `page_source` / `find_element` / `wait` /
   `collect` / `scroll_to_element` 的 XCTest 快照。

唯一还没有在真机上打勾的是“从 App 进程连 AX 服务”。传输路径与
Indigo/display 完全同源，置信度很高；这是 PoC 的第一件事。

## 5. 两条落地路线

### 路线 A（推荐先做）：保留 XCTest 只做后台保活，关掉 Automation Mode

把 `InProcessRunner` 的配置改成 `initializeForUITesting = false`（按 unit test
跑测试包），这样 `_XCTestMain` 不会调用 `_XCUIInitializeForUITesting`，
不会 enable Automation Mode，遮罩不出现；但测试进程和 testmanagerd 的
后台断言可能还在。

然后所有 UI 操作改走 CoreDevice + AX：

- 树：remoteAXService
- 点按/滑动：现有 Indigo（已工作）
- 打字：pasteboardservice + Cmd-V
- 启动：appservice
- 截图：screencaptureservice
- 剪贴板：pasteboardservice

优点：改动相对小，保留 testmanagerd 的 background assertion，解决
“去掉 XCTest 后 App 被挂起”的最大风险。

待验证：unit test 会话是否仍然拿到 testmanagerd 的后台断言；如果拿到，
这就是最短路径。

### 可选的快速中间态

如果只需要浏览器 `/remote` 的人工控制，不需要 AI 的 `page_source`：
加一个 `config{release_automation:true}`，只调用
`AutomationSession.releaseAutomation`，不停 server。CoreDevice 的画面和
点按/滑动继续工作，遮罩消失；`page_source` / `type` / `launch_app` /
`screenshot` 等 XCTest 路径会失败。这是 1 天左右的临时方案，不是最终形态。

### 路线 B（Pinky 对齐）：完全去掉 XCTest

App 自己启动 RPC server，所有能力走 CoreDevice/AX。没有 testmanagerd、
没有 XCTest、没有 Automation Mode。

优点：架构干净，和 Pinky 一致。

风险：后台存活必须另找机制。现在依赖 XCTest 的
`continuous` background mode + testmanagerd 的 per-PID assertion；
`UIBackgroundModes: continuous` 单独是否够用还没验证。备选是 silent audio、
location、Network Extension，或保留一个 parked 的测试会话。

## 6. 工作拆解与估时

| 阶段 | 内容 | 估时 |
| --- | --- | --- |
| P0 | 在 idevice FFI 加 AX 连接 + walk；App 内 debug RPC 验证 on-device 树 | 1–2 天 |
| P1 | 用 AX 替换 page_source/find_element/wait/collect/scroll_to_element | 3–5 天 |
| P2 | 用 CoreDevice 替换 type/launch/screenshot/clipboard；保留 Indigo 输入 | 3–5 天 |
| P3 | 路线 A 的 unit-test 保活实验；确认无遮罩 + 后台存活 | 1–2 天 |
| P4 | 全量回归（微信/小红书/Safari/设置/锁屏/后台/蜂窝/中继） | 3–5 天 |

总计约 2–3 周；P0 是 go/no-go，1–2 天就能知道 on-device AX 是否通。

## 7. 风险与边界

- **后台存活是最大风险**：不是 AX 协议，而是去掉/绕过 XCTest 后的进程
  生命周期。路线 A 先绕开它。
- **AX 覆盖**：WebView、SpringBoard 弹窗、离屏列表、被浮层遮住的元素，
  需要照 Pinky 的 `observe_rax.go` 处理；OCR 仍是兜底。
- **打字**：XCTest 的 `typeText` 要换成 pasteboardservice + Cmd-V；
  中文/emoji 可用，但需要处理剪贴板恢复和焦点确认。
- **启动/截图/剪贴板**：Rust 侧已有 app_service、screencaptureservices、
  pasteboard_service；FFI 里已有 app_service/screenshot，pasteboard 需要
  补一个很薄的 FFI。
- **元素 ref 语义**：AX 的 objectID 在进程内稳定；ref 可以继续按
  `(pid, objectID)` 存，点按时用 frame 中心走 Indigo，避免依赖 XCTest 的
  element 查询。
- **iOS 版本漂移**：AXP 是私有协议，iOS 大版本要跟着调；XCTest 也一样。
- **版本边界**：这条无遮罩路径是 iOS 27+ 的 CoreDevice 路径；iOS 16–26
  仍要走 XCTest/WDA，Pinky 在那些版本上也是 WDA，不能套用同一套解法。
- **锁屏**：AX 在锁屏时可能不回答；现在的 XCTest 路径同样受限，不是回归。
- **无遮罩 ≠ 完全隐身**：displayservice 仍会让 `UIScreen.isCaptured` 为 true，
  部分银行 App 会拒绝运行；这跟 Automation Mode 是两件事。

## 8. 建议

先做 P0，不先动大重构：

1. 在 `Patches/idevice` 加一个最小 AX 模块（连服务 + frontmostApp +
   attributes walk），FFI 暴露 `ax_connect_rsd` / `ax_walk_rsd`。
2. 在 App 里加一个 debug RPC `ax_probe`，用现有 LocalDevVPN 隧道跑一次。
3. 成功标准：在手机上（不连电脑）拿到和 `page_source` 同形的树，
   同时状态栏没有 “Automation Running”。
4. 再决定走路线 A 还是 B；路线 A 优先，因为它先解决后台存活。

后续的 UI 模式、Pair WebUI 与逐项执行清单见
`docs/route-a-todo.md`。

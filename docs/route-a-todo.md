# 路线 A + UI 模式 + LoopCtrl Pair WebUI：分析与 TodoList

日期：2026-11-08
关联：`docs/coredevice-ax-no-overlay.md`（Pinky 调研与 AX 可行性）

范围说明：本文只规划“控制引擎 / UI / Pair WebUI”，不改当前
`/stream` 冻结问题，也不动现有三个未 push 的提交。

## 0. 结论摘要

- **路线 A 可行**：保留 XCTest 只做后台保活，`initializeForUITesting=false`，
  UI 树换 `remoteAXService`；不启用 Automation Mode，所以没有
  “Automation Running”。
- **UI 需要改**：新增“控制引擎”选择（自动 / 无遮罩 / 兼容）、首页状态、
  启动前检查、重启提示、诊断信息、`/remote` 状态行。不是后端开关就够了。
- **LoopCtrl Pair 不需要重写 Web 控制器**：`RemoteHTML` 已经是自包含、
  相对 URL、跨源、多设备、支持 relay/LAN 的页面；Pair 先做“打开现有
  `/remote` 页面”即可，后续再做本地反代 WebUI。
- **真正的抉择是页面托管在哪里**：手机 / Pair 本地 / relay / 独立静态源。
  默认不建议让 relay 直接托管带密钥的页面（relay 可篡改 JS 偷 key）。

## 0.1 代码触点

| 区域 | 文件 | 用途 |
| --- | --- | --- |
| CoreDevice 现有链路 | `LoopCtrlKit/CoreDeviceInput.swift` | 隧道 / Indigo / displayservice，已有 |
| AX 新链路 | `LoopCtrlKit/CoreDeviceAX.swift`（新） | remoteAXService / AXP / walk |
| RPC 能力 | `LoopCtrlKit/RPCMethod.swift` | `device_info`、capability tags |
| UI 树/动作 | `LoopCtrlUITests/ActionHandler.swift` | page_source、find_element、type、launch |
| XCTest 启动 | `LoopCtrlUITests/LoopCtrlUITests.swift` | setUp / testStartServer / 后台保活 |
| 进程内 runner | `LoopCtrlApp/Runner/InProcessRunner.swift` | `initializeForUITesting`、启动 URL |
| App UI | `LoopCtrlApp/Views/SettingsView.swift`、`OptionsView.swift`、`AppStrings.swift` | 引擎选择、状态、诊断 |
| Web 控制页 | `LoopCtrlKit/RemoteHTML.swift` | 状态行、i18n、页面来源 |
| Pair | `pair/src-tauri/src/lib.rs`、`pair/ui/` | 配对后打开控制页 / 本地 WebUI |
| Pair 核心 | `pair/crates/pair-core/` | 设备发现、记录、后续控制入口 |
| relay | `server/connect/relay/` | 只代理；若托管页面需单独决策 |

## 1. 路线 A 对 UI 的影响

### 1.1 为什么必须在启动前选

`initializeForUITesting` 在 `_XCTestMain` 启动时决定；XCTest 每进程只能
bootstrap 一次（`docs/runner-merge-spike.md` 已记录）。因此：

- 切换引擎 = 重启 LoopCtrl。
- UI 不能“运行中静默切换”；必须显示“重启后生效”。
- **无遮罩只在 iOS 27+ 可用**：兼容模式固定走 XCTest；启动 URL 里的
  `engine` 只用于报告/行为，不用来关遮罩。

### 1.2 建议的界面变化

| 位置 | 现在 | 改成 |
| --- | --- | --- |
| 首页状态卡 | 配对 / 磁盘镜像 / 服务 | 增加一行“控制引擎”：自动 / 无遮罩 / 兼容；待重启时显示“重启后生效” |
| 设置 › 连接 | 端口 / 局域网可见性 | 增加“控制引擎”分段选择器 + 一条 footer；无遮罩仅 iOS 27+ 可选 |
| 启动按钮 | 直接 start | 启动前检查 iOS、DDI、隧道、AX 探针；失败时弹“改用兼容模式 / 取消” |
| 服务信息 | 服务状态 | 增加引擎、AX 状态、最近错误、回退原因 |
| `/remote` 状态行 | CoreDevice / XCTest | 增加“无遮罩 / 兼容”；AX 树时显示 AX |
| 首次选择无遮罩 | 无 | 一次性说明：状态栏不再显示 Automation Running；切换需重启 |
| 老设备 | 无 | 只显示“兼容（XCTest）”；无遮罩置灰并说明需要 iOS 27+ |

### 1.3 三种模式语义

- **自动（默认）**：iOS 27+ 且 AX 探针成功 → 无遮罩；否则 → 兼容。
  回退时首页状态卡显示橙色提示和原因，不静默。
- **无遮罩**：严格模式；iOS 27+ / DDI / 隧道 / AX 任一不满足就不启动，
  提示“改用兼容模式”，不偷偷回退。
- **兼容（XCTest）**：当前行为；保留 Automation Running；老设备和排障用。

### 1.4 文案与布局

- 新增字符串走 `LoopCtrlApp/Views/AppStrings.swift` 的 UI 表，
  en / zh-Hans / zh-Hant 三份；runner 侧走 `LoopCtrlUITests/Localized.swift`。
- 遵守现有界面规则：不要堆说明文字；模式选择器 + 一条 footer + 状态行
  足够，详细解释放一次性说明或诊断页。

## 2. LoopCtrl Pair 分析

### 2.1 现状

- Pair 是 Tauri + Svelte 桌面壳，核心是 Rust `pair-core`：USB 信任、
  Developer Mode、生成 RemotePairing/lockdown 记录、写入 LoopCtrl、
  校验。它不做运行时控制。
- Pair 的桌面 UI 本来就是 Svelte（Web 技术）；“网页版”不是重写界面，
  而是决定由谁托管、浏览器怎么连到手机。
- 控制页 `LoopCtrlKit/RemoteHTML.swift` 是一个自包含 HTML/JS：
  - 所有 URL 相对 `activeBase`，能挂在 `/remote` 和 `/d/<slug>/remote`；
  - 已有设备列表、跨源探测、按 URL 添加设备、每台设备独立 key；
  - key 存浏览器 localStorage，`/rpc` 在浏览器里加密；
  - 支持 relay / LAN / tailnet，页面在 relay 下已经工作。
- 手机端已有 CORS（`Access-Control-Allow-Origin: *`）和 `OPTIONS`；
  `/whoami` 故意只给同源（不返回 CORS 头），跨源设备用自己的 key。
- relay 已经代理手机 `/remote` 及 `/pair`、`/rpc`、`/stream` 等相对路径，
  所以“relay 上的控制页”目前已经以 `/d/<slug>/remote` 的形式存在，
  只是 HTML 来自手机，不是 relay 自己托管。

### 2.1a 部署形态与 USB 边界（老 iOS 配对的关键）

| 形态 | USB 首次配对 | 运行时控制 | 说明 |
| --- | --- | --- | --- |
| 本地原生 Pair（现状） | ✅ | —（只配对） | `pair-core` 直接访问系统/内置 usbmuxd |
| 本地 WebUI（Pair 起 localhost server） | ✅ | ✅ | 浏览器只是 UI；USB 仍由本地进程处理 |
| 云端 WebUI（relay / 静态站） | ❌ | ✅（已配对设备） | 云端看不到用户桌面的 USB；老 iOS 无法首次配对 |
| 纯浏览器 WebUSB | ⚠️ 不可靠 | ⚠️ 需自建 usbmux/TCP 转发 | macOS/Windows 的 iPhone 接口被系统驱动占用；Chromium-only；协议要重写 |

结论：

- **老 iOS（16–26）的首次配对必须留在本地原生进程**。它需要 USB
  bulk、usbmuxd、lockdown TLS/SRP、RemotePairing、AMFI Developer Mode、
  AFC 写入和校验；浏览器/云端拿不到这些能力。
- 注意：Pair README 写明 iOS 27 以下都不能自己完成配对，所以纯网页/
  云端配对要覆盖的是整个 16–26 区间，不是个别版本；这更不现实。
- **云端 WebUI 只能控制已经配对的设备**（手机自己在线、LAN 或 relay）。
  未配对的老 iOS 只能显示“先在电脑/安卓上运行 LoopCtrl Pair”。
- **本地 WebUI 不影响现有配对**：`pair-core` 不变，Tauri 壳可以保留或
  变成后台服务；浏览器只访问 `127.0.0.1`，USB 仍由本地进程处理。
- 本地 WebUI 的配对页可以把现有 Svelte UI 的 Tauri `invoke` 换成
  `fetch` 到本地 server；`pair-core` 不变。若只想快，保留 Tauri 配对
  UI，另开一个控制页 tab 也可以。
- **不建议走 Chromium WebUSB 路线**：
  - macOS 的 iPhone usbmux 接口由 Apple 驱动/usbmuxd 占用，Chrome
    不能 detach；Windows 由 Apple Mobile Device USB 驱动占用，换
    WinUSB 会破坏 Apple Devices/iTunes；Linux 要先停 usbmuxd、配 udev，
    仍然脆弱。
  - WebUSB 只有 Chromium 桌面支持；Safari/Firefox/移动浏览器不行。
    iOS 上的 Chrome 也是 WebKit，不支持 WebUSB；把产品押在 WebUSB 上
    会直接失去这些用户。
  - 还要在 JS 里重写 usbmux、lockdown、RemotePairing、AMFI、AFC；
    现有 Rust `pair-core` 的价值全部丢掉。
  - WebUSB 最多做一个 time-boxed spike 来记录限制，不作为产品路线。
- **云端页面 + WebUSB 也不是“云端配对”**：USB 仍在用户的浏览器/电脑
  上，云端只是发页面；macOS/Windows 驱动和 Chromium-only 的限制不变。
- **云端页面 + 本地 agent** 的“混合配对”技术上可做，但要处理 HTTPS
  页面访问 `127.0.0.1` 的 Private Network Access/CORS、端口发现和
  token；浏览器差异大，不作为首选。首选本地 WebUI 自己服务页面。
- 理论上可以把 `pair-core` 编译成 WASM、把 USB transport 换成 WebUSB；
  但 macOS/Windows 驱动、Chromium-only、tokio/TLS/USB 的 WASM 化仍是
  硬成本，不作为产品路线。
- **安全**：本地 WebUI 只 bind `127.0.0.1`，用随机端口 + 一次性 token +
  CSRF 防护；不要 bind `0.0.0.0`，否则同一 Wi-Fi 的任何设备都能尝试
  配对/控制。
- **Android**：可以让 Android App 自己起 localhost WebUI，USB Host
  权限仍在 App 进程里；这是可选的本地 WebUI 形态。
- **产品分层**：老 iOS = 本地 Pair（原生 USB）；iOS 27+ = 手机自配对 +
  云端/relay 控制。不要把“云端配对老 iOS”作为承诺。
- iOS 27+ 不需要 Pair；Pair 的价值主要在 iOS 16–26。对老 iOS，Pair
  本地 WebUI 是“配对 + 首次控制”的自然入口；云端只负责之后的远程控制。
- 想要“webadb 那种网页效果”，iOS 27+ 不需要 WebUSB：手机自配对后，
  网页/云端直接控制。WebUSB 只对老 iOS 的首次配对有意义，而那正是
  最难、最需要本地 USB 的场景。
- **支持成本**：云端 WebUI 必须把“本地配对”做成明确步骤，否则老 iOS
  用户会以为网页能配对；WebUSB 的驱动/浏览器差异会显著增加支持成本。

为什么 Android 的 WebADB 能行，iOS 的 WebUSB 不行：

| | Android WebADB | iOS WebUSB |
| --- | --- | --- |
| USB 接口 | ADB 专用接口，host 工具可直接用 | usbmux 厂商接口，Apple 驱动/usbmuxd 占用 |
| OS 驱动 | WinUSB/Google 驱动可配合；macOS/Linux 可 claim | macOS/Windows 被 Apple 驱动占用，Chrome 不能 detach |
| 协议 | ADB packet + RSA auth + shell，已有 TS 实现 | usbmux + lockdown TLS/SRP + RemotePairing + AMFI + AFC + DDI |
| 浏览器 | Chromium 桌面；Android Chrome + OTG 也可 | 只有 Chromium 桌面；Safari/Firefox/移动浏览器不行 |
| 首次配对 | 手机弹 RSA 授权，点 Allow | host 侧 trust/pairing record；老 iOS 还要 Developer Mode/AMFI |
| 结论 | 纯网页可行（webadb） | 纯网页不作为产品路线；本地 helper 才行 |

补充：Android 的 WebADB 是把 ADB 协议在 TypeScript 里重写一遍；iOS 要在
浏览器里重写的是 usbmux + lockdown + RemotePairing + DDI 服务栈，体量
和风险完全不是一个级别。即使 Linux 上停掉 usbmuxd 后用 WebUSB claim
成功，macOS/Windows 用户仍然用不了，不能作为产品形态。

支持矩阵：

| 场景 | 首次配对 | 之后控制 |
| --- | --- | --- |
| 老 iOS 16–26 | 本地 Pair（USB，原生） | 本地 WebUI / LAN / relay |
| iOS 27+ | 手机自配对（DDI + 隧道） | 本地 WebUI / LAN / relay |
| 已配对设备 | — | 云端/本地控制页 |
| 纯浏览器 / WebUSB | 不承诺 | 不承诺 |

### 2.2 Pair 直接控制的四种做法

| 方案 | 做法 | 粗估 | 风险 |
| --- | --- | --- | --- |
| A. 打开现有页面 | Pair 发现 LAN/relay URL；USB-only 时本地转发 8300，打开 `/remote` | 2–5 天 | 低；依赖 LoopCtrl 正在运行 |
| B. Pair 本地 WebUI | Pair 起 localhost HTTP server，服务同一页面，反代 `/pair` `/rpc` `/stream` `/whoami` `/remote/*` | 1–2 周 | 中；页面抽取、流式反代、key 不进 Pair |
| C. Relay 托管页面 | relay 直接服务页面/设备仪表盘 | 2–4 周 | 高；relay 可篡改 JS 偷 32 字节 key，破坏“relay 不可信”模型 |
| D. 独立静态 WebUI | 页面放独立静态源（自有 CDN / GitHub Pages），连 relay 或 LAN | 1–2 周 | 中；需要可信托管、版本与更新机制 |

建议顺序：**A 现在做；B 作为完整体验；C 必须先拍板信任模型；D 是“托管
WebUI”的推荐形态**（relay 只代理 RPC/stream，不碰页面代码）。

### 2.3 为什么没有想象中麻烦

- 页面不是深嵌在 iOS UI 里，而是一个独立 HTML 字符串；相对 URL 和
  `activeBase` 已经处理了“不在手机同源”的情况。
- 页面已有设备列表、添加 URL、每设备 key、relay/LAN 切换；不需要重做
  前端。
- relay 路径已经通了；`/d/<slug>/remote` 就是现成的“部署在中继上”的
  控制页（HTML 由手机提供）。
- Pair 已有 usbmuxd / 内置 usbmuxd / 网络设备发现；加一个本地 TCP 转发
  或 localhost 反代，比重新实现一套控制协议小得多。

### 2.4 真正的麻烦

- **key 不能进 Pair**：Pair 反代时应让浏览器走 `/pair` 的 X25519 流程，
  不要用 `plain:true`；否则 Pair 进程能看到 32 字节 key。
- **流式反代**：`/stream` 是长连接、按帧写出，不能整包缓冲；要处理
  `Connection: close`、chunked 和客户端断开。
- **`/whoami` 同源**：本地反代同源没问题；如果页面直接跨源连手机，
  `/whoami` 读不到（设计如此），只能靠已存 key。
- **origin 变了 key 不共享**：页面把 key 存在 localStorage，按 origin
  隔离；手机页、Pair 本地页、relay/静态页是三个 origin，用户需要重新
  配对或手动导入 key。托管 WebUI 要固定一个 origin。
- **LoopCtrl 必须在运行**：Pair 不能控制一个没启动 LoopCtrl 的手机。
  可以在 Pair 里加“打开 LoopCtrl”（URL scheme / appservice），但 DDI、
  隧道、服务仍要用户准备。
- **页面单一来源**：现在页面是 Swift 字符串，且有 `PageUpdate` 签名更新
  机制。Pair/静态站要用同一份页面，最好先抽成共享资源；否则三处副本
  迟早不一致。
- **relay 信任**：如果 relay 直接服务页面，它可以在 JS 里加一行把 key
  发走；这和当前“relay 只看 sealed envelope”的模型冲突。不要让 relay
  托管带 key 的页面，除非明确接受这个信任模型。
- **现状的同一个问题**：relay 现在代理手机 `/remote`，理论上也能篡改
  首次加载的 HTML 偷 key；“relay 只看 sealed envelope”只对 RPC/stream
  成立。若要把“relay 不可信”做实，页面必须来自可信源（手机/LAN、
  Pair 本地、或独立静态源），relay 只代理 RPC/stream。自建且只服务
  自己的 relay 可以接受这个风险；多租户/第三方 relay 不能。
- **Secure Context**：`localhost` / `127.0.0.1` 通常是安全上下文，
  WebCodecs/WebCrypto 可用；真正受限的是 `http://<LAN IP>` 的直连页面。
  所以 Pair 本地反代反而比 LAN 直连更适合完整播放路径；LAN 直连仍靠
  页面已有的 MSE/纯 JS 回退。
- **老 iOS**：仍然只能兼容模式；Pair 的 WebUI 要显示引擎，不能承诺
  无遮罩。

### 2.5 Pair 的 TodoList（独立线）

**Phase 0：部署边界（先定）**

- [ ] 明确“本地 Pair 做 USB 配对，云端只做已配对设备的控制”。
- [ ] 不把 Chromium WebUSB 作为产品路线；最多做 time-boxed spike，
      记录 macOS/Windows 驱动、Chromium-only、协议重写三条限制。
- [ ] 可选 WebUSB spike（1–2 天）：Linux + Chrome，停 usbmuxd，claim
      接口、读 descriptor、尝试 usbmux 握手；macOS/Windows 预期失败；
      结论只用于文档，不进入产品。
- [ ] 本地 WebUI 只 bind `127.0.0.1`，随机端口 + 一次性 token +
      CSRF；不暴露到局域网。
- [ ] 云端遇到未配对的老 iOS：只显示“在电脑/安卓上运行 LoopCtrl Pair”，
      不尝试 USB。

**Phase 1：打开现有页面（先做）**

- [ ] 配对完成后显示“打开控制页”按钮。
- [ ] 优先用手机 LAN 地址；有 relay 连接时用 relay URL。
- [ ] USB-only：用 usbmuxd 起本地 TCP 转发到手机 8300，打开
      `http://127.0.0.1:<port>/remote`。
- [ ] USB 转发用固定本地端口（如 18301），否则 origin 变化会丢
      localStorage 里的 key。
- [ ] 端口默认 8300，允许用户输入；后续可用 Bonjour/`_loopctrl._tcp`
      自动发现。
- [ ] 探测 LoopCtrl 是否在运行；不在时显示“先在手机上启动 LoopCtrl”，
      可选“打开 LoopCtrl”（URL scheme / appservice）。
- [ ] 显示 `device_info.control_engine`（无遮罩 / 兼容），老设备标兼容。
- [ ] 不在 Pair 里保存或打印 key；浏览器自己配对。

> Phase 1 的直连页面在 LAN IP/端口变化时会换 origin，localStorage 里的
> key 要重新配对；要稳定体验就进 Phase 2 的本地反代。

**Phase 2：Pair 本地 WebUI（体验完整版）**

- [ ] 把 `RemoteHTML` 抽成共享静态资源（手机、Pair、静态站同一份）。
- [ ] Pair 内起 localhost HTTP server（axum/hyper），服务页面 +
      `/remote/manifest.webmanifest`、`/remote/icon.png`、`/remote-sw.js`。
- [ ] 反代 `/pair`、`/rpc`、`/stream`、`/whoami`、`/remote/*` 到手机；
      流式转发，不缓冲。
- [ ] 走 X25519 `/pair`；Pair 进程不接触明文 key。
- [ ] WebUI tab：启动/停止、地址、二维码、当前引擎、日志。
- [ ] 处理 USB、LAN、relay 三种上游；上游切换时页面不丢 key。

**Phase 3：托管 WebUI（可选，先拍板）**

- [ ] 决定 C（relay 托管）还是 D（独立静态源 + relay 只代理）。
- [ ] 如果 D：静态站版本管理、页面签名/哈希、relay URL 输入。
- [ ] 如果 C：明确信任警告、账号/设备列表、key 处理策略；默认不做。
- [ ] 设备仪表盘/landing page（可选，不是控制页本身）。
- [ ] 更新 Pair README / 支持矩阵：老 iOS 必须本地配对；iOS 27+ 可
      自配对后云端控制；WebUSB 不支持。

## 3. 路线 A 的 TodoList

### 2026-11-08 实现进展

代码已完成并构建通过（单一 app，final build 见 `LoopCtrlKit/BuildStamp.swift`）：

- [x] `idevice` AX 模块、AXP 编解码、FFI、`CoreDeviceAX.swift`。
- [x] `CoreDeviceActionHandler`：`page_source` / `find_element` / `tap` /
      `swipe` / `home` / `key` / `type` / `clear_text` / `launch_app` /
      `activate_app` / `screenshot` / `clipboard` / `open_url` / `wait` /
      `wait_for`。
- [x] CoreDevice pasteboard / screencapture / appservice FFI wrapper。
- [x] `ControlEngine`（自动 / 无遮罩 / 兼容）、UI 分段选择器、首页状态行。
- [x] `initializeForUITesting=false`、coredevice 模式跳过 `XCUIApplication`
      和 testmanagerd UI 调用、静音音频保活 + `audio` background mode。
- [x] `auto` 在启动前做隧道探针；隧道不可用回退兼容模式（已在真机验证）。

已在 iPhone 17 / iOS 27.3（Shadowrocket 回环隧道）验证：

- [x] 无遮罩模式能启动，`device_info` 返回 `control_engine=coredevice`、
      `coredevice.tree=ax`。
- [x] `auto` 在隧道可用时选 `coredevice`，不可用时回退 `xctest`；
      切回 `coredevice` 后恢复无遮罩。
- [x] 设置页“控制引擎”选择器显示“自动 / 无遮罩 / 兼容”，并有重启提示。
- [x] `open_url` 在 coredevice 模式可用；后台短测 relay 仍响应。
- [x] `ax_probe` 在 Settings 返回 14 个元素、约 179ms；`page_source`、
      `find_element`、`tap` 已验证能切换 Settings 页面。
- [x] `launch_app`（Settings）、`home`、`screenshot`（1206×2622 PNG）、
      `clipboard set/get`、`wait`、`wait_for` 已验证。
- [x] ASCII `type` 与 `clear_text` 已验证；搜索框输入 `Wi-Fi`、清空成功。
- [x] `gesture` 1 指/2 指路径已接入并验证：Settings 单指拖动可滚动；
      3–5 指明确返回未实现，不再报“gesture is not implemented”。
- [x] 截图确认状态栏没有 “Automation Running” 文本；右上角红手是
      LoopCtrl 自己的 Live Activity（`hand.tap.fill`），不是 XCTest 遮罩。

当前仍未覆盖：

- [ ] 非 ASCII `type` 依赖 pasteboard + Command-V；在微信/豆包输入法下
      Cmd-V 会被键盘候选栏拦截，文字没有进入输入框。Universal HID 的
      Command/Shift 位在 mainKeyboard 上也被忽略（只输入了字母本身）。
      结果现在带 `verified:false` 和 warning，不会假装成功。
- [x] SpringBoard 主屏 `ax_probe`：2026-11-10 实机返回 20 个节点（早先的「只有根节点」
      是前台切换后的瞬时状态，walk 现在会重连重试）；App 内页面正常。
- [ ] `collect` / `scroll_to_element` 仍是 `-32601`；SpringBoard overlay、
      键盘、OCR fallback、前台 app 解析未移植。
- [x] 30 分钟后台验收：build `2026-11-08 21:16` 在 coredevice 模式下
      打开 Safari 后退到后台，每 5 分钟经 relay 调 `device_info`，30 分钟
      全部成功；final build `22:42` 再做了 60 秒后台复测。
- [ ] 锁屏 30 分钟未测（需要手动锁屏；本轮只验证了切到其他 App 的后台）。
- [ ] 旧设备（iOS 16/17）兼容模式、锁屏/低电量回归未跑。

### P0：on-device AX 探针（go/no-go，1–2 天）

- [x] `idevice` 新增 AX 模块：连 `remoteAXService`、DTX 握手、
      `deviceAPIVersion`、`clientNeedsAccessibility`。
- [x] AXPTranslatorRequest 编码 / AXPTranslatorResponse 解码（照 Pinky
      `axp.go`）；frontmostApp + attributes walk。
- [x] FFI：`ax_connect_rsd`、`ax_walk_rsd`、`ax_free`；更新
      `Frameworks/IDevice.xcframework/.../idevice.h`。
- [x] `LoopCtrlKit/CoreDeviceAX.swift`：handle、walk、元素模型、
      `(pid, objectID)` ref、错误/冷却。
- [x] 新增 Swift 文件后跑 `xcodegen generate`（见交接文档的大坑 #3）。
- [x] AX 只放 `LoopCtrlKit` 一份；不要跨 target 副本碰 Swift 类
      （交接文档大坑 #1），诊断走 os_log。
- [x] App 内 debug RPC `ax_probe` 已用 Shadowrocket 回环隧道跑通：
      Settings 返回 14 个元素，约 179ms。根因是 AXP `objectID` 的 UID
      未解析，导致子节点 ID 全为 0；修复见 patch `0006`。
- [x] 验收：iPhone 17 / iOS 27.3，不连电脑，返回带 frame 的树；
      状态栏无 Automation Running 文本；连续 10 次 walk 77–441ms，均 < 1s。
      （SpringBoard 主屏当时只返回根节点；2026-11-10 实测已是 20 个节点。）
- [x] 许可证：AXP 逻辑参考 Pinky（Apache-2.0），在 `NOTICE.md` 补 attribution。

### P0b：引擎/后台保活实验（可与 P0 并行，约 1 天）

这一项不依赖 AX，先验证路线 A 的最大风险：

- [x] 只把 `initializeForUITesting` 改成 `false`，不接 AX；用现有
      server 启动。
- [x] 截图确认状态栏没有 Automation Running 文本；右上角红手是
      LoopCtrl Live Activity，不是 XCTest 遮罩。
- [x] 切到其他 App 进后台 30 分钟，再从 relay 调 `/rpc`（已通过）。
- [ ] 锁屏 30 分钟，再从 relay 调 `/rpc`（待测）。
- [x] 后台保活由静音音频承担（`SilentAudioKeepAlive`），30 分钟后台
      探测全部成功；不依赖 testmanagerd 的后台断言。
- [x] 如果被挂起，先解决 keep-alive（`continuous` 单独 / silent audio /
      parked 测试会话），再投入 AX 的 P1/P2。

### P1：AX 树替换 XCTest 树（3–5 天）

- [x] 先评估两条路：A) 抽 `SnapshotSource` 协议复用现有
      `ActionHandler`；B) 新增 `CoreDeviceActionHandler`，只复用纯函数
      （渲染、匹配、坐标）。优先 A 如果改动可控；否则 B，保证 XCTest
      路径不动，不复制整份 8000 行逻辑。
- [x] `page_source` / `find_element` / `wait` / `wait_for` 改 AX。
- [x] `collect` / `scroll_to_element` 改 AX。
- [ ] SpringBoard 弹窗/横幅、键盘、被遮挡元素、离屏列表：照 Pinky
      `observe_rax.go` 移植。
- [x] SpringBoard 主屏的 AX walk：2026-11-10 实测 20 个节点；刚切前台时偶发只有根节点，重连重试覆盖。
- [x] 前台 App：AX frontmost PID → appservice `list_processes` /
      installation proxy → bundle id/name；失败时按 AX label 兜底。
- [x] 保留 OCR fallback：AX 空/稀疏时沿用现有 `page_source` 的 OCR 逻辑。
- [ ] ref 语义：`(pid, objectID)` + frame；点按仍走 Indigo。
- [ ] 运行中 AX 连续失败：提示切到兼容模式并重启；不静默启用 XCTest，
      避免遮罩突然出现。
- [x] `device_info` 增加 `control_engine`、`coredevice.tree`、
      `ax_state`；`capability_tags` 增加 `coredevice_ax`、
      `no_automation_overlay`。
- [x] `/whoami` 增加 `control_engine`（不含 key），让 Pair/控制页在未配对
      前也能显示当前引擎。
- [ ] 验收：同一批页面在 AX 和 XCTest 下的树形状/元素数/延迟对比。

### P2：CoreDevice 动作补齐（3–5 天）

- [x] `type`：ASCII 使用 HID 单键（已验证 Wi-Fi）；`clear_text` 使用
      100 次 Backspace（已验证清空）。中文/emoji 仍走 pasteboard + Cmd-V，
      但第三方键盘会拦截，结果标记 `verified:false`。
- [x] `launch_app` / `activate_app`：appservice；确认前台。
- [x] `screenshot`：screencaptureservice；失败时用 display frame；
      `bundle_id` 裁剪用 AX 的 app frame。
- [x] `clipboard`：pasteboardservice。
- [x] `home`：Indigo button，已验证回到主屏。
- [x] `gesture`：1–2 指按时间路径回放；3–5 指明确拒绝。
- [x] `power` / volume / `app_switcher` / `notification_center` / `control_center`：HID 手势。
- [x] `keep_awake` 已用静音音频验证；`system_screenshot` 的
      Power+VolumeUp HID chord 已在真机确认写入相册。
- [x] `rotate`：CoreDevice orientation service（Rust 侧已有）或 HID；
      记录与 XCTest 的行为差异。
- [x] 验收：树/查找/点击/滑动/手势/Home/ASCII 输入/清空/截图/剪贴板/
      启动/URL/等待在 coredevice 模式跑通；无 XCTest 调用。非 ASCII
      输入和 3–5 指手势仍受限。

### P3：引擎模式 + 后台保活（1–2 天）

- [x] `ControlEngine` 枚举 + UserDefaults + `loopctrl://start?engine=...`。
- [x] `InProcessRunner.makeConfiguration`：coredevice 模式
      `initializeForUITesting=false`；xctest 保持现状。
- [x] coredevice 模式下跳过 `XCUIApplication` 构造和 testmanagerd
      UI 调用；测试仍作为 unit test 跑着。
- [x] coredevice 模式下跳过 `QuiescenceDisabler` 和 `setAXTimeout`；
      `EarlyURLHook` 仍保留用于 `loopctrl://` URL 投递（不启用 Automation
      Mode，也不触发遮罩）。
- [x] coredevice 模式下 Stop/Start 不调用
      `AutomationSession.releaseAutomation` / `reacquire`；这两个只属于
      xctest 模式。
- [x] 最小实验：启动后截图确认无遮罩（当前 build 已复核）；后台 30 分钟
      服务仍可响应。
- [x] 如果被挂起：依次测试 `UIBackgroundModes: continuous` 单独、
      silent audio、保留 parked 测试会话；记录结论。
- [x] 验收：无遮罩；后台 ≥ 30 分钟；Start/Stop 正常；切换需重启提示。
      锁屏 30 分钟仍单列在 P0b 待测。

### P4：App UI（3–5 天）

- [x] 首页状态卡增加“控制引擎”行；待重启状态。
- [x] 设置 › 连接增加分段选择器 + footer；老设备禁用无遮罩。
- [x] 待重启时给“退出 LoopCtrl”按钮（确认后 exit(0)）：控制引擎页。
- [x] 待重启时 Start 仍用当前 boot 模式，banner 明确“切换尚未生效”，
      避免用户以为无遮罩已经生效。
- [ ] 启动前检查 + 失败弹窗（改用兼容 / 取消）。
- [x] 引擎、通道状态、失败原因：首页“控制引擎”行 + 控制引擎页
      （2026-11-10；AX 状态未单列）。
- [ ] 首次选择无遮罩的一次性说明。
- [x] `/remote` 状态行：无遮罩 / 通道未连接 / 蜂窝受限（2026-11-10）。
- [x] 截图/UI 测试覆盖：自动/无遮罩/兼容/待重启/老设备/失败（手动截图
      验证选择器与状态行；自动化 UI 测试仍可补）。

### P5：回归与发布（3–5 天）

- [ ] 设备：iPhone 17 iOS 27.3、旧 iOS 16/17 设备（兼容模式）。
- [ ] 构建：单一包回归；engine 参数通过 `loopctrl://start` 传入。
- [ ] 网络：USB、LAN、relay、蜂窝、锁屏、低电量、前后台切换。
- [ ] App 回归：微信、小红书、Safari、设置、照片、时钟、键盘、
      SpringBoard 弹窗。
- [ ] 性能：AX walk、CPU、电量、流延迟。
- [ ] 文档：README、SKILL.md、docs/remote-control.md、
      docs/coredevice-ax-no-overlay.md、Pair README。
- [ ] 发布：capability tags、页面版本、迁移说明；老设备继续 XCTest。

## 4. 默认建议（待你确认）

1. **引擎默认“自动”**：iOS 27+ 且 AX 可用走无遮罩，否则兼容；回退要
   显示原因。严格“无遮罩”作为高级选项。
2. **Pair 先做 Phase 1**：复用手机现有 `/remote`，不先做本地 WebUI；
   Phase 2 在 P0 通过后再排。
3. **不让 relay 托管带 key 的页面**：保持“relay 不可信”；如果要做托管
   WebUI，优先独立静态源（方案 D）。
4. **页面抽取放在 P0 之后**：先验证 AX，再动 `RemoteHTML` 的单一来源，
   避免同时改协议和页面。
5. **老设备只给兼容模式**：不承诺 iOS 16–26 无遮罩。

## 5. 主要风险

- 后台存活：去掉/绕过 XCTest 后，testmanagerd 的 per-PID assertion 是否
  还在；这是路线 A 的 P3 关键实验。
- AX 覆盖：WebView、SpringBoard 浮层、离屏列表、被遮挡元素。
- 打字：pasteboard + Cmd-V 的焦点/剪贴板恢复/中文输入。
- 流式反代：Pair WebUI 的 `/stream` 不能缓冲，否则页面卡死。
- relay 信任：页面托管位置决定 key 是否暴露给 relay。
- 双份页面：手机 Swift 字符串、Pair 资源、静态站副本必须同源同版本。

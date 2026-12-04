# LoopCtrl 桌面端架构与 CY-Horizon 接入设计（一核两壳）

状态：P0 + P1 + P2 核心实施完成并通过自动化测试验证（2026-11-28）；真机（iOS 16–26 USB/Relay）与 Windows/Linux 实屏 GUI 手工验收待真机阶段执行。
适用范围：`LoopCtrl/desktop/`（统一 Go 核心、MyGo 独立桌面端、CY-Horizon 接入适配），以及现有 iOS 端 `/remote` Web 控制器的边界约定。

---

## 1. 定位与总体架构（一核两壳）

LoopCtrl 桌面端采用**「一核两壳、前后端统一于单个纯 Go 引擎」**架构，绝不维护两套并行控制逻辑：

- **统一核心引擎（`desktop/`，纯 Go、`CGO_ENABLED=0`、无 cgo）**：单一可交叉编译的二进制 `loopctrl-desktop` 承载全部设备发现、加密协议、多机租约、安全策略、审批中心、单流分发 Hub、MCP 服务端、本地控制 API 与轻量回环 WebMirror。
- **壳 A · 独立跨平台桌面端（P1，基于 `github.com/egoist/mygo` Native UI）**：功能与交互对齐 Pinky——纯 Go GPU 自绘无 WebView（macOS / Windows / Linux 零 cgo 单二进制）、三栏控制台（设备侧栏 + 多机缩略图网格 + 60fps 原生投屏 + 右侧「待你处理/任务」）、不抢焦点浮窗审批卡、全局急停热键、系统托盘驻留、SQLite 任务历史与 fMP4 录屏导出、一键接入外部 MCP Agent（Claude Code / Codex / Cursor），并直接调用仓库现有 Rust 配对助手 `pair/`（`loopctrl-pair --json`）完成 iOS 16–26 USB 配对。
- **壳 B · CY-Horizon 外贸自动化接入层（薄适配）**：以同一二进制的 `daemon`（或 `mcp`）模式接入公司外贸自动化项目 `CY-Horizon`，通过 MCP 暴露手机自动化工具、将高风险业务审批委派给 CY-Horizon 的「等你」区与老板微信/飞书通道、将设备状态事件回流至 `cmh-bridge /events`，并通过轻量回环 `webmirror` 无 DOM 注入地嵌入 Electron 工作台看屏与人工接管。

```text
┌────────────────────────────────────────────────────────────────────────────┐
│  壳 A：独立桌面端 (P1, MyGo Native UI)  │  壳 B：CY-Horizon (Electron 薄适配)  │
│  三栏控制台 · 浮窗审批 · 录屏导出 · 一键MCP │  Sidecar/MCP · 外部审批 · WebMirror │
└───────────────────┬────────────────────┴─────────────────┬─────────────────┘
                    │ 进程内 API / Unix Socket · Named Pipe │ MCP (stdio/HTTP) + Control API + WebMirror WS
┌───────────────────▼──────────────────────────────────────▼─────────────────┐
│              统一 Go 核心引擎 · LoopCtrl Desktop Gateway (P0)               │
│  driver/loopctrl (USB/LAN/Tailnet/Relay) · driver/fake · [未来] driver/android │
│  screen (视图树解析/Ref/Diff/脱敏) · policy (风险分层/硬护栏) · approval (双模式) │
│  gateway (设备池/单机租约/动作管线/单流 Hub/TakeOver) · mcp · api · webmirror  │
└───────────────────┬──────────────────────────────────────┬─────────────────┘
                    │ 加密 JSON-RPC POST /rpc              │ 加密流 GET /stream + STATE/ACTION
┌───────────────────▼──────────────────────────────────────▼─────────────────┐
│                     手机端 · 现有 LoopCtrl iOS App                          │
│  LoopCtrlKit + LoopCtrlUITests (CoreDevice / XCTest / Broadcast)           │
│  /pair · /rpc · /stream · /schema · /skill  |  GET /remote (冻结为应急调试页) │
└────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. 现有手机端 Web 控制器（`/remote`）的取舍与冻结边界

手机内置的 `LoopCtrlKit/RemoteHTML.swift`（单文件 HTML/CSS/JS）由手机直接通过 `GET /remote` 提供服务（通过自建 Go Relay 时也是纯反向隧道透传）。面对独立桌面端与 CY-Horizon 集成，采取**「保留但功能冻结 + 资产提炼复用」**策略：

1. **为什么不能基于 `/remote` 套壳做桌面端或直接嵌入 CY-Horizon**：
   - **单机视角**：无全局设备池、无 Agent 单机租约与排队、无跨机监控网格、无本地 SQLite 任务历史与 fMP4 录屏。
   - **无网关级安全与风控**：手机端只有配对审批与机主全局暂停，无法实施像 Pinky 那样不依赖模型自律的网关级单步风控（付款/外发/删除前强制人工拍板、金融 App 屏蔽、禁填密码/验证码框、截图打码、点击即 `user_took_over`）。
   - **浏览器沙盒边界**：无法直接拉起本地 MCP stdio/HTTP 服务、无法调本地 USB 配对工具或注册全局急停快捷键。
2. **冻结边界**：
   - **保留**：保留手机端 `/remote` 作为「无桌面客户端时的零安装单机直连 / 应急运维控制页」，不删除、不破坏纯手机端用户路径。
   - **冻结**：即日起功能冻结。只修复协议与浏览器兼容性 Bug，**不再向 `RemoteHTML.swift` 新增多机调度、策略审批、历史录屏或业务功能**；所有新能力统一在 `desktop/` 的 Go Gateway 演进。
3. **控制权冲突消解（无缝人机接管）**：
   - Gateway 订阅手机 `/stream` 的 `STATE` 消息。
   - 当第三方操作员直接打开手机自带的 `/remote` 页面触控手机时，手机端会在 `STATE.people` 中广播 `kind: "person"` 且 `operating: true`（且 `tok` 不是 Gateway 自己的配对 token）。
   - Gateway 收到该状态后，自动置位本地 `user_took_over` 并暂停当前占用该手机的 Agent 租约，直到人工操作结束或主动交还，彻底消除直连 Web 与桌面 Gateway 之间的控制打架。
4. **前端资产复用**：
   - 将 `/remote` 已验证的 WebCodecs/MSE 解码、坐标映射与触控合成逻辑提炼成 Gateway 侧极简回环页面 `desktop/internal/webmirror/`（约 15 KB），专门用于 Electron 卡片嵌入及 Tailscale 安全看屏。

---

## 3. 目录与模块结构

```text
LoopCtrl/desktop/
├── go.mod                              # module github.com/Souitou-iop/LoopCtrl/desktop (go 1.27.3, CGO_ENABLED=0)
├── go.sum
├── Makefile                            # build / vet / test -race / cross (darwin, linux, windows)
├── README.md
├── cmd/loopctrl-desktop/               # 单一二进制入口：daemon / mcp / devices / relay / version (P1 扩展无参 GUI)
├── internal/
│   ├── driver/                         # 平台无关设备抽象接口（iOS / 未来 Android / Fake 共用）
│   │   ├── driver.go                   # Provider, Device, Stream, Waker, Unlocker, BatchRunner, Backgrounder, Files
│   │   ├── loopctrl/                   # ★ P0 主线：LoopCtrl iOS 协议与四路发现驱动
│   │   │   ├── crypto.go               # X25519 配对解包 + SecureEnvelope HMAC-CTR + Stream AES-256-GCM
│   │   │   ├── tokenstore.go           # 兼容 ~/.loopctrl/token.json (0600) 与 Relay 操作员 X25519 密钥
│   │   │   ├── client.go               # /whoami /pair /rpc /stream + stream_ack + Cloudflare Access
│   │   │   ├── device.go               # driver.Device 与 BatchRunner (run_steps) 实现
│   │   │   ├── relay.go                # 对接 server/connect/relay 管理 API (/v1/admin/devices, enrollments)
│   │   │   ├── discover.go             # USB / LAN(mDNS) / Tailnet / Relay 统一设备发现与路由优先级优选
│   │   │   └── paircli.go              # 封装调用 pair/ 的 loopctrl-pair --json（iOS 16–26 USB 配对）
│   │   ├── fake/                       # 脚本化模拟 iPhone（WhatsApp/TradeShop/BankApp/Login 场景 + 合成视频流）
│   │   └── android/                    # [未来支持计划] 仅含接口映射说明文档，P0/P1 暂不实现
│   ├── screen/                         # LoopCtrl page_source 树解析、稳定 Ref 哈希、紧凑渲染、Diff 与 OTP 脱敏
│   ├── policy/                         # 策略引擎（PaymentsOnly / PaymentsMessagesDeletions / EveryAction / ReadOnly / Allowlist）
│   ├── approval/                       # 审批中心（ModeLocal 本地审批 / ModeExternal CY-Horizon 外部委派）
│   ├── gateway/                        # 设备池、单机租约、Action Pipeline、单流 StreamHub、事件推送、TakeOver/StopAll
│   ├── mcp/                            # MCP 服务端（stdio + Streamable HTTP，支持 full 13 工具 / compact 10 工具集）
│   ├── api/                            # 独立于 MCP 端口的回环控制面 HTTP API（设备/租约/审批决策/接管/Relay 管理）
│   └── webmirror/                      # 轻量回环 WebMirror（127.0.0.1 WS + WebCodecs，供 CY-Horizon 嵌入与远程看屏）
└── integrations/cy-horizon/            # CY-Horizon Sidecar 契约、精简船坞 MCP 示例清单与集成指南
```

---

## 4. 多传输统一设备池（USB / LAN / Tailnet / 自建 Relay 四路合一）

LoopCtrl 手机端在所有传输路径上暴露完全一致的加密协议（`POST /rpc`、`GET /stream`、`GET /whoami`、`POST /pair`）。`driver/loopctrl` 采用**「1 个协议客户端 + 4 个发现提供者 + 1 个逻辑设备路由」**：

1. **链路分类与自动优选**：按手机稳定的 `device_id`（源自 `GET /whoami`）合并同一台物理设备的多条可达路径，默认路由优先级：
   `USB (127.0.0.1 转发) > LAN (局域网 / mDNS) > Tailnet (100.64.0.0/10) > Relay (https://<slug>.<relay>)`
2. **无缝升降级**：
   - 当设备先通过自建 Relay 上线时，桌面端可读取其 `/stream` `STATE.lan` 广播的局域网地址并在同网段可达时优先切换；
   - 拔掉 USB 线或切网时，逻辑设备 ID 不变，正在运行的外贸任务租约不断线。
3. **iOS 16–26 首次配对复用**：不重复造轮子，直接通过 `loopctrl-pair --json`（`pair/crates/cli`）驱动信任弹窗、开发者模式与写入 `pairingFile.plist`，并消费其逐行 JSON 事件流。
4. **自建 Relay 与海外卡机纳管**：
   - 桌面端长期持有操作员 X25519 公私钥，通过 `RelayClient` 调用 `POST /v1/admin/enrollments` 生成带自身 `key_id` 的 `loopctrl://connect?...` 邀请码（可转二维码），海外/机架 iPhone 扫码加入后即自动预授权该桌面端，且通过 `GET /v1/admin/devices` 自动同步进设备池。
   - 若 Relay 部署在 Cloudflare Tunnel + Access 之后，仅当目标 URL 的 `https` Origin 与配置的 `LOOPCTRL_RELAY_URL` 一致时，才附带 `CF-Access-Client-Id` / `CF-Access-Client-Secret` 请求头。

---

## 5. LoopCtrl v1 线协议精确契约（核自 Swift / Go 源码）

1. **配对（`POST /pair`）**：
   - `127.0.0.1` 回环可走 `{"client_name": "...", "plain": true}`；局域网/Tailnet/Relay 必须走 X25519 模式：客户端发送 `pub`（32B raw 公钥 base64），设备返回 `pub`（32B devicePub base64）与 `token_ct`（hex）。
   - 解包：`kWrap = HMAC-SHA256(X25519(clientPriv, devicePub), "loopctrl-pair" || clientPub || devicePub)`，`pad = HMAC-SHA256(kWrap, "loopctrl-wrap")`，`K = token_ct XOR pad`。
   - 令牌标识：`tok = hex(SHA256(K)[:4])`。
2. **加密 JSON-RPC 2.0 信封（`POST /rpc`，`LoopCtrlKit/SecureEnvelope.swift`）**：
   - 每请求生成 16B 随机 `nonce` 与秒级时间戳 `ts`（服务端允许误差 `±120s`）：
     - `K_mac = HMAC(K, "loopctrl-v1|mac" || nonce)`
     - `K_enc_req = HMAC(K, "loopctrl-v1|enc-req" || nonce)`
     - `keystream(Kx) = HMAC(Kx, nonce || be32(0)) || HMAC(Kx, nonce || be32(1)) || ...`
     - `ct = plaintext XOR keystream(K_enc_req)`
     - `tag = HMAC(K_mac, "v1" || tok_4B || be64(ts) || nonce || ct)`（注：`tok_4B` 为 4 字节原始二进制，非 hex 文本）
   - 响应验证：`tag_resp = HMAC(K_mac, "resp" || nonce || resp_ct)`，用 `K_enc_resp = HMAC(K, "loopctrl-v1|enc-resp" || nonce)` 异或解开。
3. **实时画面与状态流（`GET /stream`，`LoopCtrlKit/ScreenStreamWire.swift`）**：
   - 先通过加密 `/rpc` 调用 `stream_ticket` 获取一次性票据（约 60s 有效），再发起 `GET /stream?ticket=...&quality=...&codec=...&enc=1&ack=1`。
   - 帧格式：`len(u32 BE, 覆盖 type+payload) | type(u8) | payload`。
   - `type=0 (HELLO)` 恒为明文 JSON：`{"v":1,"enc":"none"|"aes-256-gcm","salt":"<hex>","viewer":"<id>"}`。
   - 当 `enc == "aes-256-gcm"` 时，后续消息用 `K_stream = HMAC(K, "loopctrl-stream-v1" || salt_bytes)` 解密：`iv = 0x00000000 || be64(counter)`（`counter` 从 `0` 递增），`aad = [type]`。
   - 消息类型：`1=CONFIG`、`2=FRAME (flags u8 | ts u64 BE | AVCC/HVCC access unit)`、`3=STATE`、`4=ACTION`。
   - 拥塞反馈：定期通过加密 `/rpc` 发送 `stream_ack{viewer, ts, queue_ms, key}`。
4. **`page_source` 解析（`LoopCtrlUITests/CoreDeviceActionHandler.swift`）**：
   - 每行缩进为 `2 * depth` 个空格，格式 `<Type>, label: '<label>'[, value: '<val>'][, id: '<id>'], {{x, y}, {w, h}}`（无坐标时末尾为 `remote` 或 `no frame`）。
   - 解析坐标框必须从行尾**最后一次出现** `, {{` 处切分，防止 label 或 value 本身包含 `{{` 或逗号时截断错位。

---

## 6. 核心控制面与安全管线（对齐 Pinky）

1. **Action Pipeline（由网关强执，不依赖 Agent 提示词自律）**：
   `租约与 App 作用域检查 → 策略引擎判定（Allow / Ask / Deny）→ 审批闸门（local 或 external）→ 执行驱动动作 → 刷新画面 & Diff & OTP 脱敏 → 发射状态/审批事件`
2. **安全策略分层**：
   - **硬护栏（`HardBlock`，无论本地还是 CY-Horizon 外部委派模式均在网关侧绝对拦截）**：
     - 屏蔽应用（`blocked_app`）：银行、钱包、支付密码器、密码管理器等默认对 Agent 隐身，禁止观察与交互；
     - 凭据保护（`credentials`）：禁止向 `SecureTextField` / 密码 / 验证码输入框 `phone_type`，并在文本结果中自动遮蔽 4–8 位验证码（`******`）。
   - **分级审批（Ask）**：
     - `PaymentsOnly`（默认）：拦截含金额或支付/下单/转账语义的提交操作；
     - `PaymentsMessagesDeletions`：额外拦截发消息/发帖/删除（外贸业务员常用档）；
     - `EveryAction`：除纯观察与滚动外全部确认；
     - 同步支持 `ReadOnly` 模式与单任务 `apps` 白名单。
3. **双模式审批中心（避免与 CY-Horizon 双重弹窗）**：
   - `ModeLocal`：等待桌面客户端/CLI 调用 `/api/v1/needs/{id}/decide` 放行；超过 45s 阻塞窗口返回 `approval_pending` + `approval_id`（避免 MCP 客户端 60s 超时），60s 无响应自动拒绝。
   - `ModeExternal`（CY-Horizon 托管模式）：Gateway 依然直接拒绝 `HardBlock`（银行 App / 密码框）；所有业务级 Ask 生成结构化 `NeedView`（含规则、意图、目标框坐标与截图）并通过事件通道委派给 CY-Horizon 的 `approvals.cjs`（「等你」区或老板微信/飞书审批），CY-Horizon 批复一次后回调 `/api/v1/needs/{id}/decide`。
4. **单流 Hub（`StreamHub`）**：每台设备最多建立 1 条上游 `/stream` 连接，最新 `CONFIG` 与最近关键帧缓冲在内存，向本地 WebMirror、未来 MyGo UI 与未来录屏器扇出；任一订阅者消费过慢时只跳过其自身队列直至下一关键帧，互不拖累。
5. **MCP 工具面**：支持 `full`（13 个工具，默认）与 `compact`（10 个工具，严格适配 CY-Horizon 船坞上限），同时提供 `stdio`（断连自动释放租约与撤回未决审批）与 `Streamable HTTP`（支持 Bearer Token 校验、会话复用及无 `Mcp-Session-Id` 客户端回退、DNS Rebinding 防护）。

---

## 7. CY-Horizon 接入契约与已识别陷阱

对照 `CY-Horizon` 现有源码核对后，确立以下接入边界（本仓不改动 `CY-Horizon` 源码，而是在 `desktop/integrations/cy-horizon/` 给出完整契约与示例）：

1. **规避 `plugins.cjs` 船坞插件两个硬限制**：
   - `CY-Horizon/apps/desktop/electron/plugins.cjs` 限制每个 MCP 插件最多注册 **12 个工具**，且只要清单声明 `permissions.outbound: true`，`effectiveRisk` 会把该插件的**全部工具**风险抬升到 `external`（导致只读 `phone_observe` 每次也弹审批）。
   - **推荐主路径（Sidecar 一等托管）**：CY-Horizon 主进程以 Sidecar 模式拉起 `loopctrl-desktop daemon --print-ready --approval-mode external --mirror --events-url <cmh-bridge>/events`，按工具真实风险注册到 `tools.cjs`（读屏为 `read`，外发/付款走外部审批）。
   - **轻量验证路径（Compact 船坞 MCP）**：提供 10 工具精简清单 `cmh-plugin.example.json`（严格满足 `tools.length <= 12` 与字符长度校验），可在不改 CY-Horizon 主进程的前提下直接由船坞托管 `loopctrl-desktop mcp --profile compact`。
2. **`cmh-bridge` 事件源白名单**：
   - 当前 `CY-Horizon/apps/desktop/electron/cmh-bridge.cjs` 的 `EVENT_SOURCES` 仅包含 `'dsh-hook'`。后续在 CY-Horizon 侧联调事件回流时，只需在该集合放行 `'loopctrl'` token 即可接收设备离线、人类接管、待审批等事件。
3. **无 DOM 注入内嵌看屏**：
   - 遵循 CY-Horizon PRD FR-U5（不再往页面注入 DOM），Electron 侧使用独立 `WebContentsView` 或工作台卡片加载 Gateway 提供的 `http://127.0.0.1:<port>/#<token>` WebMirror 页面；操作员在页面上的点击与滚轮通过控制 token 直达 Gateway `Touch`/`Key`，立即触发 `TakeOver` 暂停外贸 Agent。

---

## 8. 未来支持计划与分阶段里程碑

### Android 接入（未来支持计划）
- 当前主线为 **桌面端 + iOS（LoopCtrl 协议）**。
- `desktop/internal/driver/driver.go` 已保持完整平台无关抽象并预留 `PlatformAndroid` 与 `Backgrounder` / `Files` 可选能力接口；`desktop/internal/driver/android/doc.go` 记录了未来接入边界。
- 后续扩展 Android 时，只需新增 `internal/driver/android/`（`adb + scrcpy + companion`），`gateway`、`policy`、`approval`、`mcp`、`webmirror` 及 CY-Horizon 接入层均无需改动或引入平台分支。

### 分阶段里程碑

| 阶段 | 范围 | 状态 |
|---|---|---|
| **P0（核心网关与协议）** | `desktop/` Go 骨架、`screen` 解析/Diff/脱敏、`driver/loopctrl`（加密信封/流/Relay/PairCLI/四路发现）、`driver/fake`、`policy`、`approval`（双模式）、`gateway`（租约/Hub/事件）、`mcp`（stdio+HTTP/full+compact）、`api`、`webmirror`、CLI | **已完成**（`go test -race` + 3 平台 `CGO_ENABLED=0` 交叉编译通过） |
| **P1（独立 MyGo 桌面端）** | `internal/video/`（AVCC/HVCC 转 Annex B + purego FFmpeg 加载与截图自动回退）、`internal/agents/`（Claude Code / Codex / Cursor / Gemini CLI 一键写入、备份与 Skill 安装）、`ui/`（三栏桌面窗、不抢焦点浮窗审批卡、托盘、全局急停快捷键、Add Phone 与 Relay QR、Activity、Settings）及无参 `app` 启动入口 | **已完成**（已通过 `mygo/ui.NewTester` 无头 UI 竞态测试与 3 平台交叉编译；真机界面视觉与 Windows/Linux 真实显示环境待手工 QA） |
| **P2（历史、录屏与 CY-Horizon 联调）** | `internal/history/`（pure-Go `modernc.org/sqlite` 历史库、OTP 遮蔽/敏感屏幕不落盘截图、崩溃恢复、保留清理、单文件 HTML/JSON 导出）、`internal/recording/`（零依赖 pure-Go fMP4 录屏 + 锁屏/屏蔽应用/接管分段隐私暂停）、`gateway/events.go` `{kind, payload}` 信封适配，以及 `integrations/cy-horizon/loopctrl-sidecar.cjs` + `loopctrl-sidecar.test.mjs` | **已完成**（SQLite 历史、fMP4 盒/隐私门控测试、以及真实 `loopctrl-desktop --fake` 对接 CY-Horizon 仓内真实 `cmh-bridge.cjs` 与 `approvals.cjs` 的 `node --test` 契约测试通过） |
| **未来计划** | `internal/driver/android/`（adb + scrcpy + companion） | 预留接口 |

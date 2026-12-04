# LoopCtrl Desktop 接入 CY-Horizon 技术交接与架构讨论文档

> **致 CY-Horizon 开发 Agent**：
> LoopCtrl 桌面控制端（`/Volumes/SanDisk/Projects/LoopCtrl/desktop/`）已完成 P0/P1/P2 核心实现并通过纯 Go 单元测试、竞态检查与跨仓 Sidecar 契约联调。
> 本文档整理了 LoopCtrl 侧已就绪的能力、精确协议契约、候选接入方案，以及 **6 个需要你在 CY-Horizon 仓库内结合现有代码（`tools.cjs`、`approvals.cjs`、`cmh-bridge.cjs`、`becky.cjs`、`event-hub.cjs`、`WebContentsView`）评估并给出建议的关键问题**。
>
> **请你在阅读后给出**：
> 1. 你推荐的最终接入架构及原因；
> 2. CY-Horizon 侧具体的模块改造清单；
> 3. 需要 LoopCtrl 侧配合调整的点（例如审批阻塞窗口等）。

---

## 1. LoopCtrl 侧已就绪的交付物索引

| 模块 / 文件 | 路径（相对于 `/Volumes/SanDisk/Projects/LoopCtrl`） | 说明 |
|---|---|---|
| **统一纯 Go 核心与多平台二进制** | `desktop/cmd/loopctrl-desktop/` | `CGO_ENABLED=0` 单二进制（已验证交叉编译 `darwin/arm64` 31M、`linux/amd64` 32M、`windows/amd64` 33M）。内置 `app`（独立桌面 GUI）、`daemon`（Sidecar 守护模式）、`mcp`（stdio/HTTP MCP）、`devices`、`relay` |
| **CY-Horizon Sidecar 适配器** | `desktop/integrations/cy-horizon/loopctrl-sidecar.cjs` | 开箱即用 Node/Electron Sidecar 监督器：拉起 `daemon --print-ready`、接收并转发 `{ kind, payload }` 事件到 `cmh-bridge`、将 `approval.requested` 写入 `approvals.open()` 并在 `onDecided` 时自动回写 `/api/v1/needs/{id}/decide` |
| **跨仓 Sidecar 契约测试** | `desktop/integrations/cy-horizon/loopctrl-sidecar.test.mjs` | 已实测对接 CY-Horizon 真实 `cmh-bridge.cjs`（`POST /events`）与 `approvals.cjs`（`open` / `decide` / `onDecided`）及编译产物 `bin/loopctrl-desktop --fake` 通过 |
| **Sidecar 启动契约清单** | `desktop/integrations/cy-horizon/sidecar-contract.json` | 定义 spawn 参数、`readyOutputExample`、Control REST API 与 Webhook 事件列表 |
| **船坞精简 MCP 示例** | `desktop/integrations/cy-horizon/cmh-plugin.example.json` | 严格满足 CY-Horizon 船坞校验的 10 工具 `stdio` MCP 插件示例清单 |
| **整体架构与边界说明** | `docs/desktop-architecture.md` | 涵盖「一核两壳」设计、iOS USB/LAN/Tailnet/自建 Relay 四路发现、手机端 `/remote` 冻结与冲突消解 |

### 无真机本地联调方式
LoopCtrl Desktop 内置 `--fake` 模拟器（`iPhone 17 Pro (fake)`），内置 **SpringBoard**、**WhatsApp**、**TradeShop（触发付款审批 `Pay $12.80`）**、**BankApp（触发金融 App 硬拦截）**、**Login（触发密码框硬拦截）** 及合成视频流，CY-Horizon 开发与自动化测试可直接全程无真机联调。

> 注：当前主线为 **桌面端 + iOS（USB / LAN / Tailnet / 自建 Relay）**；Android 已在 `desktop/internal/driver/driver.go` 与 `desktop/internal/driver/android/doc.go` 保留平台无关抽象接口并列为「未来支持计划」。

---

## 2. LoopCtrl 精确技术契约（供直接核对）

### 2.1 Daemon Sidecar 启动命令与 Ready JSON

Sidecar 模式标准启动命令：

```sh
loopctrl-desktop daemon \
  --http 127.0.0.1:0 \
  --control-addr 127.0.0.1:0 \
  --mirror --mirror-addr 127.0.0.1:0 --mirror-embed \
  --approval-mode external \
  --events-url http://127.0.0.1:<port>/events \
  --events-token <bearer_token> \
  --policy payments_messages_deletions \
  --data-dir <account_loopctrl_dir> \
  --record \
  --print-ready
```

首行 `stdout` 输出单行 JSON（含随机回环端口与每启动随机令牌）：

```json
{
  "ready": true,
  "version": "0.2.0",
  "approval_mode": "external",
  "mcp_profile": "full",
  "history_enabled": true,
  "mcp_url": "http://127.0.0.1:50123/mcp",
  "mcp_token": "<mcp_bearer_token>",
  "control_url": "http://127.0.0.1:50124",
  "control_token": "<admin_bearer_token>",
  "mirror_view_url": "http://127.0.0.1:50125/#token=<view_token>",
  "mirror_control_url": "http://127.0.0.1:50125/#token=<control_token>"
}
```

> 传输与安全约束：`mcp_url`（Streamable HTTP）、`control_url`（Control REST API）与 `mirror_*_url` 均只监听 `127.0.0.1`，校验 `Host` 并拒绝携带浏览器 `Origin` 头的请求（`webmirror` 在开启 `--mirror-embed` 时专供受控本地 WebView/Electron 加载）。

### 2.2 MCP 工具清单（`full` 13 工具 vs `compact` 10 工具）

| 工具名 | Profile | 能力说明 | 关键参数 |
|---|---|---|---|
| `phone_devices` | full / compact | 列出已发现设备、传输链路（`usb`/`lan`/`tailnet`/`relay`/`fake`）与状态 | 无 |
| `phone_connect` | full / compact | 为任务申请单机独占租约，返回首屏 UI 树 | `device?`, `task`(必填), `apps?`, `read_only?` |
| `phone_release` | full / compact | 结束任务并释放手机租约、停止本任务录屏并落库 | `device?`, `outcome?`(`done`/`failed`/`partial`/`cancelled`), `summary?` |
| `phone_observe` | full / compact | 读取当前屏幕结构化元素树，可选带 JPEG 截图 | `device?`, `screenshot?` |
| `phone_tap` | full / compact | 按元素编号 `ref` 或点位 `(x, y)` 点击（坐标点击同样过策略检查） | `device?`, `ref?`, `x?`, `y?`, `long_press?`, `double_tap?`, `intent?`, `approval_id?` |
| `phone_type` | full / compact | 输入文本（禁填密码/OTP 输入框） | `device?`, `text`(必填), `ref?`, `clear?`, `submit?`, `intent?`, `approval_id?` |
| `phone_swipe` | full / compact | 方向滚动（`up`/`down`/`left`/`right`）或坐标滑动 | `device?`, `direction?`, `from_x/y?`, `to_x/y?`, `duration_ms?`, `intent?`, `approval_id?` |
| `phone_key` | full / compact | 触发按键（`home`/`back`/`enter`/`tab`/`delete`/`escape`/`volume_up`/`volume_down`/`power`） | `device?`, `key`(必填), `intent?`, `approval_id?` |
| `phone_launch` | full / compact | 按 App 名称或 Bundle ID 打开应用 | `device?`, `app`(必填), `intent?`, `approval_id?` |
| `phone_handoff` | full / compact | 遇到人工接管 / 需人解锁或登录时阻塞等待交还 | `device?`, `reason`(必填) |
| `phone_apps` | 仅 full | 列出设备会话可见范围内已安装 App | `device?`, `query?` |
| `phone_batch` | 仅 full | 一次往返执行多步无风险动作（`steps[]` 含 `method`/`params`/`expect`） | `device?`, `steps`(必填) |
| `phone_request_approval` | 仅 full | Agent 主动发起一条外部人类确认请求 | `device?`, `summary`(必填), `details?`, `approval_id?` |

### 2.3 动作返回状态机（Normalized `ActionResult.Status`）

MCP 返回文本首行即带状态词与关键字段（如 `approval_pending · iPhone 17 Pro · approval_id: ap_xxx · rule: payment`）：

- `settled`：执行成功并返回屏差（`Diff`）或完整元素树。
- `approval_pending`：等待人类审批，携带**一次性 `approval_id`**（绑定请求参数哈希与 60s TTL；批复后**携带原相同参数 + `approval_id` 重试调用**即可执行）。
- `approval_denied`：用户拒绝、超时过期或会话终止撤回。
- `blocked_by_policy`：被安全策略拒绝，附带 `rule`（`blocked_app` / `credentials` / `Read-only` / `scope_denied`）。
- `user_took_over` / `paused`：机主直接操作手机、打开手机端 `/remote`，或桌面操作员点击了 WebMirror / 控制面 `TakeOver`；首次返回 `user_took_over`，随后继续调用返回 `paused`，Agent 应立即调用 `phone_handoff` 等待交还。
- `stopped`：被人工在控制面点击 Stop / Stop all 强制终止。
- `stale`：审批等待期间前台 App 发生切换，Gateway 拒绝盲执行以防点错对象。
- `device_locked` / `device_needs_setup`：手机锁屏或尚未完成配对/挂载。

### 2.4 安全护栏（网关强执，不依赖 Agent 自律）

1. **`HardBlock`（即使 `--approval-mode external` 也绝对拦截）**：
   - 银行、数字钱包、密码管理器等敏感 App 默认归入 `blocked_app`，拒绝 `phone_launch` 与读取页面树；
   - `SecureTextField` / 密码 / 验证码输入框禁止 `phone_type`（`rule: credentials`）；
   - 屏文本中的 4–8 位验证码自动遮蔽为 `******`（`screen.MaskSensitiveText`）；
   - 敏感屏幕/屏蔽 App 期间不落盘前后截图、fMP4 录屏自动暂停并等待恢复后下一关键帧续录。
2. **三档风控预设（`--policy`）**：
   - `payments`：拦截支付、下单、转账等带金额或支付语义提交；
   - `payments_messages_deletions`：**外贸常用档**，额外拦截发消息（如 WhatsApp 发送）、发帖与删除操作；
   - `every_action`：除纯观察（`phone_observe` / `phone_apps` / `phone_devices`）与非关键动作外全部询问。

### 2.5 Control REST API（仅给宿主主进程用，不向 Agent 暴露）

需携带 `Authorization: Bearer <control_token>` 且拒绝浏览器 `Origin`：

- `GET /health`：健康检查（免鉴权 `{ "ok": true }`）
- `GET /api/v1/devices`：获取所有设备实时状态（`idle` / `working` / `needs_you` / `in_control` / `locked` / `needs_setup` / `offline`）
- `GET /api/v1/tasks`：查看当前活跃及近期归档任务
- `GET /api/v1/needs`：列出待审批项 `NeedView`（含规则、意图、目标文案与 JPEG 截图）
- `POST /api/v1/needs/{id}/decide`：提交审批决策 `{ "decision": "allow_once" | "allow_for_task" | "deny", "note": "..." }`
- `POST /api/v1/devices/{id}/takeover`：人工接管（暂停当前 Agent）
- `POST /api/v1/devices/{id}/handback`：交还控制权继续执行 `{ "note": "..." }`
- `POST /api/v1/devices/{id}/stop` & `POST /api/v1/stop-all`：单机/全局紧急停止
- `GET /api/v1/history`、`GET /api/v1/history/{taskID}`、`POST /api/v1/history/export`：读取 SQLite 历史任务明细并导出单文件 HTML/JSON 审计包
- `GET /api/v1/settings`、`POST /api/v1/settings`：查询与热更新 `policy_preset`、`global_read_only`、`recording_enabled`
- `POST /api/v1/endpoints`：动态添加直连手机端点（USB/LAN/Tailnet）
- `GET /api/v1/relay/devices`、`POST /api/v1/relay/enroll`：列出 Relay 设备与生成入网邀请码

### 2.6 Webhook 事件信封（已对齐 CY-Horizon `cmh-bridge.cjs`）

Gateway 向 `--events-url` 携带 `Authorization: Bearer <events_token>` 发送 JSON，格式直接兼容 `cmh-bridge.cjs` 第 206 行 `body.payload` 对象要求：

```json
{
  "kind": "approval.requested",
  "payload": {
    "type": "approval.requested",
    "device_id": "fake-iphone-17",
    "task_id": "task_xxx",
    "detail": "Pay $12.80",
    "data": { "id": "ap_xxx", "device_name": "iPhone 17 Pro (fake)", "rule": "payment", "summary": "Pay $12.80", "screenshot_jpeg": "..." },
    "at": "2026-11-28T22:00:00Z"
  }
}
```

全部事件 `type`/`kind`：`device.online`、`device.state_changed`、`device.takeover`、`device.handback`、`device.handoff_requested`、`device.stopped`、`approval.requested`、`approval.decided`、`task.started`、`task.ended`、`settings.changed`。

### 2.7 WebMirror（内嵌看屏与接管）

- 通过 `streamHub` 单流扇出（多端看屏/录屏时手机仅跑 1 路编码器），以约 11 KB 内嵌 WebCodecs 页面呈现；
- 内存中严格隔离只读 `viewToken` 与可触控 `controlToken`；
- 显式拒绝 `Tailscale-Funnel-Request`（返回 HTTP 403 防止公网裸奔）；
- 启用 `--mirror-embed` 时允许 Electron 载入；操作员点击/按键即触发 `TakeOver`；同时手机自带 `/remote` 若被人直接操作，Gateway 通过 `/stream` 的 `STATE.people` 识别后也会自动触发 `user_took_over`。

---

## 3. 三套候选接入方案对比

| 维度 | 方案 A（推荐）：Sidecar 一等托管 + `tools.cjs` 统一注册 | 方案 B：船坞 MCP 插件（`cmh-plugin.example.json`） | 方案 C：独立桌面端常驻 + HTTP MCP 远程连接 |
|---|---|---|---|
| **Agent 覆盖范围** | **全覆盖**（Becky、Clerk、DSH、Crew 通过 `tools.cjs` + `bridge-mcp.cjs` 共享） | 受限（船坞插件形态，无 CYH 原生 UI/审批联动） | 通过 MCP 客户端连入 |
| **审批体验** | **单次闭环**：Gateway 触发 `approval.requested` → `approvals.cjs`（「等你」区/老板 IM）→ 回写 Control API，不双重弹窗 | 船坞 `outbound: true` 会把 `phone_observe` 也抬升为 `external` 审批 | 审批停留在独立 MyGo 桌面端，与 CY-Horizon 割裂 |
| **内嵌看屏 & 接管** | Electron 独立 `WebContentsView` 加载 `mirror_control_url`（无 DOM 注入，合规） | 无内嵌看屏，需另开浏览器 | 在独立 LoopCtrl 桌面窗看屏 |
| **CY-Horizon 改动量** | 中等（拉起 Sidecar + `tools.cjs` 薄代理 + 事件源与卡片挂载） | **零改动**（导入清单即跑，适合 POC 试跑） | 极低 |
| **适用阶段** | **正式外贸自动化集成主力架构** | 前期免改代码快速体验 | 多机独立桌面托管 |

---

## 4. 请 CY-Horizon 开发 Agent 重点评估的 6 个关键问题

请你结合 CY-Horizon 仓库最新架构与红线约束，对下面 6 点给出明确落地建议：

### Q1：审批等待时序模型（45s 阻塞窗口 vs 立即返回 pending）
- **现状**：当前 `desktop/internal/approval/approval.go` 中 `WaitWindow` 默认 `45s`。在 `ModeExternal` 下执行 `loopctrl-sidecar.test.mjs` 时，`phone_tap` 阻塞等待 45s 无本地答复后才返回 `approval_pending`（而 `OnExternalRequest` 在进入等待瞬间就已将 `approval.requested` 发出）。
- **对比**：CY-Horizon `bridge-mcp.cjs` 的习惯是 MCP 调用先预检不落阻、立刻返回 `pending` + `approvalId`，再通过 `cmh__approval_status` / `onSettled` 续跑。
- **想问你**：
  1. 对接 CY-Horizon 时，LoopCtrl 是否应将 `--approval-mode external` 的默认 `WaitWindow` 改为 **`0s`（或新增 `--approval-wait 0s`）**，即发出 `approval.requested` 后**立刻向 MCP 调用方返回 `approval_pending` + `approval_id`**，避免卡住 CYH 工具调用或触发插件/tool `timeoutMs`？
  2. 当用户在 CY-Horizon「等你」区或老板微信批复后（`loopctrl-sidecar.cjs` 已自动调 `POST /api/v1/needs/{id}/decide` 放行单次票据），**CY-Horizon 侧打算如何恢复 Agent 任务**？（由 Agent 收到 `approval_pending` 后轮询/被唤醒再带 `approval_id` 重试原调用，还是由 CYH `tools.cjs` 代理层在 `onDecided` / `cmh__approval_status` 后替 Agent 自动重放一次？）

### Q2：`tools.cjs` 风险定级与 `untrusted` 来信安全防护
- `CY-Horizon/apps/desktop/electron/plugins.cjs` 明确说明：若声明 `outbound: true`，全插件工具（含 `phone_observe`）都会被抬升到 `external` 风险；而在 `tools.cjs` 直接注册时，`phone.devices` / `phone.observe` / `phone.apps` 适合定为 `read`。
- **关键决策点**：
  1. `phone.tap` / `phone.type` / `phone.swipe` / `phone.launch` 在 `tools.cjs` 中建议定为 `internal`（把**支付 / 外发 WhatsApp / 删除**的细粒度识别与 `approvals.open()` 委派给 LoopCtrl 策略触发），还是用 `tools.cjs` 的 `riskOf(args)` 在节点侧预先判断？
  2. 注意 `becky.cjs` 第 393 行逻辑：当对话来自外部 `untrusted` 来源（如 `mail` / `im`）时，Becky 会自动过滤掉 `risk === 'external'` 的工具（`run.untrusted ? tools.list().filter(t => t.risk !== 'external' ...) : ...`）。如果 `phone.*` 仅标为 `internal` 会不会让一封恶意外部来信（提示词注入）绕过过滤去点手机屏幕？是否需要在 `tools.cjs` / `becky.cjs` 对来自 `untrusted` 上下文的 `phone.*` 动作额外限制（或强制 `read_only: true` 甚至仅限信任/人工确认的任务才能开读写租约）？

### Q3：`cmh-bridge.cjs` 与 `event-hub.cjs` 事件源白名单扩展方式
- 目前 `cmh-bridge.cjs`（`EVENT_SOURCE_LIST`）、`event-hub.cjs`（`SOURCES` / `SOURCE_LABEL` / `DEFAULT_RULES`）以及 `tests/m2-events.test.mjs`（第 293、346 行）**写死并强断言**了 6 个事件源：`['dsh-hook', 'crew', 'mail', 'im', 'timer', 'order']`。
- **想问你**：正式接入 CY-Horizon 时，是在 CYH 侧新增第 7 个独立事件源 `'loopctrl'`（同步更新 `SOURCE_LABEL`、`DEFAULT_RULES` 如审批事件唤醒或进待办、状态类进日志，并更新 `m2-events.test.mjs`），还是由 CYH 主进程内部直接把 Sidecar 的 `onEvent` 接到 `eventHub.ingest(...)` 而无需多开 `'loopctrl'` HTTP Token？

### Q4：单机独占租约与 CY-Horizon 多 Agent 并发（Becky / Clerk / DSH / Crew）
- LoopCtrl 对每台手机同一时刻只允许 **1 个活跃任务租约**；并发第二路调用 `phone_connect` 会收到 `error: lease_held`（含当前持有者名称与任务名）。
- **想问你**：如果 Becky 同时派出一个跟进 WhatsApp 的 Clerk 和一个查社媒线索的 DSH 会话，CY-Horizon 侧倾向：
  - 按 `deviceId` 做一层调度/排队，还是直接让 `lease_held` 反馈给 Becky 由她协调或分配另一台在线手机？
  - 是否需要通过 LoopCtrl 的事件流（`task.started` / `task.ended` / `device.state_changed`）在 CYH 任务卡片上实时显示某台手机当前被哪个 Clerk/Crew 占用？

### Q5：Electron 看屏、接管与 PRD FR-U5 合规挂载位置
- CY-Horizon 红线之一是 **禁止往第三方网页注入 DOM（PRD FR-U5）**，`loopctrl-desktop` 的 `mirror_control_url` 正是为此设计的独立纯看屏/接管回环页（`--mirror-embed`）。
- **想问你**：
  1. 在 CY-Horizon 工作台 UI 上，你建议把手机画面作为右侧工作台面板的固定 Tab/卡片用 `WebContentsView` 加载，还是仅当有手机任务或用户点开设备时按需创建独立 `WebContentsView`？
  2. 桌面「接管（`TakeOver`） / 交还（`HandBack`） / 紧急停止（`Stop`）」以及待配对/锁屏提示条，由 React 外壳调 Control API 渲染，这样交互体验是否最一致？

### Q6：跨平台二进制随包分发与 CYH 多账号切换生命周期
- LoopCtrl 已验证支持 `darwin/arm64`、`linux/amd64`、`windows/amd64`（纯 Go，无 runtime 依赖；仅当宿主机额外放有 FFmpeg 时桌面端可硬件/软件解码，WebMirror 本身走浏览器 WebCodecs 零外部依赖）。
- **想问你**：
  1. CY-Horizon 打包时计划将 `loopctrl-desktop(.exe)` 放在打包资源的哪个路径下（对齐 `platforms/common/`），由谁触发首启/按需拉起（应用全局单例，还是跟随当前登录账号生命周期）？
  2. 当用户在 CY-Horizon 切换账号时（`dataroot.cjs` 切换 `accounts/<id>/`、`approvals.dispose()` 清空当前账号所有挂起审批），Sidecar 应执行 **先 `stopAll()` + `stop()` 再以新账号目录 `--data-dir` 重启**，避免 A 账号手机任务串到 B 账号历史库中，这样实现是否符合你们多账号隔离规范？

---

## 5. 附录：可直接放入 CY-Horizon 船坞或 `skill-sync.cjs` 的手机操作技能规范（SOP）

> 以下内容可直接作为 `kind: 'skill'` 或 `SKILL.md` 注入 Becky / Clerk / DSH / Crew 上下文：

```markdown
---
name: loopctrl-phone
description: 安全操控已连接的真实 iOS 手机（WhatsApp、社媒、商城与外贸跟进），内置支付/外发审批护栏与防误触保护。
---

# 手机自动化操作规范

1. **查看与租用设备**：不确定设备状态时先调用 `phone_devices`；开始任务前必须调用 `phone_connect`（说明一句话 `task`，必要时限定 `apps` 或 `read_only: true`）。
2. **读屏与精准点击**：每次跳转页面后优先看返回的元素树，尽量使用元素编号 `ref`（如 `phone_tap(ref=3)`）而非盲猜像素坐标。需要回到或打开特定 App 时优先使用 `phone_launch`。
3. **严格遵守审批返回（`approval_pending`）**：
   - 当工具返回 `approval_pending` 并给出 `approval_id` 时，说明动作涉及付款、发送外部消息或删除，已推送用户/老板确认；
   - **严禁换参数绕过或连续重复盲点**。等待确认通过后，携带同一个 `approval_id` 重试原完全一致的参数即可落地执行；若返回 `approval_denied` 或 `stale`，立即停止该路径并按用户批注调整或向用户汇报。
4. **遇人工接管立即让权（`user_took_over` / `paused`）**：
   - 若工具返回 `user_took_over`、`paused`、`device_locked` 或需要人手工处理敏感页/银行 App（`blocked_by_policy`），立即调用 `phone_handoff(reason=...)` 挂起等待人工完成后再观察恢复。
5. **任务收尾**：任务结束或失败退出前，务必调用 `phone_release(outcome=..., summary=...)` 释放手机租约。
```

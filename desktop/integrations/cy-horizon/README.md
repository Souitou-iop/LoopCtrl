# CY-Horizon 接入指南（Sidecar + 精简船坞 MCP）

本目录提供将 `loopctrl-desktop` 接入 **CY-Horizon**（Electron + React + Becky 总调度 + 船坞插件）的适配器、契约定义与联调测试：

- [`loopctrl-sidecar.cjs`](loopctrl-sidecar.cjs)：开箱即用的 Node/Electron Sidecar 监督器，完成 `loopctrl-desktop daemon --print-ready` 拉起、事件回流（自动封装 `{ kind, payload }` 兼容 `cmh-bridge.cjs`）、`approval.requested` 与 `approvals.cjs` 双向审批闭环，以及 WebMirror URL 暴露；
- [`loopctrl-sidecar.test.mjs`](loopctrl-sidecar.test.mjs)：基于 `node:test` 的跨仓契约联调测试，使用真实编译产物 `bin/loopctrl-desktop --fake` 对接 CY-Horizon 仓库中的真实 `cmh-bridge.cjs` 与 `approvals.cjs`；
- [`sidecar-contract.json`](sidecar-contract.json) / [`cmh-plugin.example.json`](cmh-plugin.example.json)：Sidecar 启动契约与 10 工具精简船坞清单。

## 为什么推荐 Sidecar 托管为主、船坞 MCP 为辅

审校 `CY-Horizon/apps/desktop/electron/plugins.cjs` 后，发现船坞 `kind: "mcp"` 插件存在两项硬性校验：
1. 每个插件最多声明 **12 个工具**；
2. 只要清单包含 `permissions.outbound: true`，`effectiveRisk` 会把插件内**所有工具**（包括纯读屏 `phone_observe`）强行抬升至 `external` 风险等级，导致每次读屏都弹出确认。

## 路径 A：CY-Horizon Sidecar 一等托管（推荐用于外贸生产环境）

```js
const { createLoopCtrlSidecar } = require('/path/to/LoopCtrl/desktop/integrations/cy-horizon/loopctrl-sidecar.cjs')

const sidecar = createLoopCtrlSidecar({
  binary: '/path/to/loopctrl-desktop',
  policy: 'payments_messages_deletions',
  dataDir: path.join(userData, 'loopctrl'),
  record: true,
  cmhBridgeUrl: cmhBridge.url(),
  cmhBridgeEventToken: cmhBridge.keyFor('loopctrl'), // 需在 CYH cmh-bridge.cjs 放行 'loopctrl'，测试时亦可使用已有事件源 token
  approvals,
})

const ready = await sidecar.start()
// 在 Electron WebContentsView 加载 sidecar.getMirrorUrls().controlUrl（无 DOM 注入，符合 PRD FR-U5）
```

1. **单次审批闭环**：Gateway 负责银行 App / 密码框硬拦截；发送 WhatsApp / 付款等业务动作触发 `approval.requested` 事件，由 `loopctrl-sidecar.cjs` 打开 `approvals.open(...)`；用户在 CY-Horizon 审批通过或拒绝后，监听 `approvals.onDecided` 自动回调 `POST /api/v1/needs/{id}/decide`。
2. **Webhook 信封兼容**：Gateway `internal/gateway/events.go` 统一按 `{ "kind": ev.Type, "payload": ev }` 发送事件，直接满足 `CY-Horizon/apps/desktop/electron/cmh-bridge.cjs` 第 206 行对 `body.payload` 对象的校验。
3. **CY-Horizon 主仓极小改动**（接入正式版本时在 CYH 仓执行）：在 `cmh-bridge.cjs` 的 `EVENT_SOURCE_LIST` 增加 `'loopctrl'` 并在工作台 UI 挂载 `WebContentsView` 展示 `mirror_control_url`。

## 路径 B：精简船坞 MCP 清单（10 工具，免改 CY-Horizon 主进程快速体验）

直接使用 [`cmh-plugin.example.json`](cmh-plugin.example.json)（10 个工具、全标量参数、`stdio` 传输，通过 `loopctrl-desktop mcp --profile compact` 运行）。

## 运行联调契约测试

```sh
cd /Volumes/SanDisk/Projects/LoopCtrl/desktop
make test-cyh
```

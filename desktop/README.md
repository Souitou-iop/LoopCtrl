# LoopCtrl Desktop (`loopctrl-desktop`)

统一纯 Go 引擎（`CGO_ENABLED=0`，支持 macOS / Windows / Linux 交叉编译），同时承接：
1. **独立跨平台 MyGo 原生桌面端**（交互与布局对齐 Pinky：左侧设备栏、多机网格、实时/快照混合画面与触控接管、右侧「Needs you / Tasks」、不抢焦点浮窗审批卡、Activity 历史与 HTML/JSON 导出、Add Phone 配对与 Relay QR、Settings 安全策略与一键配置 Claude Code / Codex / Cursor / Gemini CLI）；
2. **CY-Horizon 外贸自动化接入**（`daemon` Sidecar 模式 + `--approval-mode external` + `{ kind, payload }` webhook 事件 + 独立 Control API + 回环 WebMirror）。

完整架构见 [`../docs/desktop-architecture.md`](../docs/desktop-architecture.md)。

## 快速使用

```sh
# 1. 启动独立 MyGo 桌面客户端（无参数默认启动 GUI；--fake 可无真机体验）
go run ./cmd/loopctrl-desktop --fake

# 2. 启动独立桌面端并连入局域网 / Tailnet / Relay 真实 iPhone
go run ./cmd/loopctrl-desktop \
  --device http://192.168.1.50:8300 \
  --mirror \
  --record

# 3. 后台守护进程（供 CY-Horizon Sidecar 或 Headless 部署托管）
go run ./cmd/loopctrl-desktop daemon \
  --fake \
  --mirror --mirror-embed \
  --approval-mode external \
  --data-dir ~/.loopctrl/desktop --record \
  --print-ready

# 4. 作为 stdio MCP 服务运行（供 Claude Code / Codex / CY-Horizon 船坞直接调用）
go run ./cmd/loopctrl-desktop mcp --fake
```

### 快捷键
- **紧急全部停止（Stop all）**：macOS 默认 `Option+Command+.`（Windows / Linux 默认 `Ctrl+Alt+.`），可用 `--shortcut "-"` 禁用。

## 验证命令

```sh
make vet       # CGO_ENABLED=0 静态检查
make test      # 全部纯 Go 单元测试与竞态检查（含 headless MyGo UI、SQLite 历史、fMP4 录屏）
make test-cyh  # 编译真实二进制并运行 CY-Horizon cmh-bridge + approvals 端到端契约测试
make cross     # 交叉编译 macOS(arm64) / Linux(amd64) / Windows(amd64) 纯 Go 二进制
```

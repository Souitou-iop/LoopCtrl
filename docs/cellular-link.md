# 蜂窝数据下的 CoreDevice 通道

日期：2026-11-10

## 现象

只有蜂窝数据（没有 Wi-Fi）时，新拨 `10.7.0.1:49152` 会被拒绝（`errno 61`），
CoreDevice 通道起不来；已经建立的会话在蜂窝重新打开后大多能继续用。
（2026-11-08 实测，见交接文档；同栈的 WrapPin 记录了同一现象和同一解法。）

## 可行顺序

1. **开启回环 VPN**（LocalDevVPN / Shadowrocket）。必须最先做：Shadowrocket 在没有
   任何网络时启动不了代理。
2. **关闭蜂窝数据**。
3. **建立通道**：这时回环应答，拨号成功。
4. **重新打开蜂窝数据**。会话保留。

之后不要再动蜂窝开关：有过一次在重开瞬间 utun 重建、会话断掉的记录。会话一旦
断了，就要从第 2 步再来一次。

## App 里怎么做

- **首页 › 控制引擎**：通道被蜂窝挡住时这一行变橙色「蜂窝受限」，点进去就是引导。
  平时在 控制引擎 › 蜂窝直连（只有蜂窝网络时才显示）。
- **引导自己往前走**：它监听网络变化，蜂窝一关就拨号（服务没启动会先启动），
  连上后等蜂窝回来。人只需要拨两次开关。
- **一键**：`Connect CoreDevice Link` 是 LoopCtrl 提供的快捷指令动作（第 3 步）。
  建一个名为 `LoopCtrl Cellular` 的快捷指令，四个动作：

  1. Shadowrocket › 开启（或「设定 VPN」› 打开）
  2. 设定蜂窝数据 › 关闭
  3. LoopCtrl › Connect CoreDevice Link
  4. 设定蜂窝数据 › 打开

  引导页的「运行快捷指令」按名字运行它。放到主屏幕、操作按钮，或者快捷指令的
  「自动化」（例如断开 Wi-Fi 时）里，就不用进 App。
- **RPC**：`coredevice{action:"status"|"connect"}`。`connect` 忽略失败冷却立刻拨号；
  状态里的 `cellular_blocked` 表示上次拨号是被蜂窝挡的，`cellular_only` 表示当前
  只有蜂窝（会话断了没法直接重拨）。

## 蜂窝下的视图树

**只有蜂窝（没有 Wi-Fi）时，CoreDevice 引擎读不到视图树**：到 `remoteAXService` 的连接
超时失败（3 秒），而输入和画面流照常工作；在 Wi-Fi 上树是通的（实测；日志里
`Network changed (wifi)` 之后恢复）。原因未查明，与上面的入站限制是否同源也**未证实**。

受影响的方法：`page_source`、`find_element`、`read_value`、`collect`、
`scroll_to_element`、`ax:` 开头的 ref（`tap{ref}`），以及 /remote 页的元素轮廓和视图树面板。
`tap{x,y}`、`swipe`、`type`、`screenshot`、`screen_text`（OCR）不受影响。

怎么表现：

- 蜂窝-only 且上次 AX 连接失败时，这些方法立刻返回 `CoreDevice AX unavailable: …`，
  不再每次等 3 秒。网络一变就重试；网络不变也每分钟重试一次，所以回到 Wi-Fi 后自己恢复。
- `device_info.coredevice` 与 `coredevice` RPC 带 `ax_state`、`ax_failure`（最后一次真实
  失败）、`ax_walk_ok`（最近一次遍历是否成功）、`tree_available`；能力表里 `coredevice_tree`
  标签和 `actions.page_source` 等随之变化，`action_reasons` 写明原因。客户端先看这些，别靠调用试。
- `tree_available:false` 只在上面那种“拒绝重试”期间出现；其他链路上连接超时后下一次调用会再拨，
  这时 `ax_state` 是 `retrying`（带着 `ax_failure`），`tree_available` 仍是 true，两者不矛盾。
- /remote 页在 `tree_available:false` 时隐藏「元素轮廓」和视图树入口。

App 不能自己开关蜂窝数据：iOS 没有公开接口，私有接口需要运营商级 entitlement。
所以"应用内一键"只能借快捷指令，它有系统给的「设定蜂窝数据」动作。

## 有没有更好的办法

**结论：目前没有能绕开这两次开关的办法；快捷指令是把它压成一次点击的最短路径。**

为什么会被拒（**未证实**的推断）：回环 VPN 的 utun 会把当前主网卡记为它的底层接口。
主网卡是蜂窝时，内核把这条 utun 也算作蜂窝/计费接口，而 `remotepairingd` /
`lockdownd` 的监听不接受来自蜂窝的入站连接。关掉蜂窝后 utun 没有蜂窝底层，监听
就应答了。这能解释三件事：只在纯蜂窝下失败、Wi-Fi 下正常、已建立的连接不受影响。

为了能验证它，现在每次隧道探测失败/成功都会在日志里记下当时的网络
（`tunnel probe failed on [pdp_ip0/cellular utun4/other] expensive`）。下次在蜂窝下
复现时看 `logs{text:"tunnel"}`：如果失败时总带 `expensive`、成功时没有，推断成立。

看过但走不通的路：

| 想法 | 结果 |
| --- | --- |
| 不用 VPN，直连 `127.0.0.1:49152` | 实测：TCP 能连上，但不回 RPPairing 握手（`no RPPairing reply`）。本机回环不被当作配对对端 |
| 换 lockdown 62078 → CoreDeviceProxy | 同样经回环 VPN 进来，StikDebug 文档里是同样的 Wi-Fi/飞行模式要求；另需 USB 配对记录 |
| 让 VPN 的 utun 不挂在蜂窝上 | 底层接口由系统决定，VPN App 控制不了 |
| App 自己切蜂窝 | 无公开接口 |

值得做但这次没做（都需要在蜂窝下实测，不能盲改）：

- **会话保活**：通道空闲时目前只关显示门，隧道本身没有心跳；蜂窝下隧道断了代价
  很高，应该确认空闲多久会断，并加保活。
- **分层重连**：现在任何一次 HID 事件失败都会拆掉整条隧道再冷却 60 秒。蜂窝下应
  先在原隧道上重建 HID/显示门，隧道确实死了才整条重拨。
- **远程自愈**：手机无人值守时会话断了。兼容（XCTest）引擎还有输入，可以远程
  点开那个快捷指令把四步走完；无遮罩引擎此时没有输入通道，需要一个从后台触发
  快捷指令的办法，目前没有。

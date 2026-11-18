# Web 控制器的设备外壳

## 目标

`/remote` 的屏幕外面显示与当前 iPhone 一致的机身，机身边框上是这台机型自己的实体键：
音量 ±、电源键、Action Button（有的机型）、SE 的 Home 键。位置、长度和按键图都取自
Device Hub 的 chrome。右侧功能区（rail）的同名按钮照旧保留，窄屏和触屏上它们更好点。

## 调研来源

- Apple iPhone 17 技术规格：71.5 × 149.6 mm，6.3" 2622 × 1206，460 ppi。
- Apple Accessory Design Guidelines 的 iPhone 尺寸图：用于确认屏幕有效区、
  按钮高度和机身圆角。尺寸图里 iPhone 17 的侧键底边分别为 Action 34.08 mm、
  Volume Up 48.23 mm、Volume Down 62.43 mm，Side 键从 55.32 mm 开始、长 17.70 mm。
- Xcode Device Hub 的 chrome 资源（本机 Xcode 27.2）：
  - `/Library/Developer/DeviceKit/chrome_map.plist`
  - `/Library/Developer/DeviceKit/Chrome/<id>.devicechrome/Contents/Resources/chrome.json`
  - 同一目录下的 `PhoneComposite.pdf`、`Phone TL/TR/BL/BR.pdf`、`Screen.pdf`

`chrome.json` 给出 composite 尺寸、9-slice 边宽、圆角、按钮 anchor/offset 和按钮
图尺寸。`PhoneComposite.pdf` 是 Device Hub 实际使用的整机正面图，因此比按毫米图
重画更接近 Device Hub 的显示效果。

### 机型到 chrome id

`chrome_map.plist` 的当前映射（节选）：

| 机型 | chrome id |
| --- | --- |
| iPhone 17 / 17 Pro / 16 Pro | phone11 |
| iPhone 17 Pro Max / Air / 16 Pro Max | phone12 |
| iPhone 16 / 15 Pro | phone9 |
| iPhone 16 Plus / 15 Pro Max | phone10 |
| iPhone 15 / 14 Pro | phone7 |
| iPhone 15 Plus / 14 Pro Max | phone8 |
| iPhone 16e / 17e | phone13 |
| iPhone 14 / 13 / 12 6.1" | phone4 |
| iPhone 14 Plus / 13 Pro Max / 12 Pro Max | phone5 |
| iPhone 13 mini / 12 mini | phone3 |
| iPhone 11 / XR | phone6 |
| iPhone 11 Pro / XS / XS Max | phone2 |
| iPhone SE 2/3 | phone |

## 实现

- `Scripts/build-device-chrome.sh` 从本机 Xcode 读取 `PhoneComposite.pdf`，用
  PDFKit 渲染成 4× PNG，并额外生成旋转 90° 的横屏版本。
- 生成的 PNG 放在 `LoopCtrlApp/Resources/DeviceChrome/`，该目录在 `.gitignore`
  中，只保留 `.gitkeep`；Apple 的原始 PDF/PNG 不进入仓库。
- 工程把该目录作为 folder reference 打进 App；`GET /remote/chrome/<id>-body.png`
  由 `JSONRPCServer` 从 App bundle 返回（只有竖屏图，横屏由页面整机旋转得到）。
- `RemoteHTML` 用 `device_info.device.model_identifier` 选择 chrome profile，
  设置机身比例、屏幕内缩、圆角和 `--u`（一个 chrome point 对应的 CSS 像素）。
  机身背景用 `PhoneComposite` PNG；图片不可用时退回 CSS 机身。
- **物理设备模型**（与 Device Hub、真机一致）：屏幕永远是竖屏的显示 framebuffer（原生推流
  1216×2656，横屏 App 的画面在里面是躺着的），页面按**设备朝向**把整台设备（机身、实体键、屏幕、
  AI 外圈）用 CSS transform 转过去：`landscapeRight` = +90°，`landscapeLeft` = -90°，
  `portraitUpsideDown` = 180°。横屏 App 因此是正的，首页（iPhone 上不转）像横着拿的真机一样是
  躺着的。设备始终按竖屏排版，舞台按转后的外框适配（`.device[data-turned]` 交换宽高约束）。
  指针经 `screenSpace()` 按最终角度逆转回屏幕本地坐标，所以点击、拖动、滚轮都落在固定的竖屏
  显示坐标上；页面给手机发 `space:"display"`（能力 `input_space`），不依赖手机在转动中的换算。
- 画面来源分两类：设备原生流（HEVC 与 H.264 转码都来自竖屏 framebuffer）直接画；截图、广播、
  XCTest 引擎给的是 App 视角的画面（横屏 App 是横的），页面把它按设备所在一侧转回去
  （`.fit.sideways`）。判断依据是画面形状，原生流永远是竖的。
- 设备朝向来自手机：CoreDevice 方向服务每步的回复（`currentDeviceOrientation`），经流状态
  `device_orientation`、`rotate` 回复、`device_info.device_orientation` 推给页面。方向服务没有
  查询接口，只有会话里第一次 `rotate` 之后才知道；别人（Device Hub、手）转的设备看不到，下一次
  `rotate` 才会纠正。App 界面的朝向（`orientation`，agent 的坐标空间）由截图形状判断。
- 整机转动：布局先切到新姿态，再用 transform 从旧姿态转到位，约 0.46 秒（`turnDevice`），转动期间
  `.device.turning` 不接收点击。
- 设置里的 `Device frame` 可以关闭外壳（连同按键），只保留屏幕和功能区。

### 外壳按键

- 位置表 `CHROME_BUTTONS` 写在页面里：每个 chrome 的 `[名称, 边(l/r/b), 偏移, 长度]`，
  单位是 chrome point，数值来自 `chrome.json` 的 `inputs[].offsets.normal.y` 和按键 PDF
  的高度。13 个手机 chrome 全部有表；没有 composite 的机型（CSS 机身）也照样画按键。
- 按键图由 `Scripts/render-device-chrome.swift` 一并渲染：`<id>-<input>.png` 和
  `<id>-<input>-down.png`（如 `phone11-power.png`）。图不在时用 CSS 画的键帽。
- 按键层 `.hw` 始终用竖屏坐标，随整台设备一起转（`landscapeLeft` = 机身顶部朝左，
  -90°），所以每个键只定位一次。Device Hub 把键帽压在机身后面；页面里做不到（机身是
  `.device` 自己的背景），改成在机身边缘裁切：静止露出 4pt，悬停 6.5pt，按下 1.5pt。
  点击热区向外至少 12px、向内盖住 6pt 边框。
- **按下即按下**：引擎有 `button_phases` 能力（CoreDevice）时，指针按下发
  `button{button, phase:"down"}`，抬起发 `phase:"up"`，按多久由人决定——音量长按连续
  变化、电源键长按唤起 Siri、电源 + 音量出关机滑块，两个键可以同时按住。没发出的
  `up`（页面关了、网络断了）由设备兜底：单键 6 秒、电源 + 音量 2.5 秒自动松开，后者
  刻意短于 SOS 紧急呼叫倒计时。
- 没有 `button_phases`（XCTest 引擎、旧版本）时退回整次按压：电源键和 Action Button
  在松手时按测得的时长发 `power` / `action_button`，音量键按住时每 220ms 发一次 `volume`。
- 静音拨片（iPhone 15 及更早的非 Pro 机型）见下文“静音开关与亮度键”。
- 录制：按下/抬起记成一条 `button{phase:"press", duration}`，回放不依赖指针时序。

## 静音开关与亮度键

**未在真机验证**：没有人有带静音拨片的 iPhone，下面的行为只在页面预览里确认了调用序列。

- RPC `button` 新增 `button:"mute"`（别名 `ring_silent`），HID 用页 0x0B / 用法 0x2E
  （Device Hub chrome 里拨片的 input 类型是 `switch`，Action Button 是 0x2D 的 `button`）。
  `phase:"down"` = 切到静音，`"up"` = 切到响铃，各只发一个事件，不登记为“按住”，
  所以设备端 6 秒兜底不会松开它；`"press"` = 短促 down+up。任何机型都允许发送
  （方便在 Action Button 机型上试探），但 `actions.mute` 在有 Action Button 的机型上为
  false，`ring_switch` 标签和 `device.has_ring_switch` 只在没有 Action Button 时出现。
- XCTest 引擎经 `DeviceKeys.sendPage` 只能发整次按压，所以只支持 `press`，`down`/`up`
  返回 -32601。
- iOS 如何解释这个合成事件**未知**，有两种可能：电平触发（down = 静音、up = 响铃，像
  真拨片的触点）；或每次按压切换一次。页面读不到手机当前的静音状态（`device_info` 里
  没有），所以记住上一次发出的状态：第一次点击发 `down`，之后 `up`/`down` 交替，并在
  按钮上（`on` 类、实心铃铛、机身拨片露出橙色标记）和提示条里显示。没有 `button_phases`
  时只发 `press`，不记状态。
- 页面：有 `ring_switch` 标签（或旧版本里 `device.has_action_button === false`）时，
  轨道里的“操作按钮”（id `action`，沿用原位，已保存的排序不受影响）换成“静音开关”；
  机身上画出的拨片可点，点击与轨道项共用同一个切换，不走按住/松开逻辑。
  录制记成 `button{button:"mute", phase:"down"|"up"}`，回放得到同样的终态。
- 真机测试办法（有静音拨片的 iPhone 时）：拨到响铃，发 `button{button:"mute", phase:"down"}`
  看是否进入静音（会有静音横幅），再发 `up` 看是否恢复；若 `down` 后再发 `up` 无变化而
  连续 `press` 会来回切换，则是切换语义，页面需改为只发 `press`。

亮度键：`button` 的 `brightness_up` / `brightness_down` 发 Consumer 页 0x0C 的 0x6F / 0x70
（外接键盘的亮度键），CoreDevice 上 press/down/up 都可用，XCTest 只有 press；能力标签
`brightness_keys`，`actions.brightness`。轨道里新增“亮度-/亮度+”，默认在“更多”里，
没有该标签的旧版本里隐藏。iOS 是否接受 Indigo HID 路径的这两个键**未验证**。

## 验证

- 静态 WKWebView：iPhone 17 竖屏和横屏各渲染一次，确认屏幕内缩、圆角和机身比例。
- 真机 `/remote`：`#device` 的 class 为 `device chrome`，`data-chrome-asset` 为
  `phone11`，背景为
  `http://192.168.31.31:8300/remote/chrome/phone11-body.png`；机身 388.9 × 810，
  与 436 × 908 的 chrome 比例一致。
- `GET /remote/chrome/phone11-body.png` 返回 `200 image/png`，1744 × 3632。
- 功能区仍显示 Home、多任务、键盘、音量 ±、电源键、操作按钮、通知中心、控制中心、
  旋转、打开 App、剪贴板、系统截图和元素轮廓。

## 限制

- Device Hub chrome 是 Xcode 的私有资源，不是稳定 API；本仓库只保存生成脚本，
  不保存 Apple 的资源。换 Xcode 版本后需要重新生成并复核。
- 相机控制键没有画：Device Hub 的 chrome 里没有这个输入，也没有已知的 HID usage。
- 会话里还没 `rotate` 过时，设备朝向未知：横屏画面按 `landscapeRight` 一侧摆（有 `.fit.sideways`
  的来源）；原生流的设备朝向要等第一次 `rotate`，期间页面把设备画成竖屏。
- 真机实测（iPhone 17，2026-11-11，页面经本地代理接真机）：原生流在横屏下仍是竖屏 framebuffer，
  横屏 App 的画面在里面逆时针躺着；`landscapeRight` = 灵动岛在右，`landscapeLeft` = 在左；HID 数字
  化仪固定在竖屏显示坐标。方向服务的步进：左步 竖→landscapeLeft→倒置→landscapeRight→竖，右步反过来；
  首页上两个横屏方向之间的步进不走这个环（倒置按竖屏起算），`rotate` 因此按每步回复校正方向，
  最多 6 步。
- 一个手机上的 `rotate` 回复里 `rotated` 指设备到了，`interface_turned` 才是 App 跟着转了。

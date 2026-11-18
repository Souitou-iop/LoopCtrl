# AI 外圈 EdgeLight：最终实现与交接（2026-11-10）

> 面向接手这个改动的 Claude。范围只包括远程控制页的 AI 外圈（`#ai-glow` / `glowFx`），不涉及 CoreDevice、中继和手机端 handler。
> 代码**未提交**；工作树里还有大量本次之前就存在的改动，不要整树提交。

## 1. 结论

外圈已经从“宽而实的彩色光带”改成“贴边细亮线 + 很浅的内晕”：

- 采用 `aaaa-zhen/glsl-playground` 的 Siri EdgeLight 默认合成方式：两个 lobe、`v *= 0.8`、`alpha = contrast * v`、预乘 `color * gain * edgeGain * v * alpha`。
- 参数按浅色控制页做了两处适配：`tail` 从上游默认 `12` 提到 `36`，`edgeGain` 从上游默认 `2.0` 收到 `1.7`；`pulse` 收到 `0.12`。
- 11 个光斑不是等半径公转，而是“固定伪随机位置 + 小椭圆运动”，否则整圈会退化成一片粉色。
- 用户已经确认“这个效果就定下来”，后续不要再默认往回调宽/调亮。

## 2. 文件与范围

| 文件 | 本轮改动 |
|---|---|
| `LoopCtrlKit/RemoteHTML.swift` | `GLOW_FX` 参数块和 fragment shader 的合成公式；CSS 回退环未改 |
| `HANDOFF-2026-11-10.md` | 参数表、截图路径、当前状态同步 |
| `docs/ai-glow-edgelight-2026-11-10.md` | 本文档 |

关键位置（行号会随其他改动漂移，用符号名定位）：

- `GLOW_FX`：`LoopCtrlKit/RemoteHTML.swift:2390` 附近
- fragment shader 的 `main()`：`GLOW_FX` 下方约 40 行
- 触发入口：`aiPhase()`、`aiActive()`、`pulseGlow()`，都在同一文件
- 上游参考：`aaaa-zhen/glsl-playground` 的 `siri-edge-light.html`；`NOTICE.md` 已有署名条目

## 3. 最终参数

```js
const GLOW_FX = {
  fps: 30,
  res: 0.5,
  cap: 400,
  core: 60,
  coreWidth: 0.05,
  tail: 36,
  noiseScale: 1.7,
  noiseSpeed: 0.3,
  drift: 0.12,
  contrast: 1.0,
  lightSpeed: 0.2,
  saturation: 1.1,
  gain: 0.7625,
  edgeGain: 1.7,
  pulse: 0.12,
  pulseMs: 600
};
```

参数含义：

| 参数 | 值 | 说明 |
|---|---|---|
| `fps` / `res` / `cap` | 30 / 0.5 / 400 | 30fps 上限，半分辨率，长边最多 400px |
| `core` / `coreWidth` | 60 / 0.05 | 贴边亮核的锐度和宽度，采用上游默认 |
| `tail` | 36 | 向内衰减；上游默认 12 是给暗色壁纸 + Screen 混合用的，浅色页需要更短的尾巴 |
| `noiseScale` / `noiseSpeed` / `drift` | 1.7 / 0.3 / 0.12 | 程序化噪声的尺度、演化、沿边滑动 |
| `contrast` | 1.0 | 上游默认 |
| `lightSpeed` | 0.2 | 光斑绕固定点的小椭圆速度 |
| `saturation` / `gain` | 1.1 / 0.7625 | 上游默认调色 |
| `edgeGain` | 1.7 | 上游默认 2.0；这里再收 15%，是用户“再削弱一点点”后的值 |
| `pulse` / `pulseMs` | 0.12 / 600 | 动作峰值的额外亮度，已经很轻 |

## 4. 最终合成公式

核心不是“把颜色画到边上”，而是按上游 EdgeLight 的两瓣 mask + 预乘输出：

```glsl
float dist = max(0.0, -sdRoundRect(p, 0.5 * uRes, uRadius)) / unit;

vec3 q = vec3(p / unit * N_SCALE + vec2(0.7, -1.1) * uTime * DRIFT * N_SCALE, uTime * N_SPEED);
float n = 0.62 * vnoise(q) + 0.38 * vnoise(q * 2.13 + 7.3);
n = clamp((n - 0.5) * CONTRAST + 0.5, 0.0, 1.0);

float a = n;
float lobe1 = clamp(pow(max(1e-4, 4.0 - 2.0 * a), -CORE * (dist - CORE_W * a)), 0.0, 1.0);
float lobe2 = exp2(-TAIL * dist) - 0.06 * max(0.0, 1.0 - 4.0 * dist);
float mask = (n + 0.7) * softClamp(lobe1 * 0.8) + 2.0 * n * softClamp(lobe2);

float flameBoost = 1.0 + PULSE * uBoost;
float v = clamp(mask, 0.0, 1.0) * flameBoost * 0.8;
float alpha = clamp(CONTRAST * v, 0.0, 1.0);
float gain = min(1.1, n * n * 1.7 * flameBoost + 0.6);

gl_FragColor = vec4(col * gain * EDGE_GAIN * v * alpha, alpha);
```

要点：

- `v` 先乘 `0.8`，`alpha = v`，颜色再乘一次 `v`，所以内晕按 `v²` 衰减；这是它不再“糊一片”的根本原因。
- `EDGE_GAIN` 只放大亮边，不改变 mask 形状；它让贴边线保持亮度，同时不把内晕拉宽。
- 输出是预乘 alpha；不要改成 `vec4(col, alpha)` 这种直通写法，否则浏览器合成会变。
- `uBoost` 只通过 `flameBoost` 影响亮度和 `v`，不再像旧版那样缩小 `dist` 归一化把光带整体撑宽。

## 5. 光斑场

```glsl
float yx = uRes.y / uRes.x;
vec2 h = vec2(0.75 / yx, 0.75);
vec2 c = (frag / uRes - 0.5) * vec2(1.5 / yx, 1.5);
vec3 acc = CB;
for (int i = 0; i < 11; i++) {
  float fi = float(i);
  float ang = fi * 0.571199 + uTime * L_SPEED * 0.63 + 0.6 * sin(uTime * 0.37 + fi * 1.7);
  vec2 base = vec2(
    fract(sin(fi * 12.9898 + 4.1) * 43758.5453),
    fract(sin(fi * 78.233 + 1.7) * 43758.5453)
  ) * 2.0 - 1.0;
  vec2 pos = h * (0.7 * base + 0.25 * vec2(cos(ang), sin(ang)));
  float t = clamp(1.0 - distance(pos, c), 0.0, 1.0);
  acc = mix(acc, spot(i), t * t * (3.0 - 2.0 * t));
}
float luma = dot(acc, vec3(0.2126, 0.7152, 0.0722));
vec3 col = clamp(mix(vec3(luma), acc, SAT) * GAIN, 0.0, 1.0);
```

`base` 是每个光斑的固定伪随机位置，`0.25 * orbit` 只是小幅漂移。不要改回 `0.92 * h * vec2(cos(ang), sin(ang))` 这种等半径公转：11 个点会均匀铺在同一个椭圆上，颜色场会变成一整片粉色，失去上游默认的黄/橙/蓝/紫分区。

## 6. 旧版为什么“喧宾夺主”

旧版（本轮之前）的关键问题不是颜色，而是合成：

```js
floor: 0.55,
alpha: 0.97,
coreWidth: 0.1,
tail: 9,
saturation: 1.45,
deep: 0.6,
white: 0.07
```

以及 shader 里的：

```glsl
float flame = (n + 0.7) * softClamp(lobe1 * 0.8) + 2.0 * n * softClamp(lobe2);
float steady = softClamp(lobe1 * 0.8) + 0.8 * softClamp(exp2(-TAIL * dist));
float v = mix(flame, steady, FLOOR) * uSwell * (1.0 + PULSE * uBoost);
float al = min(v, ALPHA);
gl_FragColor = vec4(col * al, al);
```

- `FLOOR=0.55` 让 55% 的稳态光带不受噪声影响，整圈都亮。
- `alpha=0.97` 让内晕几乎不透明，白色卡片会被整片染色。
- `coreWidth=0.1` + `tail=9` 让亮带更宽、衰减更慢。
- `saturation=1.45` + `deep/white` 让边缘更浓、更抢眼。

新版删掉了 `floor`、`deep`、`white`、`alpha`、`breathe`、`lightRadius` 这些旧参数，改成上游的 `mask + v*0.8 + v²` 合成。不要把它们加回来。

## 7. 验证

### 7.1 本地渲染

把 `RemoteHTML.page` 的 Swift raw string 抽成 HTML，注入 `window.__aiActive`，用 Playwright Chromium 渲染并强制点亮：

```bash
python3 - <<'EOF'
from pathlib import Path
s = Path('LoopCtrlKit/RemoteHTML.swift').read_text()
start = s.index('static let page: String = #"""\n') + len('static let page: String = #"""\n')
end = s.index('"""#', start)
page = s[start:end]
page = page.replace(
    'connectActive();\n})();\n</script>',
    'window.__aiActive = aiActive; window.__glowFx = glowFx;\n// connectActive();\n})();\n</script>'
)
Path('/tmp/loopctrl-page-test.html').write_text(page)
EOF
```

然后在 Playwright 里打开 `/tmp/loopctrl-page-test.html`，调用 `window.__aiActive(true)`，对 `#screen` 截图。渲染时把 `.topbar`、`#devices`、`.rail`、`.msg` 隐藏，只留屏幕和一层浅色卡片/文字，方便看外圈是否盖内容。

### 7.2 真机 + viewer

```bash
# 在 LoopCtrl 仓库根目录运行
make ipa EXTRA_BUILD_SETTINGS="LOOPCTRL_BUNDLE_PREFIX=com.openminis.g9cuu32qmd"

xcrun devicectl device install app --device <UDID> \
  build/Build/Products/Debug-iphoneos/LoopCtrl.app
xcrun devicectl device process launch --device <UDID> --terminate-existing \
  --payload-url 'loopctrl://start?port=8300' com.openminis.g9cuu32qmd.loopctrl
```

手机 UDID、局域网 viewer 地址、中继命令见 `HANDOFF-2026-11-10.md`，不要把中继 token 写进任何文件。

验证过的结果：

- 构建：`BUILD SUCCEEDED`，`build/LoopCtrl.ipa` 生成。
- 安装/启动：`com.openminis.g9cuu32qmd.loopctrl` 正常启动。
- 手机 LAN 页面返回 200，源码里能读到 `tail: 36`、`edgeGain: 1.7`、`pulse: 0.12`。
- 通过 USB RPC 调 `page`（只读滚动）触发 `aiPhase`，viewer 里 `#ai-glow` 从 `ai-glow gl` 变为 `ai-glow gl on`。
- 熄灭逻辑本轮没有改；上一轮已实测最后一次动作 8 秒后 class 回到 `ai-glow gl`。最终这一轮因为 viewer 上还有另一个 operator，截图时外圈仍亮着，所以没有再单独等一次熄灭。
- viewer 控制台没有 error/warning。

截图（削弱后的真机 viewer）：

- `loopctrl-ai-glow-weaker.png`
- 整页：`loopctrl-ai-glow-weaker-full.png`
- 旧版对比：`loopctrl-ai-glow.png`

## 8. 如果还要继续调

一次只动一个参数，改完重新走 7.1 或 7.2：

| 目标 | 参数 | 方向 |
|---|---|---|
| 再弱一点 | `edgeGain` | 1.7 → 1.5 |
| 内晕再短一点 | `tail` | 36 → 42 |
| 动作峰值再轻一点 | `pulse` | 0.12 → 0.08 |
| 想要更接近上游默认的亮边 | `edgeGain` | 1.7 → 1.9 / 2.0 |
| 想要更宽一点的内晕 | `tail` | 36 → 30（不建议回到 12） |
| 想要更明显的火舌 | `noiseScale` | 1.7 → 2.0（不要超过 2.2，否则太碎） |
| 想要颜色更活 | `lightSpeed` | 0.2 → 0.3 |

不要用“加宽亮带”来解决“看不清”的问题；优先调 `edgeGain` 或颜色，不要回退 `FLOOR`/`alpha`。

## 9. 已知限制 / 未验证

- `prefers-reduced-motion` 只在代码里处理了（`still()` 时画静态帧），没有在真机 Safari/iOS 上专门验证。
- WebGL 不可用或 context lost 时回退 CSS 环；CSS 回退环仍是上一版的样式，没有按新参数重调。
- 上游 `glsl-playground` 的授权现状仍是 README 写 MIT、仓库没有 LICENSE 文件/版权行；`NOTICE.md` 已按这个现状署名。不要删除署名，也不要把上游的噪声贴图、物理数据、mask 表搬进来。
- 噪声是程序化 value noise，光斑是“固定点 + 小椭圆”，不是上游的 3D 噪声体和 120Hz 物理轨迹；视觉接近，但不是逐帧一致。
- 外圈参数是按 LoopCtrl 的浅色 UI 调的；如果控制页切到深色主题，观感会略有不同，但不会变成旧版那种宽光带。

## 10. 交接注意

- 本轮改动**没有提交**；工作树有 100+ 项之前就存在的改动。不要 `git add -A`，也不要顺手提交无关文件。
- 只改 `LoopCtrlKit/RemoteHTML.swift` 的 `GLOW_FX` 和 shader 即可；CSS 回退环、`aiPhase`/`aiActive`/`pulseGlow` 的触发逻辑不需要动。
- 构建必须带 `LOOPCTRL_BUNDLE_PREFIX=com.openminis.g9cuu32qmd`；默认 `top.ebato` 会撞 Apple 的 App ID 配额。
- 如果重新安装后 viewer 显示“未连接”，先等 2–3 秒让它重连；LAN 页面是 `http://192.168.31.31:8300/remote`，不是 `127.0.0.1`。
- 调试用的 `iproxy`、临时 HTML、Playwright 脚本都在 `/tmp`，交付前已停掉本次启动的 `iproxy`；不要把它们加进仓库。


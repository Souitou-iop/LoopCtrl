import Foundation

/// GET /remote: the control page a person drives the phone from, on the LAN,
/// a tailnet or the relay's public address (docs/remote-control.md).
///
/// One self-contained file with no external requests. Every URL it uses is
/// relative, so it works at `/remote` and under a relay's `/d/<slug>/` alike.
/// It pairs from the browser (X25519, approved on the phone), keeps the
/// 32-byte key in this origin's storage, and seals every /rpc call itself:
/// the key never leaves the browser. The crypto falls back to plain
/// JavaScript where WebCrypto is missing (an http:// LAN address is not a
/// secure context).
///
/// The look is miuix's (compose-miuix-ui/miuix, Apache-2.0): its colours,
/// type sizes and component shapes recreated in CSS, light and dark,
/// following the system unless the viewer picks one.
enum RemoteHTML {
    /// GET /remote/manifest.webmanifest. Added to a Home Screen, the page opens
    /// full screen. Relative URLs resolve against the manifest's own address.
    static let manifest: String = #"""
{
  "name": "LoopCtrl",
  "short_name": "LoopCtrl",
  "start_url": "../remote",
  "scope": "../",
  "display": "fullscreen",
  "background_color": "#0b0b0d",
  "theme_color": "#0b0b0d",
  "icons": [{ "src": "icon.png", "sizes": "180x180", "type": "image/png" }]
}
"""#

    /// GET /remote-sw.js. Network first, always: a copy is used only when the
    /// phone can't be reached (no connection, or the relay's 503 for an
    /// offline phone), and only for the page, its icon and its manifest.
    static let serviceWorker: String = #"""
const CACHE = "loopctrl-page-v1";
const PAGE = /\/remote(\/(icon\.png|manifest\.webmanifest))?$/;
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (e) => e.waitUntil(self.clients.claim()));
self.addEventListener("fetch", (e) => {
  const req = e.request;
  if (req.method !== "GET" || !PAGE.test(new URL(req.url).pathname)) return;
  e.respondWith((async () => {
    const cache = await caches.open(CACHE);
    try {
      const res = await fetch(req, { cache: "no-store" });
      if (res.ok) { cache.put(req, res.clone()); return res; }
      return (await cache.match(req)) || res;
    } catch (err) {
      const kept = await cache.match(req);
      if (kept) return kept;
      throw err;
    }
  })());
});
"""#

    static let page: String = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover,user-scalable=no">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="theme-color" content="#f7f7f7" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#000000" media="(prefers-color-scheme: dark)">
<meta name="referrer" content="no-referrer">
<link rel="manifest" href="remote/manifest.webmanifest">
<link rel="apple-touch-icon" href="remote/icon.png">
<link rel="icon" type="image/png" href="remote/icon.png">
<title>LoopCtrl</title>
<script>
// The theme before first paint, so a dark page never flashes white.
try { const th = localStorage.getItem("loopctrl.theme"); if (th === "light" || th === "dark") document.documentElement.dataset.theme = th; } catch (_) {}
</script>
<style>
/* miuix / HyperOS look: values from compose-miuix-ui/miuix (Apache-2.0) —
   theme/Colors.kt, TextStyles, basic/*Defaults, dialogs (32px), bottom sheets
   (28px) — recreated in CSS as LoopCtrl Pair does. No Xiaomi fonts or assets. */
:root {
  --primary: #3482ff; --on-primary: #ffffff; --disabled-primary: #c2d9ff;
  --error: #e94634; --error-container: #fdf6f4;
  --secondary-variant: #f0f0f0; --on-secondary-variant: #303030;
  --secondary-container: #f0f0f0; --on-secondary-container: #8a8a8a;
  --tertiary-container: #eaf2ff; --on-tertiary-container: #3482ff;
  --background: #ffffff; --surface: #f7f7f7; --card: #ffffff;
  --on-surface: #000000; --on-surface-secondary: rgba(0,0,0,.8); --summary: rgba(0,0,0,.6); --actions: rgba(0,0,0,.4);
  --small-title: #8c93b0; --divider: #e0e0e0; --dim: rgba(0,0,0,.3);
  --slider-bg: rgba(0,0,0,.06); --press: rgba(0,0,0,.05); --switch-off: #e6e6e6; --thumb: #ffffff; --handle: rgba(0,0,0,.15);
  --snack: #2b2b2b; --snack-ink: #ffffff; --screen-edge: rgba(0,0,0,.08);
  --font: -apple-system, BlinkMacSystemFont, "PingFang SC", "HarmonyOS Sans SC", "Microsoft YaHei UI", "Microsoft YaHei", "Segoe UI", sans-serif;
  --r-card: 16px; --r-btn: 16px; --r-dialog: 32px;
  --spring: cubic-bezier(.22,1.2,.36,1); --ease: cubic-bezier(.2,.9,.1,1);
  color-scheme: light;
}
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) {
  --primary: #277af7; --disabled-primary: #253e64; --error: #f12522; --error-container: #2e0603;
  --secondary-variant: #434343; --on-secondary-variant: #d9d9d9; --secondary-container: #434343; --on-secondary-container: #a0a0a0;
  --tertiary-container: #2b3b54; --on-tertiary-container: #4788ff;
  --background: #000000; --surface: #000000; --card: #242424;
  --on-surface: #f2f2f2; --on-surface-secondary: rgba(255,255,255,.8); --summary: rgba(255,255,255,.5); --actions: rgba(255,255,255,.4);
  --small-title: #787e96; --divider: #393939; --dim: rgba(0,0,0,.6);
  --slider-bg: rgba(255,255,255,.15); --press: rgba(255,255,255,.06); --switch-off: #505050; --thumb: #ffffff; --handle: rgba(255,255,255,.2);
  --snack: #e9e9e9; --snack-ink: #000000; --screen-edge: rgba(255,255,255,.1); color-scheme: dark; } }
:root[data-theme="dark"] {
  --primary: #277af7; --disabled-primary: #253e64; --error: #f12522; --error-container: #2e0603;
  --secondary-variant: #434343; --on-secondary-variant: #d9d9d9; --secondary-container: #434343; --on-secondary-container: #a0a0a0;
  --tertiary-container: #2b3b54; --on-tertiary-container: #4788ff;
  --background: #000000; --surface: #000000; --card: #242424;
  --on-surface: #f2f2f2; --on-surface-secondary: rgba(255,255,255,.8); --summary: rgba(255,255,255,.5); --actions: rgba(255,255,255,.4);
  --small-title: #787e96; --divider: #393939; --dim: rgba(0,0,0,.6);
  --slider-bg: rgba(255,255,255,.15); --press: rgba(255,255,255,.06); --switch-off: #505050; --thumb: #ffffff; --handle: rgba(255,255,255,.2);
  --snack: #e9e9e9; --snack-ink: #000000; --screen-edge: rgba(255,255,255,.1); color-scheme: dark; }

* { box-sizing: border-box; }
[hidden] { display: none !important; }
html, body { margin: 0; height: 100%; background: var(--surface); color: var(--on-surface); font-family: var(--font);
  -webkit-font-smoothing: antialiased; overscroll-behavior: none; }
button { font: inherit; color: inherit; }
input { font: inherit; color: inherit; }
svg { width: 22px; height: 22px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; flex: none; }
:focus-visible { outline: 2px solid var(--primary); outline-offset: 2px; }

.app { display: flex; flex-direction: column; height: 100dvh;
  padding: env(safe-area-inset-top) env(safe-area-inset-right) 0 env(safe-area-inset-left); }

/* TopAppBar (small) */
.topbar { flex: none; height: 56px; display: flex; align-items: center; gap: 8px; padding: 0 12px 0 16px; }
.topbar img { width: 28px; height: 28px; border-radius: 7px; flex: none; }
.title-wrap { min-width: 0; flex: 0 1 auto; display: flex; flex-direction: column; align-items: flex-start; }
.titles { min-width: 0; flex: 0 1 auto; display: flex; flex-direction: column; align-items: flex-start; border: 0; background: transparent;
  padding: 4px 8px; margin-left: -6px; border-radius: 12px; text-align: left; cursor: pointer; transition: background .15s; }
.titles:hover { background: var(--press); }
.titles .brand { display: flex; align-items: center; gap: 2px; max-width: 100%; }
.titles .brand span { overflow: hidden; text-overflow: ellipsis; }
.titles .chev { width: 16px; height: 16px; opacity: .55; flex: none; }
.brand { font-size: 16px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.sub { font-size: 12px; color: var(--summary); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-variant-numeric: tabular-nums; margin-left: 2px; max-width: 100%; }
.sp { flex: 1; }
.iconbtn { width: 40px; height: 40px; border: 0; border-radius: 50%; background: transparent; display: grid; place-items: center;
  cursor: pointer; color: var(--on-surface); transition: background .15s, transform .25s var(--spring), color .2s; position: relative; }
.iconbtn:hover { background: var(--press); } .iconbtn:active { transform: scale(.9); }
.iconbtn.on { color: var(--primary); background: var(--tertiary-container); }
.iconbtn.rec { color: var(--error); background: var(--error-container); }
.iconbtn .badge { position: absolute; top: 4px; right: 2px; min-width: 16px; height: 16px; padding: 0 4px; border-radius: 8px;
  background: var(--error); color: #fff; font-size: 10px; font-weight: 600; line-height: 16px; }
.pill { display: inline-flex; align-items: center; gap: 8px; height: 32px; max-width: 40vw; padding: 0 14px; border: 0; border-radius: 16px;
  background: var(--card); font-size: 13px; font-weight: 500; color: var(--summary); cursor: default; white-space: nowrap;
  transition: transform .25s var(--spring), background .2s, color .2s; }
.pill span { overflow: hidden; text-overflow: ellipsis; }
.pill .pdot { width: 8px; height: 8px; border-radius: 50%; background: var(--actions); flex: none; }
.pill.mine { background: var(--tertiary-container); color: var(--on-tertiary-container); } .pill.mine .pdot { background: var(--primary); }
.pill.other { background: var(--error-container); color: var(--error); } .pill.other .pdot { background: var(--error); }
.pill { cursor: pointer; flex: none; } .pill:active { transform: scale(.95); }
.pill .short { display: none; align-items: center; gap: 4px; } .pill .short svg { width: 16px; height: 16px; }

/* button labels: icons, text or both (Screen settings › Buttons) */
.lbl { display: none; font-size: 14px; font-weight: 500; white-space: nowrap; }
.labels-text .labeled svg { display: none; }
.labels-text .labeled .lbl, .labels-both .labeled .lbl { display: inline; }
.labels-text .labeled, .labels-both .labeled { width: auto; display: flex; align-items: center; gap: 8px; padding: 0 12px; border-radius: 12px; }

/* body: devices | screen | tools | view tree. Narrower windows fold the
   device list and the view tree into drawers; a portrait phone puts the
   tools under the screen. */
.body { flex: 1; min-height: 0; display: grid; gap: 12px; padding: 0 12px 12px;
  grid-template-columns: auto minmax(0, 1fr) auto auto; grid-template-areas: "devices stage tools tree"; }
#devices { grid-area: devices; } .stage { grid-area: stage; } #tools { grid-area: tools; } #tree-panel { grid-area: tree; }
.card { background: var(--card); border-radius: var(--r-card); }
.rail { display: flex; flex-direction: column; gap: 4px; padding: 6px; align-self: center; max-height: 100%; overflow-y: auto; scrollbar-width: none; }
/* Narrow or short screens: six primary keys, everything else in "More".
   A wide, tall window has room for the whole rail, so it shows it all. */
.rail .more { display: none; }
.rail [data-more] { display: none; }
@media (min-width: 900px) and (min-height: 600px) {
  .rail [data-more] { display: grid; }
  /* In the labels modes the primaries are flex rows; this rule sits later in
     the sheet than the .labels-* rules, so restate the row here or the
     expanded secondary buttons fall back to stacked grid and overflow. */
  .labels-text .rail [data-more], .labels-both .rail [data-more] { display: flex; }
}
@media (max-width: 899px), (max-height: 599px) {
  .rail .more { display: grid; }
  /* Same cascade trap as the wide rail above: this grid comes after the
     .labels-* rules and stacks the More button's icon over its label. */
  .labels-text .rail .more, .labels-both .rail .more { display: flex; }
}
.stage { position: relative; display: grid; place-items: center; min-width: 0; min-height: 0; }
.screen { position: relative; height: 100%; max-width: calc(100% - 20px); margin: 0 10px; aspect-ratio: var(--ar, 0.46); border-radius: 22px; overflow: visible;
  background: #000; box-shadow: 0 0 0 1px var(--screen-edge), 0 12px 40px rgba(0,0,0,.18); touch-action: none; user-select: none; -webkit-user-select: none; }
.screen > canvas, .screen > video { position: absolute; inset: 0; width: 100%; height: 100%; border-radius: inherit; }
/* The device's own stream can be padded to a macroblock multiple (a few
   pixels on the right and bottom). The picture is scaled past the screen
   box and clipped, so the visible frame is exactly the screen. */
.screen > .fit { position: absolute; inset: 0; overflow: hidden; border-radius: inherit; }
.screen > .fit > canvas, .screen > .fit > video {
  position: absolute; left: 0; top: 0; width: var(--vw, 100%); height: var(--vh, 100%); border-radius: inherit; }
#video, #mse { object-fit: fill; }
#overlay { cursor: pointer; }
/* Physical side buttons along the left and right edges of the phone frame:
   Action button + Volume Up/Down on the left, Side/Power button on the right. */
.hwbtn { position: absolute; width: 18px; padding: 0; border: 0; background: transparent; cursor: pointer; z-index: 4;
  display: flex; align-items: center; touch-action: none; -webkit-tap-highlight-color: transparent; outline: none; }
.hwbtn.left { left: -18px; justify-content: flex-end; }
.hwbtn.right { right: -18px; justify-content: flex-start; }
.hwbtn i { display: block; width: 5px; height: 100%; background: var(--on-surface); opacity: .28;
  box-shadow: 0 1px 3px rgba(0,0,0,.22);
  transition: width .18s var(--spring), transform .14s var(--spring), opacity .18s, background-color .18s; }
.hwbtn.left i { border-radius: 4px 1px 1px 4px; margin-right: 1px; }
.hwbtn.right i { border-radius: 1px 4px 4px 1px; margin-left: 1px; }
.hwbtn:hover i, .hwbtn:focus-visible i { width: 7px; opacity: .68; background: var(--primary); }
.hwbtn:active i, .hwbtn.pressing i { opacity: .95; background: var(--primary); }
.hwbtn.left:active i, .hwbtn.left.pressing i { transform: translateX(2.5px) scaleY(.96); }
.hwbtn.right:active i, .hwbtn.right.pressing i { transform: translateX(-2.5px) scaleY(.96); }
/* Positions from Apple's iPhone 17 dimensional drawing (product 149.61 mm,
   active area 144.79 mm): the display starts 2.41 mm below the top. Button
   bottoms: Action 34.08 mm, Volume Up 48.23, Volume Down 62.43; the Side
   button starts at 55.32 mm and is 17.70 mm long. Expressed against the
   display's height, which is what this frame draws. */
#hw-action { top: 16.4%; height: 5.5%; min-height: 24px; max-height: 52px; }
#hw-volup { top: 24.3%; height: 7.4%; min-height: 36px; max-height: 68px; }
#hw-voldown { top: 34.0%; height: 7.4%; min-height: 36px; max-height: 68px; }
#hw-power { top: 36.5%; height: 12.2%; min-height: 56px; max-height: 116px; }
.screen.landscape .hwbtn { display: none; }
/* A phone browser greys out a tapped element that looks clickable; on the
   screen that flashed the whole picture with every tap. */
.screen, .screen * { -webkit-tap-highlight-color: transparent; }
/* An agent at work: the screen's edge glows softly, brightest along the
   bottom, breathing (see overlay). */
.ai-glow { position: absolute; inset: 0; border-radius: inherit; pointer-events: none; opacity: 0;
  transition: opacity .7s var(--ease); }
.ai-glow.on { opacity: 1; }
.ai-glow i { position: absolute; inset: 0; border-radius: inherit; }
.ai-glow .ring, .ai-glow .halo > i { padding: 1.5px;
  background: linear-gradient(to top, rgba(255,255,255,.95), rgba(190,212,255,.55) 18%, rgba(160,190,255,.22) 55%, rgba(160,190,255,.3));
  -webkit-mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0); -webkit-mask-composite: xor;
  mask: linear-gradient(#000 0 0) content-box exclude, linear-gradient(#000 0 0); }
.ai-glow .halo { filter: blur(10px); opacity: .85; animation: ai-breathe 2.6s var(--ease) infinite alternate; }
.ai-glow .halo > i { padding: 8px; }
.ai-glow.pulse .halo { animation: ai-pulse .8s var(--ease); }
@keyframes ai-breathe { from { opacity: .55; } to { opacity: .95; } }
@keyframes ai-pulse { 30% { opacity: 1; filter: blur(16px); } }
.msg { position: absolute; inset: 0; display: grid; place-items: center; text-align: center; padding: 24px; color: rgba(255,255,255,.75);
  font-size: 15px; line-height: 1.5; pointer-events: none; border-radius: inherit; }
.msg .box { display: flex; flex-direction: column; align-items: center; gap: 12px; max-width: 18em; }
.msg.paused { background: rgba(0,0,0,.72); pointer-events: auto; }
.msg.paused svg { width: 40px; height: 40px; color: #fff; }
.tag { position: absolute; left: 50%; bottom: 14px; transform: translateX(-50%); padding: 6px 12px; border-radius: 14px; font-size: 12px; font-weight: 500;
  background: rgba(0,0,0,.6); color: #fff; white-space: nowrap; pointer-events: none; }
/* InfiniteProgressIndicator */
.spin { width: 22px; height: 22px; border-radius: 50%; position: relative; box-shadow: inset 0 0 0 2px rgba(255,255,255,.25);
  animation: spin 1s linear infinite; flex: none; }
.spin::after { content: ""; position: absolute; top: 3px; left: 50%; width: 4px; height: 4px; margin-left: -2px; border-radius: 50%; background: #fff; }
.card .spin, .dialog .spin { box-shadow: inset 0 0 0 2px var(--slider-bg); } .card .spin::after, .dialog .spin::after { background: var(--on-surface); }
@keyframes spin { to { transform: rotate(360deg); } }

/* side panel: view tree */
.side { width: 340px; display: flex; flex-direction: column; min-height: 0; overflow: hidden; }
.side .head { display: flex; align-items: center; gap: 4px; padding: 12px 8px 8px 16px; }
.side .head b { font-size: 17px; font-weight: 500; flex: 1; }
.search { display: flex; align-items: center; gap: 8px; margin: 0 12px 8px; padding: 0 14px; height: 44px; border-radius: 14px; background: var(--secondary-container); color: var(--actions); }
.search input { flex: 1; min-width: 0; border: 0; outline: 0; background: transparent; font-size: 15px; color: var(--on-surface); }
.search svg { width: 18px; height: 18px; }
#tree { flex: 1; min-height: 0; overflow: auto; padding: 0 0 12px; }
.node { display: flex; align-items: center; gap: 10px; min-height: 40px; padding: 4px 16px 4px 0; cursor: pointer; transition: background .15s; }
.node:hover, .node.hot { background: var(--press); }
.node .t { flex: 1; min-width: 0; display: flex; flex-direction: column; }
.node b { font-size: 15px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.node span { font-size: 12px; color: var(--summary); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.node.empty b { font-weight: 400; color: var(--summary); }
.foot { padding: 10px 16px; font-size: 13px; color: var(--small-title); border-top: 1px solid var(--divider); }

/* devices: every phone opened here, to switch between */
.devices { width: 252px; display: flex; flex-direction: column; min-height: 0; overflow: hidden; }
.devices .head { display: flex; align-items: center; gap: 2px; padding: 10px 8px 6px 18px; }
.devices .head b { flex: 1; font-size: 14px; font-weight: 500; color: var(--small-title); }
.devices .search { margin: 0 8px 6px; height: 38px; padding: 0 12px; border-radius: 12px; }
.devices .search input { font-size: 14px; }
.devlist { flex: 1; min-height: 0; overflow: auto; padding: 2px 8px 8px; display: flex; flex-direction: column; gap: 4px; }
.dev { display: flex; align-items: center; gap: 10px; padding: 10px; border-radius: 14px; cursor: pointer; color: inherit; text-decoration: none;
  transition: background .15s; }
.dev:hover { background: var(--press); }
.dev.current { background: var(--tertiary-container); cursor: default; }
.dev .ic { position: relative; width: 38px; height: 38px; border-radius: 11px; display: grid; place-items: center; flex: none;
  background: var(--secondary-container); color: var(--on-secondary-container); }
.dev.current .ic { background: var(--primary); color: var(--on-primary); }
.dev .ic svg { width: 20px; height: 20px; }
.dev .pin { position: absolute; right: -3px; top: -3px; width: 14px; height: 14px; border-radius: 50%;
  background: var(--primary); color: var(--on-primary); display: grid; place-items: center; box-shadow: 0 0 0 2px var(--card); }
.dev.current .pin { background: var(--on-tertiary-container); color: var(--tertiary-container); box-shadow: 0 0 0 2px var(--tertiary-container); }
.dev .pin svg { width: 9px; height: 9px; stroke-width: 2.4; }
.dev .t { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px; }
.dev .title { font-size: 15px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.dev.current .title { color: var(--on-tertiary-container); }
.dev .summary { display: flex; align-items: center; gap: 6px; font-size: 12px; color: var(--summary); white-space: nowrap; overflow: hidden; }
.dev .summary span { overflow: hidden; text-overflow: ellipsis; }
.dev .dot { width: 7px; height: 7px; border-radius: 50%; background: var(--actions); flex: none; }
.dev .dot.on { background: #34c759; } .dev .dot.off { background: var(--error); }
.dev .acts { display: flex; align-items: center; gap: 2px; flex: none; margin-right: -4px; }
.dev .act { width: 28px; height: 28px; opacity: 0; color: var(--summary); }
.dev .act svg { width: 17px; height: 17px; }
.dev:hover .act, .dev .act:focus-visible, .dev.current .act { opacity: .85; }
.dev .act:hover { opacity: 1; color: var(--on-surface); }
@media (hover: none) { .dev .act { opacity: .75; } }
.devices .add { margin: 0 8px 8px; min-height: 48px; display: flex; align-items: center; justify-content: center; gap: 8px; }
.iconbtn.spinning svg { animation: spin .8s linear infinite; }
.drawer-scrim { position: fixed; inset: 0; z-index: 14; background: var(--dim); animation: fade .25s both; }
@keyframes from-left { from { transform: translateX(-100%); } }
@keyframes from-right { from { transform: translateX(100%); } }

/* people: who is watching and operating, and each one's actions */
.people { display: flex; flex-direction: column; gap: 8px; padding-bottom: 6px; }
.person { border-radius: var(--r-card); background: var(--surface); overflow: hidden; }
.person .top { display: flex; align-items: center; gap: 12px; padding: 12px 16px; cursor: pointer; }
.avatar { width: 36px; height: 36px; border-radius: 50%; display: grid; place-items: center; flex: none; font-size: 14px; font-weight: 600;
  background: var(--tertiary-container); color: var(--on-tertiary-container); }
.avatar.agent { background: var(--secondary-container); color: var(--on-secondary-container); }
.person .t { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px; }
.person .title { font-size: 16px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.person .summary { font-size: 13px; color: var(--summary); }
.chip { font-style: normal; font-size: 11px; font-weight: 500; padding: 2px 8px; margin-left: 6px; border-radius: 8px; vertical-align: 2px;
  background: var(--secondary-container); color: var(--on-secondary-container); }
.status-dot { width: 8px; height: 8px; border-radius: 50%; background: var(--actions); flex: none; }
.status-dot.on { background: var(--primary); }
.log { max-height: 280px; overflow: auto; padding: 0 16px 10px; }
.log div { display: flex; align-items: baseline; gap: 10px; padding: 7px 0; border-top: 1px solid var(--divider); font-size: 13px; }
.log time { flex: none; color: var(--small-title); font-variant-numeric: tabular-nums; }
.log span { flex: 1; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.log b { flex: none; font-weight: 500; color: var(--summary); } .log b.bad { color: var(--error); }
.log .empty { color: var(--summary); }

/* guide: a spotlight on one control at a time */
.coach-block { position: fixed; inset: 0; z-index: 38; }
.coach { position: fixed; z-index: 39; border-radius: 18px; box-shadow: 0 0 0 200vmax var(--dim); pointer-events: none;
  transition: left .4s var(--ease), top .4s var(--ease), width .4s var(--ease), height .4s var(--ease); }
.coach-card { position: fixed; z-index: 40; width: min(340px, calc(100vw - 32px)); padding: 20px; border-radius: 24px; background: var(--card);
  display: flex; flex-direction: column; gap: 10px; box-shadow: 0 12px 40px rgba(0,0,0,.25);
  transition: left .4s var(--ease), top .4s var(--ease); animation: dlg .45s var(--spring) both; }
.coach-card .step { font-size: 12px; font-weight: 500; color: var(--small-title); }
.coach-card h3 { margin: 0; font-size: 19px; font-weight: 500; }
.coach-card p { margin: 0; font-size: 14px; line-height: 1.55; color: var(--on-surface-secondary); }
.coach-card .legend { display: grid; grid-template-columns: 1fr 1fr; gap: 8px 12px; padding: 4px 0; }
.coach-card .legend div { display: flex; align-items: center; gap: 8px; font-size: 13px; }
.coach-card .legend svg { width: 20px; height: 20px; color: var(--primary); }
.coach-card .go { display: flex; align-items: center; justify-content: space-between; padding-top: 4px; }
.coach-card .go .btn.primary { min-height: 40px; padding: 8px 20px; font-size: 15px; margin-left: auto; }

/* buttons, segmented, sheet, dialog, snackbar */
.btn { border: 0; min-width: 58px; min-height: 48px; padding: 13px 16px; border-radius: var(--r-btn); font-size: 17px; font-weight: 500; cursor: pointer;
  background: var(--secondary-variant); color: var(--on-secondary-variant); transition: transform .3s var(--spring), filter .15s, opacity .2s; }
.btn.primary { background: var(--primary); color: var(--on-primary); }
.btn:active:not(:disabled) { transform: scale(.96); filter: brightness(.94); }
.btn:disabled { cursor: default; } .btn.primary:disabled { background: var(--disabled-primary); }
.btn.text { background: transparent; color: var(--primary); font-size: 15px; min-height: 36px; padding: 8px 12px; }
.btnrow { display: flex; gap: 12px; padding-top: 8px; } .btnrow .btn { flex: 1; }
.seg { display: flex; gap: 4px; padding: 4px; border-radius: 14px; background: var(--surface); }
.seg button { flex: 1; border: 0; background: transparent; padding: 8px 10px; border-radius: 10px; font-size: 14px; cursor: pointer; color: var(--summary);
  transition: background .25s var(--ease), color .25s; white-space: nowrap; }
.seg button[aria-pressed="true"] { background: var(--card); color: var(--on-tertiary-container); font-weight: 500; box-shadow: 0 1px 3px rgba(0,0,0,.08); }
.row { display: flex; flex-direction: column; gap: 8px; padding: 6px 0; }
.row > b { font-size: 14px; font-weight: 500; color: var(--small-title); padding: 0 4px; }
.comp { display: flex; align-items: center; gap: 12px; min-height: 56px; padding: 14px 16px; border-radius: var(--r-card); background: var(--surface);
  cursor: pointer; transition: background .15s; }
.comp:hover { background: var(--press); }
.comp .t { flex: 1; display: flex; flex-direction: column; gap: 2px; }
.comp .title { font-size: 16px; font-weight: 500; } .comp .summary { font-size: 13px; color: var(--summary); }
.scrim { position: fixed; inset: 0; z-index: 20; background: var(--dim); display: flex; align-items: center; justify-content: center; padding: 12px; animation: fade .25s both; }
.scrim.bottom { align-items: flex-end; padding: 0; }
@keyframes fade { from { opacity: 0; } }
.dialog { width: 420px; max-width: 100%; max-height: 100%; overflow: auto; background: var(--card); border-radius: var(--r-dialog); padding: 24px;
  display: flex; flex-direction: column; gap: 12px; animation: dlg .45s var(--spring) both; }
@keyframes dlg { from { transform: scale(.9); opacity: 0; } to { transform: none; opacity: 1; } }
.dialog h3 { margin: 4px 0 0; text-align: center; font-size: 20px; font-weight: 500; }
.dialog p { margin: 0; text-align: center; font-size: 15px; color: var(--on-surface-secondary); line-height: 1.5; }
.sheet { width: 100%; max-width: 640px; max-height: 88dvh; overflow: auto; background: var(--card); border-radius: 28px 28px 0 0;
  padding: 0 24px calc(24px + env(safe-area-inset-bottom)); animation: up .45s var(--ease) both; display: flex; flex-direction: column; gap: 6px; }
@keyframes up { from { transform: translateY(100%); } }
.sheet .handle { width: 36px; height: 4px; border-radius: 2px; background: var(--handle); margin: 12px auto 6px; flex: none; }
.sheet h3 { margin: 0 0 6px; text-align: center; font-size: 20px; font-weight: 500; }
.snack { position: fixed; left: 50%; bottom: calc(28px + env(safe-area-inset-bottom)); z-index: 30; transform: translateX(-50%);
  display: flex; align-items: center; gap: 4px; max-width: calc(100vw - 32px); background: var(--snack); color: var(--snack-ink);
  padding: 8px 8px 8px 18px; min-height: 48px; border-radius: 16px; font-size: 14px; animation: snack .4s var(--spring) both; }
.snack span { padding: 6px 8px 6px 0; }
.snack .btn.text { color: var(--primary); }
@keyframes snack { from { transform: translate(-50%, 20px); opacity: 0; } }

/* pairing */
/* Pairing takes the screen's place only: the device list, the tools and the
   settings stay usable around it. */
.pairpage { position: absolute; inset: 0; z-index: 5; display: grid; place-items: center; background: var(--surface); padding: 8px; overflow: auto; }
.paircard { width: min(420px, 100%); padding: 32px 24px 24px; display: flex; flex-direction: column; align-items: center; gap: 10px; text-align: center; }
.paircard .icon { width: 72px; height: 72px; border-radius: 18px; }
.paircard h1 { margin: 6px 0 0; font-size: 24px; font-weight: 500; }
.paircard p { margin: 0; font-size: 15px; color: var(--summary); line-height: 1.55; }
#pair-start, #pair-wait { align-self: stretch; display: flex; flex-direction: column; align-items: center; gap: 12px; }
#pair-start .btn { align-self: stretch; margin-top: 8px; }
.fp { font: 600 28px/1.2 ui-monospace, "SF Mono", Menlo, monospace; letter-spacing: .12em; padding: 14px 20px; border-radius: 16px;
  background: var(--tertiary-container); color: var(--on-tertiary-container); }
.waiting { display: inline-flex; align-items: center; gap: 10px; font-size: 14px; color: var(--summary); }
.err { color: var(--error); font-size: 14px; min-height: 1.4em; }
.link { color: var(--primary); cursor: pointer; background: none; border: 0; padding: 0; font-size: 13px; }
.keyfield { align-self: stretch; height: 48px; padding: 0 14px; border-radius: 14px; border: 0; background: var(--secondary-container);
  font-family: ui-monospace, Menlo, monospace; font-size: 14px; outline: 0; }
.clipboard { align-self: stretch; width: 100%; box-sizing: border-box; min-height: 132px; padding: 12px 14px;
  border-radius: 14px; border: 0; background: var(--secondary-container); color: var(--on-surface);
  font-family: ui-monospace, Menlo, monospace; font-size: 14px; line-height: 1.5; resize: vertical; outline: 0; }
.moregrid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 8px; }
.moreitem { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 8px; min-height: 84px;
  padding: 10px 6px; border: 0; border-radius: 16px; background: var(--secondary-container); color: var(--on-surface);
  font: inherit; font-size: 12px; line-height: 1.3; text-align: center; cursor: pointer; }
.moreitem svg { width: 22px; height: 22px; flex: none; }
.moreitem:active { transform: scale(.96); }
.sortlist { display: flex; flex-direction: column; gap: 6px; }
.sortrow { display: flex; align-items: center; gap: 10px; min-height: 48px; padding: 4px 6px 4px 10px;
  border-radius: 12px; background: var(--secondary-container); }
.sortico svg { width: 20px; height: 20px; display: block; }
.sortname { flex: 1; min-width: 0; font-size: 14px; }
.sortmove { width: 36px; height: 36px; border: 0; border-radius: 10px; background: transparent;
  color: var(--on-surface); font-size: 16px; cursor: pointer; }
.sortmove:disabled { opacity: .28; }
.sortcut { padding: 8px 2px 0; font-size: 12px; color: var(--summary); }
.sortbtn { align-self: stretch; margin-top: 10px; }
#kbd { position: fixed; left: -1000px; top: 0; width: 10px; height: 10px; opacity: 0; }

/* Wide: the list folds away by its width, so the screen glides over rather
   than jumping, and unfolds the same way. Its content keeps its width while
   the box narrows, so nothing rewraps on the way. */
@media (min-width: 1100px) {
  .devices { transition: width .45s var(--ease), margin-right .45s var(--ease), opacity .3s var(--ease), transform .45s var(--ease); }
  .devices > .head, .devices > .devlist { min-width: 252px; }
  .devices > .add, .devices > .search { min-width: 236px; }   /* 252 less its 8px margins */
  .devices.collapsed { width: 0; margin-right: -12px; opacity: 0; transform: translateX(-16px); pointer-events: none; visibility: hidden;
    transition: width .45s var(--ease), margin-right .45s var(--ease), opacity .25s var(--ease), transform .45s var(--ease), visibility 0s .45s; }
}
@media (max-width: 1099px) {
  .devices { position: fixed; left: 0; top: 0; bottom: 0; z-index: 16; width: min(300px, 86vw); border-radius: 0 24px 24px 0;
    padding-top: env(safe-area-inset-top); box-shadow: 10px 0 40px rgba(0,0,0,.25); animation: from-left .35s var(--ease) both; }
  .devices:not(.open) { display: none; }
  .side { position: fixed; right: 0; top: 0; bottom: 0; z-index: 15; width: min(360px, 90vw); border-radius: 24px 0 0 24px;
    padding-top: env(safe-area-inset-top); box-shadow: -10px 0 40px rgba(0,0,0,.25); animation: from-right .35s var(--ease) both; }
}
/* phone-sized either way up: compact top bar, people as icons */
@media (max-width: 760px), (max-height: 520px) {
  .topbar { padding: 0 6px 0 12px; gap: 2px; }
  .pill { max-width: 34vw; padding: 0 10px; gap: 6px; }
  .pill .long { display: none; } .pill .short { display: inline-flex; }
  #btn-full { display: none; }
  /* No room in the top bar for words: icons there whatever the setting. */
  .topbar .labeled { width: 40px !important; padding: 0 !important; justify-content: center; }
  .topbar .labeled svg { display: block !important; } .topbar .labeled .lbl { display: none !important; }
}
/* narrow phones: the status line gets its own row under the bar instead of
   being clipped by the people pill and the tool buttons */
@media (max-width: 760px) {
  .topbar { flex-wrap: wrap; height: auto; min-height: 56px; padding-bottom: 4px; }
  .title-wrap { display: contents; }
  .sub { order: 10; flex: 0 0 calc(100% - 42px); margin-left: 42px; }
}
/* very narrow phones: keep the tool buttons on the first row; the status
   line and the people pill share the second */
@media (max-width: 375px) {
  .sub { order: 9; flex: 1 1 auto; min-width: 0; }
  .pill { order: 10; }
}
/* tiny phones: the people pill is the one thing that can go */
@media (max-width: 340px) {
  .pill { display: none; }
}
/* landscape phone: every point of height for the screen; tools stay right */
@media (max-height: 520px) and (orientation: landscape) {
  .topbar { height: 44px; }
  .body { gap: 8px; padding: 0 calc(8px + env(safe-area-inset-right)) 8px calc(8px + env(safe-area-inset-left)); }
  .rail { align-self: stretch; justify-content: flex-start; }
}
/* portrait phone: tools under the screen, view tree as a bottom sheet */
@media (max-width: 760px) and (orientation: portrait) {
  .body { grid-template-columns: minmax(0, 1fr); grid-template-rows: minmax(0, 1fr) auto; grid-template-areas: "stage" "tools";
    gap: 8px; padding: 0 8px calc(8px + env(safe-area-inset-bottom)); }
  .rail { flex-direction: row; justify-content: space-around; align-self: stretch; overflow-x: auto; overflow-y: hidden; }
  .side { left: 0; right: 0; top: auto; bottom: 0; width: auto; height: 60dvh; z-index: 15; border-radius: 28px 28px 0 0; padding-top: 0;
    box-shadow: 0 -10px 40px rgba(0,0,0,.25); animation: up .45s var(--ease) both; }
  .side .head::before { content: ""; position: absolute; left: 50%; top: 8px; width: 36px; height: 4px; margin-left: -18px; border-radius: 2px; background: var(--handle); }
  .side .head { position: relative; padding-top: 22px; }
  .labels-text .rail .labeled, .labels-both .rail .labeled { flex: 1 0 auto; justify-content: center; }
  .labels-both .rail .labeled { flex-direction: column; gap: 2px; height: 52px; padding: 4px 6px; }
  .labels-both .rail .lbl { font-size: 11px; }
}
/* ── motion: every control answers a press, every panel arrives and leaves ──
   A press shrinks a control at once and lets it spring back; a ripple
   spreads from where it was pressed. Panels slide or scale out as they came
   in instead of vanishing. Values follow miuix's spring feel. */
:root { --out: cubic-bezier(.4, 0, .9, .6); }
.iconbtn, .btn, .pill, .comp, .dev, .person .top, .node, .seg button, .titles, .link {
  -webkit-tap-highlight-color: transparent; touch-action: manipulation; }
.iconbtn, .btn, .pill, .comp, .dev, .titles, .seg button {
  transition: transform .45s var(--spring), background-color .2s, color .2s, box-shadow .2s, opacity .2s; }
.iconbtn:active, .btn:active:not(:disabled), .pill:active, .comp:active, .dev:active, .titles:active, .person .top:active, .node:active {
  transform: scale(.93); transition-duration: .08s, .1s, .1s, .1s, .1s; }
.btn:active:not(:disabled) { transform: scale(.96); }
.rippling { position: relative; overflow: hidden; isolation: isolate; }
.ripple { position: absolute; border-radius: 50%; background: currentColor; opacity: .16; pointer-events: none; z-index: -1;
  transform: scale(0); animation: ripple .6s var(--ease) forwards; }
.btn.primary .ripple { background: #fff; opacity: .25; }
@keyframes ripple { 60% { opacity: .12; } to { transform: scale(1); opacity: 0; } }
/* the tool's own gesture when it runs */
.iconbtn.pop svg { animation: pop .5s var(--spring); }
.iconbtn.pop[data-act="rotate"] svg { animation: turn .55s var(--ease); }
.iconbtn.pop[data-act="notifications"] svg { animation: swing .7s var(--ease); transform-origin: 50% 15%; }
.iconbtn.pop[data-act="switcher"] svg, .iconbtn.pop[data-act="home"] svg { animation: hop .5s var(--spring); }
@keyframes pop { 40% { transform: scale(1.22); } }
@keyframes turn { from { transform: rotate(-90deg); } }
@keyframes swing { 20% { transform: rotate(14deg); } 40% { transform: rotate(-10deg); } 60% { transform: rotate(6deg); } 80% { transform: rotate(-3deg); } }
@keyframes hop { 40% { transform: translateY(-4px) scale(1.08); } }
.iconbtn svg, .btn svg { transition: transform .3s var(--spring); }
/* recording: a ring keeps breathing out of the button */
.iconbtn.rec::after { content: ""; position: absolute; inset: 4px; border-radius: 50%; border: 2px solid var(--error); pointer-events: none;
  animation: breathe 1.6s var(--ease) infinite; }
@keyframes breathe { from { transform: scale(.7); opacity: .7; } to { transform: scale(1.25); opacity: 0; } }
.badge.bump, .pill.bump .pdot { animation: pop .45s var(--spring); }
.pill .pdot { transition: background-color .3s; }
.titles .chev { transition: transform .35s var(--spring); }
.titles[aria-expanded="true"] .chev { transform: rotate(180deg); }
/* segmented: the highlight slides to the choice */
.seg { position: relative; }
.seg::before { content: ""; position: absolute; top: 4px; bottom: 4px; border-radius: 10px; background: var(--card);
  box-shadow: 0 1px 3px rgba(0,0,0,.08); --w: calc((100% - 8px - (var(--n, 1) - 1) * 4px) / var(--n, 1));
  width: var(--w); left: calc(4px + var(--i, 0) * (var(--w) + 4px)); transition: left .45s var(--spring); }
.seg button { position: relative; z-index: 1; }
.seg button[aria-pressed="true"] { background: transparent; box-shadow: none; }
/* arrivals */
.msg:not([hidden]), .tag:not([hidden]) { animation: fade .3s var(--ease) both; }
.msg .box { animation: rise .45s var(--spring) both; }
.paircard { animation: dlg .5s var(--spring) both; }
.fp { animation: pop .5s var(--spring) both; }
/* "backwards": only until they finish. Held afterwards ("both"), they would
   pin opacity and transform, and the device list's fold couldn't fade. */
.topbar, #tools, #devices:not(.open) { animation: rise .5s var(--ease) backwards; }
#tools { animation-delay: .06s; }
@keyframes rise { from { transform: translateY(8px); opacity: 0; } }
.devlist.entering .dev { animation: rise .4s var(--ease) both; animation-delay: calc(var(--k, 0) * 35ms); }
.people .person { animation: rise .35s var(--ease) both; }
.log div { animation: fade .25s both; }
.node { transition: background-color .15s; }
/* departures */
.scrim.closing, .drawer-scrim.closing { animation: fadeout .24s var(--out) forwards; pointer-events: none; }
.scrim.closing .dialog { animation: dlgout .22s var(--out) forwards; }
.scrim.closing .sheet { animation: down .28s var(--out) forwards; }
.snack.leaving { animation: snackout .25s var(--out) forwards; }
.devices.closing { animation: to-left .28s var(--out) forwards !important; }
.side.closing { animation: to-right .28s var(--out) forwards !important; }
@keyframes fadeout { to { opacity: 0; } }
@keyframes dlgout { to { transform: scale(.94); opacity: 0; } }
@keyframes down { to { transform: translateY(100%); } }
@keyframes snackout { to { transform: translate(-50%, 16px); opacity: 0; } }
@keyframes to-left { to { transform: translateX(-100%); } }
@keyframes to-right { to { transform: translateX(100%); } }
@media (max-width: 760px) and (orientation: portrait) { .side.closing { animation: down .28s var(--out) forwards !important; } }
/* the theme changes as a cross-fade, not a flash */
.theming, .theming * { transition: background-color .35s var(--ease), color .35s var(--ease), border-color .35s, fill .35s !important; }
@media (prefers-reduced-motion: reduce) { *, *::before, *::after { animation-duration: 1ms !important; transition-duration: 1ms !important; } }
</style>
</head>
<body>
<div class="app" id="app">
  <header class="topbar">
    <img src="remote/icon.png" alt="">
    <div class="title-wrap"><button class="titles" id="title-btn" data-tip="devices"><span class="brand"><span id="name">LoopCtrl</span><svg class="chev" viewBox="0 0 24 24"><path d="M8 10l4 4 4-4"/></svg></span></button><span class="sub" id="sub"></span></div>
    <span class="sp"></span>
    <button class="pill" id="people" hidden><i class="pdot"></i><span class="long"></span><span class="short"></span></button>
    <button class="iconbtn" id="btn-rec" data-tip="record"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="7"/><circle cx="12" cy="12" r="3" fill="currentColor"/></svg><i class="badge" hidden></i></button>
    <button class="iconbtn" id="btn-tree" data-tip="tree"><svg viewBox="0 0 24 24"><path d="M4 5h6M4 12h4M10 12h10M4 19h4M10 19h10M14 5h6"/><path d="M7 5v14"/></svg></button>
    <button class="iconbtn" id="btn-settings" data-tip="settings"><svg viewBox="0 0 24 24"><path d="M4 7h10M18 7h2M4 17h4M12 17h8"/><circle cx="16" cy="7" r="2"/><circle cx="10" cy="17" r="2"/></svg></button>
    <button class="iconbtn" id="btn-full" data-tip="full"><svg viewBox="0 0 24 24"><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/></svg></button>
  </header>
  <main class="body">
    <aside class="devices card" id="devices">
      <div class="head"><b id="devices-title" data-t="devicesTitle"></b>
        <button class="iconbtn" id="devices-refresh" data-tip="refresh"><svg viewBox="0 0 24 24"><path d="M20 11a8 8 0 1 0-2.3 5.7M20 4v7h-7"/></svg></button>
        <button class="iconbtn" id="devices-close" data-tip="close"><svg viewBox="0 0 24 24"><path d="M15 6l-6 6 6 6"/></svg></button></div>
      <label class="search" id="dev-search-wrap" hidden><svg viewBox="0 0 24 24"><circle cx="11" cy="11" r="6"/><path d="M20 20l-4.5-4.5"/></svg>
        <input id="dev-filter" type="search" autocomplete="off" spellcheck="false"></label>
      <div class="devlist" id="devlist"></div>
      <button class="btn add" id="dev-add"><svg viewBox="0 0 24 24"><path d="M12 5v14M5 12h14"/></svg><span data-t="addDevice"></span></button>
    </aside>
    <section class="stage">
      <div class="screen" id="screen">
        <button class="hwbtn left" id="hw-action" data-tip="actionBtn"><i></i></button>
        <button class="hwbtn left" id="hw-volup" data-tip="volup"><i></i></button>
        <button class="hwbtn left" id="hw-voldown" data-tip="voldown"><i></i></button>
        <button class="hwbtn right" id="hw-power" data-tip="powerBtn"><i></i></button>
        <div class="fit">
          <canvas id="video"></canvas>
          <video id="mse" muted playsinline autoplay disablepictureinpicture hidden></video>
        </div>
        <canvas id="overlay"></canvas>
        <div class="ai-glow" id="ai-glow"><i class="halo"><i></i></i><i class="ring"></i></div>
        <div class="tag" id="hidden-tag" hidden></div>
        <div class="msg" id="screen-msg"><div class="box"><div class="spin"></div><span></span></div></div>
        <div class="msg paused" id="paused-msg" hidden><div class="box">
          <svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M10 9v6M14 9v6"/></svg><span></span></div></div>
      </div>
      <div class="pairpage" id="pair" hidden>
        <div class="paircard card">
          <img class="icon" src="remote/icon.png" alt="">
          <h1 id="pair-name">LoopCtrl</h1>
          <div id="pair-start" class="paircard-body">
            <p data-t="pairHint"></p>
            <button class="btn primary" id="pair-btn" data-t="pair"></button>
          </div>
          <div id="pair-wait" hidden>
            <p data-t="approve"></p>
            <div class="fp" id="pair-fp"></div>
            <div class="waiting"><div class="spin"></div><span data-t="waiting"></span></div>
          </div>
          <div class="err" id="pair-err"></div>
          <button class="link" id="key-toggle" data-t="haveKey"></button>
          <input class="keyfield" id="key-input" type="password" autocomplete="off" spellcheck="false" placeholder="64 hex" hidden>
        </div>
      </div>
    </section>
    <nav class="rail card" id="tools"></nav>
    <aside class="side card" id="tree-panel" hidden>
      <div class="head"><b data-t="tree"></b>
        <button class="iconbtn" id="tree-refresh" data-tip="refresh"><svg viewBox="0 0 24 24"><path d="M20 11a8 8 0 1 0-2.3 5.7M20 4v7h-7"/></svg></button>
        <button class="iconbtn" id="tree-close" data-tip="close"><svg viewBox="0 0 24 24"><path d="M6 6l12 12M18 6L6 18"/></svg></button>
      </div>
      <label class="search"><svg viewBox="0 0 24 24"><circle cx="11" cy="11" r="6"/><path d="M20 20l-4.5-4.5"/></svg>
        <input id="tree-filter" type="search" autocomplete="off" spellcheck="false"></label>
      <div id="tree"></div>
      <div class="foot" id="tree-foot"></div>
    </aside>
  </main>
</div>

<textarea id="kbd" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false"></textarea>
<input type="file" id="flow-file" accept="application/json,.json" hidden>
<script>
"use strict";
(() => {
// ───────────────────────────── text ─────────────────────────────
const zh = /^zh/i.test(navigator.language || "");
const T = {
  pair: ["Pair this browser", "配对此浏览器"],
  pairHint: ["The phone will ask its owner to allow this browser.", "手机上会请机主确认是否允许此浏览器。"],
  approve: ["Tap Allow on the phone if it shows this code", "手机上显示同样的代码时，请点“允许”"],
  waiting: ["Waiting for the phone…", "正在等待手机确认…"],
  haveKey: ["Use an existing key", "使用已有密钥"],
  denied: ["Declined on the phone.", "手机上拒绝了配对。"],
  busy: ["The phone is answering another request. Try again in %s s.", "手机正在处理另一个配对请求，%s 秒后再试。"],
  failed: ["Could not pair: %s", "配对失败：%s"],
  connecting: ["Connecting…", "正在连接…"],
  noVideo: ["The screen is unavailable: %s", "画面不可用：%s"],
  waitingFrame: ["Waiting for the screen…", "正在等待画面…"],
  relay: ["Relay", "中继"], direct: ["Direct", "直连"], offline: ["Offline", "未连接"],
  srcCapture: ["Screenshots", "截图"], srcBroadcast: ["Screen recording", "系统录屏"], srcDevice: ["Device stream", "设备画面"],
  home: ["Home", "主屏幕"], app: ["Open app", "打开 App"], keyboard: ["Type", "键盘输入"], wire: ["Outlines", "元素轮廓"],
  tree: ["View tree", "视图树"], full: ["Full screen", "全屏"],
  settings: ["Screen settings", "画面设置"], record: ["Record", "录制操作"], refresh: ["Refresh", "刷新"], close: ["Close", "关闭"],
  appPrompt: ["App name", "App 名称"], notFound: ["No app matches “%s”.", "没有找到“%s”。"],
  filter: ["Filter", "筛选元素"], nodes: ["%s elements", "%s 个元素"], treeErr: ["Could not read the view tree: %s", "无法读取视图树：%s"],
  quality: ["Quality", "画质"], codec: ["Codec", "编码"], theme: ["Appearance", "外观"],
  auto: ["Auto", "自动"], system: ["System", "跟随系统"], light: ["Light", "浅色"], dark: ["Dark", "深色"],
  replay: ["Replay a recording…", "回放录制…"], replayHint: ["Run the steps of a saved recording on this phone", "在这台手机上依次执行保存的录制步骤"],
  done: ["Done", "完成"],
  more: ["More", "更多"],
  sort: ["Sort buttons", "排序按钮"],
  sortHint: ["Tap ↑ ↓ to move a button. The first five stay on the bar; the rest go to More.", "点 ↑ ↓ 调整顺序。前 5 个常驻工具栏，其余进「更多」。"],
  sortCut: ["Below goes into “More”", "以下收入「更多」"],
  moveUp: ["Move up", "上移"], moveDown: ["Move down", "下移"], reset: ["Reset", "恢复默认"],
  reorder: ["Reorder", "排序"],
  reorderHint: ["Drag a row to move it. The first five stay on the bar; More takes the last slot.", "拖动一行调整顺序。前五个常驻功能条，「更多」占最后一格。"],
  resetOrder: ["Reset", "恢复默认"],
  keepAwake: ["Keep awake", "保持唤醒"], off: ["Off", "关闭"],
  clipboard: ["Clipboard", "剪贴板"],
  clipboardHint: ["Send text to the phone, or read what it copied (the phone briefly shows LoopCtrl)", "把文字发到手机，或读取手机复制的内容（手机会短暂切到 LoopCtrl）"],
  clipboardPlaceholder: ["Text to put on the phone's clipboard", "要放进手机剪贴板的文字"],
  sendToPhone: ["Send to phone", "发到手机"], readPhone: ["Read from phone", "读取手机"],
  copiedToPhone: ["Copied to the phone's clipboard", "已复制到手机剪贴板"],
  readFromPhone: ["Read %s characters from the phone", "已读取手机剪贴板 %s 个字符"],
  systemShot: ["System screenshot", "系统截图"],
  systemShotHint: ["Ask iOS to take a screenshot (saved to Photos)", "让 iOS 截图并存入相册"],
  systemShotSent: ["Screenshot requested — check Photos", "已请求截图，请在相册确认"],
  volup: ["Volume up", "音量+"], voldown: ["Volume down", "音量-"],
  powerBtn: ["Power button (tap: sleep/wake, hold: Siri)", "电源键（点按息屏/亮屏，长按唤醒 Siri）"],
  actionBtn: ["Action button", "操作按钮"],
  power: ["Power", "电源键"], action: ["Action button", "操作按钮"],
  paused: ["The phone's owner paused remote control.\nNothing is visible or sent until they resume it on the phone.",
           "机主已在手机上暂停远程控制。\n在机主继续之前，看不到画面，也无法操作。"],
  hiddenTag: ["This screen blocks capture · showing outlines", "此画面禁止截屏 · 显示元素轮廓"],
  pausedPill: ["Paused by owner", "机主已暂停"],
  switcher: ["App switcher", "多任务"], rotate: ["Rotate", "旋转屏幕"],
  notifications: ["Notification Center", "通知中心"], controls: ["Control Center", "控制中心"],
  operatingN: ["%s operating", "%s 人在操控"], watchingN: ["%s watching", "%s 人在查看"],
  people: ["Watching and operating", "查看与操控"], you: ["You", "你"], agent: ["Agent", "智能体"],
  operatingNow: ["Operating · %s actions", "正在操控 · %s 次操作"], watchingNow: ["Watching · %s actions", "在查看 · %s 次操作"],
  gone: ["Left · %s actions", "已离开 · %s 次操作"], noActions: ["No actions yet", "还没有操作"],
  o_failed: ["failed", "失败"], o_unknown: ["unknown", "结果未知"], o_queued: ["timed out", "排队超时"], o_sent: ["sending", "发送中"],
  labels: ["Buttons", "按钮样式"], icons: ["Icons", "图标"], words: ["Text", "文字"], both: ["Icons and text", "图标+文字"],
  guideAgain: ["Show the guide again", "重新查看引导"], guideHint: ["A short tour of the controls", "快速了解各个按钮的作用"],
  next: ["Next", "下一步"], skip: ["Skip", "跳过"], gotIt: ["Start", "开始使用"],
  g1t: ["Drive the phone here", "在这里操作手机"],
  g1d: ["Click to tap, drag to swipe, hold to long-press. Scroll with the wheel; hold Option (Alt) while dragging to pinch. Typing goes straight to the phone.",
        "单击是点按，拖动是滑动，按住不放是长按。滚轮可以滚动；按住 Option（Alt）拖动是双指缩放。直接打字就会输入到手机上。"],
  g1m: ["Tap, swipe and hold as on the phone itself; pinch with two fingers.", "像在手机上一样点按、滑动和长按，双指捏合可以缩放。"],
  g2t: ["Buttons", "常用按键"], g2: ["The phone's buttons and a few tools:", "手机的按键和几个常用工具："],
  g3t: ["Connection", "连接状态"],
  g3: ["How you're connected, the codec, frame rate and delay. On the right: how many are watching and operating — open it for everyone's actions.",
       "这里是连接方式、编码、帧率和延迟。右侧显示有几人在查看和操控，点开可以看每个人的操作记录。"],
  g4t: ["Record and replay", "录制与回放"], g4: ["Record what you do, then replay it or download it as a file.", "录下你的操作，之后可以回放，或者下载成文件。"],
  g5t: ["View tree", "视图树"], g5: ["Lists the elements on screen. Point at one to find it on the screen; choose it to tap it.", "列出屏幕上的元素。指向一个元素会在画面上标出它，点一下就会点按它。"],
  g6t: ["Settings", "画面设置"], g6: ["Quality, codec, appearance and button style. The guide is here too.", "画质、编码、外观和按钮样式都在这里，也可以在这里重新查看引导。"],
  unknownOutcome: ["%s may or may not have happened. It wasn't sent again.", "%s 的结果未知，已停止，未重复发送。"],
  failedAction: ["%s failed: %s", "%s 失败：%s"],
  recSaved: ["Recorded %s steps", "已录制 %s 步"], recEmpty: ["Nothing was recorded.", "没有录到任何操作。"],
  download: ["Download", "下载"], discard: ["Discard", "丢弃"], play: ["Replay", "回放"],
  replaying: ["Replaying %s/%s", "正在回放 %s/%s"], replayDone: ["Replay finished", "回放完成"], stop: ["Stop", "停止"],
  badFlow: ["That file isn't a LoopCtrl recording.", "这不是 LoopCtrl 的录制文件。"],
  devices: ["Devices", "切换设备"], devicesTitle: ["Devices", "设备"], addDevice: ["Add a device", "添加设备"],
  addHint: ["Paste a control URL, IP(:port) or relay slug.", "输入控制页网址、IP(:端口) 或中继标识。"],
  badUrl: ["That isn't a web address.", "这不是一个网址。"], devOn: ["Online", "在线"], devOff: ["Offline", "离线"],
  devUnreachable: ["That phone isn't reachable from here.", "从这里连不上这台手机。"],
  devOpen: ["Tap to open", "点击连接"], devThis: ["This phone", "当前"], remove: ["Remove", "移除"], add: ["Add", "添加"],
  devNamePlaceholder: ["Alias (optional)", "备注名称（选填）"],
  devAddrPlaceholder: ["https://…/remote or 192.168.x.x:8300", "https://…/remote 或 192.168.x.x:8300"],
  devManage: ["Manage device", "设备管理"], devSave: ["Save", "保存"],
  devPin: ["Pin to top", "置顶设备"], devUnpin: ["Unpin", "取消置顶"],
  devNewTab: ["Open in new tab", "新标签页打开"], devCopyUrl: ["Copy address", "复制地址"],
  devFilter: ["Search devices", "搜索设备"], devNoMatch: ["No matching devices", "没有匹配的设备"],
  g7t: ["Your phones", "多台手机"],
  g7: ["Every phone you've opened here is listed, with whether it's online: choose one to switch to it. In a narrow window, tap the phone's name.",
       "在这里打开过的手机都会列出来，并显示是否在线，点一下就能切换。窗口较窄时，点左上角的手机名称打开列表。"],
  phoneOffline: ["The phone isn't connected. Waiting for it…", "手机未连接，正在等待它上线…"],
  pageUpdated: ["A newer control page is ready.", "控制页已更新。"], reload: ["Reload", "刷新"],
  hevcGeometry: ["H.265 is drawn wrong in this browser: switched to H.264.", "此浏览器的 H.265 画面显示不正确，已改用 H.264。"],
  copyDiag: ["Copy diagnostics", "复制诊断信息"], copyDiagHint: ["What this page saw of the stream, to send to the developer", "本页的画面与连接情况，可发给开发者排查问题"],
  copied: ["Copied", "已复制"],
  hevcFallback: ["H.265 keeps stalling in this browser: switched to H.264.", "此浏览器的 H.265 解码多次卡住，已改用 H.264。"],
};
const t = (k, ...a) => { let s = (T[k] || [k])[zh ? 1 : 0] || (T[k] || [k])[0]; for (const v of a) s = s.replace("%s", v); return s; };
document.documentElement.lang = zh ? "zh" : "en";
for (const el of document.querySelectorAll("[data-t]")) el.textContent = t(el.dataset.t);
for (const el of document.querySelectorAll("[data-tip]")) { el.title = t(el.dataset.tip); el.setAttribute("aria-label", el.title); }
const $ = (id) => document.getElementById(id);
$("tree-filter").placeholder = t("filter");
$("dev-filter").placeholder = t("devFilter");

// ───────────────────────────── settings ─────────────────────────────
const prefs = {
  get(k) { try { return localStorage.getItem("loopctrl." + k); } catch (_) { return null; } },
  set(k, v) { try { localStorage.setItem("loopctrl." + k, v); } catch (_) {} },
};
const settings = {
  quality: prefs.get("quality") || "",   // filled in at start, once we know relay or direct
  codec: prefs.get("codec") || "auto",
  theme: prefs.get("theme") || "system",
  // Seconds of keep-awake, kept as the segmented control's value.
  keepAwake: prefs.get("keepAwake") || "0",
  // Words beside the icons where there is room for them.
  labels: prefs.get("labels") || (matchMedia("(pointer: fine) and (min-width: 900px)").matches ? "both" : "icon"),
};
function applyTheme() {
  const root = document.documentElement;
  if (document.body) {
    root.classList.add("theming");
    clearTimeout(applyTheme.timer);
    applyTheme.timer = setTimeout(() => root.classList.remove("theming"), 450);
  }
  if (settings.theme === "light" || settings.theme === "dark") root.dataset.theme = settings.theme;
  else delete root.dataset.theme;
}
applyTheme();

// ───────────────────────────── bytes ─────────────────────────────
const enc = new TextEncoder(), dec = new TextDecoder();
const hex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
const unhex = (s) => { const o = new Uint8Array(s.length >> 1); for (let i = 0; i < o.length; i++) o[i] = parseInt(s.substr(i * 2, 2), 16); return o; };
const cat = (...parts) => { let n = 0; for (const p of parts) n += p.length; const o = new Uint8Array(n); let i = 0; for (const p of parts) { o.set(p, i); i += p.length; } return o; };
const b64 = (b) => { let s = ""; for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode.apply(null, b.subarray(i, i + 0x8000)); return btoa(s); };
const unb64 = (s) => { const r = atob(s), o = new Uint8Array(r.length); for (let i = 0; i < r.length; i++) o[i] = r.charCodeAt(i); return o; };
const random = (n) => crypto.getRandomValues(new Uint8Array(n));
const be64 = (v) => { const o = new Uint8Array(8), d = new DataView(o.buffer); d.setUint32(0, Math.floor(v / 4294967296)); d.setUint32(4, v >>> 0); return o; };
const be32 = (v) => { const o = new Uint8Array(4); new DataView(o.buffer).setUint32(0, v); return o; };
const SUBTLE = (window.isSecureContext && crypto.subtle) ? crypto.subtle : null;

// ───────────────────────────── SHA-256 / HMAC ─────────────────────────────
// Plain JavaScript on purpose: it works on http:// pages, and the request
// cipher is one HMAC per 32 bytes, far cheaper here than an async WebCrypto
// call each time.
const K256 = new Int32Array([
  0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,
  0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
  0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,
  0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
  0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,
  0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]);
const W = new Int32Array(64);
function compress(h, b, o) {
  for (let i = 0; i < 16; i++) W[i] = (b[o + i * 4] << 24) | (b[o + i * 4 + 1] << 16) | (b[o + i * 4 + 2] << 8) | b[o + i * 4 + 3];
  for (let i = 16; i < 64; i++) {
    const x = W[i - 15], y = W[i - 2];
    W[i] = (((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3)) + W[i - 7] +
           (((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10)) + W[i - 16] | 0;
  }
  let a = h[0], c1 = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], k = h[7];
  for (let i = 0; i < 64; i++) {
    const t1 = k + (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) + ((e & f) ^ (~e & g)) + K256[i] + W[i] | 0;
    const t2 = (((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) + ((a & c1) ^ (a & c) ^ (c1 & c)) | 0;
    k = g; g = f; f = e; e = d + t1 | 0; d = c; c = c1; c1 = a; a = t1 + t2 | 0;
  }
  h[0] = h[0] + a | 0; h[1] = h[1] + c1 | 0; h[2] = h[2] + c | 0; h[3] = h[3] + d | 0;
  h[4] = h[4] + e | 0; h[5] = h[5] + f | 0; h[6] = h[6] + g | 0; h[7] = h[7] + k | 0;
}
const IV = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
// state after `prefix` (whole 64-byte blocks), then the rest of `msg`
function shaFrom(state, done, msg) {
  const h = Int32Array.from(state);
  const total = done + msg.length, full = msg.length & ~63;
  for (let o = 0; o < full; o += 64) compress(h, msg, o);
  const tail = new Uint8Array(((msg.length - full + 9 + 63) >> 6) << 6);
  tail.set(msg.subarray(full)); tail[msg.length - full] = 0x80;
  const dv = new DataView(tail.buffer), bits = total * 8;
  dv.setUint32(tail.length - 8, Math.floor(bits / 4294967296)); dv.setUint32(tail.length - 4, bits >>> 0);
  for (let o = 0; o < tail.length; o += 64) compress(h, tail, o);
  const out = new Uint8Array(32), ov = new DataView(out.buffer);
  for (let i = 0; i < 8; i++) ov.setInt32(i * 4, h[i]);
  return out;
}
const sha256 = (m) => shaFrom(IV, 0, m);
// HMAC with the key's pads absorbed once, for the many blocks of a keystream
function hmacKey(key) {
  if (key.length > 64) key = sha256(key);
  const ip = new Uint8Array(64).fill(0x36), op = new Uint8Array(64).fill(0x5c);
  for (let i = 0; i < key.length; i++) { ip[i] ^= key[i]; op[i] ^= key[i]; }
  const hi = Int32Array.from(IV), ho = Int32Array.from(IV);
  compress(hi, ip, 0); compress(ho, op, 0);
  return (msg) => shaFrom(ho, 64, shaFrom(hi, 64, msg));
}
const hmac = (key, msg) => hmacKey(key)(msg);
function keystreamXor(key, nonce, data) {
  const mac = hmacKey(key), out = new Uint8Array(data.length);
  for (let i = 0, n = 0; i < data.length; i += 32, n++) {
    const block = mac(cat(nonce, be32(n)));
    for (let j = 0; j < 32 && i + j < data.length; j++) out[i + j] = data[i + j] ^ block[j];
  }
  return out;
}

// ───────────────────────────── X25519 ─────────────────────────────
// RFC 7748, with BigInt, for browsers without WebCrypto X25519. Only used
// once, while pairing.
const P = 2n ** 255n - 19n;
const mod = (a) => { a %= P; return a < 0n ? a + P : a; };
const pow = (b, e) => { let r = 1n; b = mod(b); while (e > 0n) { if (e & 1n) r = mod(r * b); b = mod(b * b); e >>= 1n; } return r; };
const leToInt = (b) => { let r = 0n; for (let i = b.length - 1; i >= 0; i--) r = (r << 8n) | BigInt(b[i]); return r; };
const intToLe = (n) => { const o = new Uint8Array(32); for (let i = 0; i < 32; i++) { o[i] = Number(n & 255n); n >>= 8n; } return o; };
function x25519(k, u) {
  const s = k.slice(); s[0] &= 248; s[31] &= 127; s[31] |= 64;
  const kn = leToInt(s), x1 = leToInt(u) & ((1n << 255n) - 1n);
  let x2 = 1n, z2 = 0n, x3 = x1, z3 = 1n, swap = 0n;
  for (let i = 254n; i >= 0n; i--) {
    const bit = (kn >> i) & 1n;
    if (swap ^ bit) { [x2, x3] = [x3, x2]; [z2, z3] = [z3, z2]; }
    swap = bit;
    const A = mod(x2 + z2), AA = mod(A * A), B = mod(x2 - z2), BB = mod(B * B), E = mod(AA - BB);
    const C = mod(x3 + z3), D = mod(x3 - z3), DA = mod(D * A), CB = mod(C * B);
    x3 = mod((DA + CB) ** 2n); z3 = mod(x1 * mod((DA - CB) ** 2n));
    x2 = mod(AA * BB); z2 = mod(E * (AA + 121665n * E));
  }
  if (swap) { [x2, x3] = [x3, x2]; [z2, z3] = [z3, z2]; }
  return intToLe(mod(x2 * pow(z2, P - 2n)));
}
async function ephemeralKey() {
  if (SUBTLE) {
    try {
      const kp = await SUBTLE.generateKey({ name: "X25519" }, true, ["deriveBits"]);
      return {
        pub: new Uint8Array(await SUBTLE.exportKey("raw", kp.publicKey)),
        shared: async (peer) => new Uint8Array(await SUBTLE.deriveBits(
          { name: "X25519", public: await SUBTLE.importKey("raw", peer, { name: "X25519" }, false, []) }, kp.privateKey, 256)),
      };
    } catch (_) { /* no X25519 in this browser */ }
  }
  const priv = random(32), base = new Uint8Array(32); base[0] = 9;
  return { pub: x25519(priv, base), shared: async (peer) => x25519(priv, peer) };
}

// ───────────────────────────── device and key ─────────────────────────────
let device = { id: "", name: "" };
let key = null, tok = "";        // the 32-byte pairing key and its id
let clockSkew = 0;               // server minus local, seconds
// The phone this page is showing, which is not always the one in the address
// bar: a device in the list switches in place (see switchDevice). Every
// request, stream and stored key follows this, not location.
let activeURL = location.href.split("#")[0].split("?")[0];
let activeBase = new URL("./", location.href).href;
const activeHost = () => new URL(activeBase).host;
const storeName = () => "loopctrl.key." + (device.id || activeHost());
const store = {
  get(k) { try { return localStorage.getItem(k); } catch (_) { return null; } },
  set(k, v) { try { localStorage.setItem(k, v); } catch (_) {} },
  del(k) { try { localStorage.removeItem(k); } catch (_) {} },
};
function useKey(hexKey) {
  key = unhex(hexKey);
  tok = hex(sha256(key).subarray(0, 4));
}

class AuthError extends Error {}

// One sealed JSON-RPC call (protocol v1, see /skill).
let lastRTT = 0;
// A request on a connection that died quietly would wait forever, and with
// it everything queued behind it (acknowledgements, the next stream ticket).
// Give up after a while: the retry gets a fresh connection.
const RPC_TIMEOUT = { stream_ack: 4000, stream_ticket: 8000 };
// The direct path: a page that came through the relay talks to the phone on
// the LAN when both are on one (Chrome and Edge ask once to allow the local
// network; other browsers refuse an http address from an https page, and the
// relay carries on). apiBase is "" for this page's own origin.
let apiBase = "";
const LAN_FETCH = { targetAddressSpace: "local" };
const via = (base) => base && location.protocol === "https:" && base.startsWith("http://") ? LAN_FETCH : {};
async function rpc(method, params = {}, retry = true, base = "") {
  if (!key) throw new AuthError("not paired");
  const target = base || apiBase || activeBase;
  const nonce = random(16), ts = Math.floor(Date.now() / 1000 + clockSkew);
  const body = enc.encode(JSON.stringify({ jsonrpc: "2.0", id: Date.now(), method, params }));
  const ct = keystreamXor(hmac(key, cat(enc.encode("loopctrl-v1|enc-req"), nonce)), nonce, body);
  const kMac = hmac(key, cat(enc.encode("loopctrl-v1|mac"), nonce));
  const tag = hmac(kMac, cat(enc.encode("v1"), unhex(tok), be64(ts), nonce, ct));
  const started = performance.now();
  const limit = RPC_TIMEOUT[method] || (method === "wait" ? 1000 * Number(params.timeout || params.duration || 10) + 20000 : 20000);
  const abort = new AbortController(), timer = setTimeout(() => abort.abort(), limit);
  let r, j;
  try {
    r = await fetch(target + "rpc", { method: "POST", headers: { "Content-Type": "application/json" }, signal: abort.signal,
      body: JSON.stringify({ v: 1, tok, ts, nonce: hex(nonce), ct: b64(ct), tag: hex(tag) }), ...via(target) });
    j = await r.json().catch(() => ({}));
  } catch (e) {
    // The LAN went away under us: the relay from now on.
    if (apiBase && target === apiBase) dropDirect("rpc: " + (e.message || e));
    throw new Error(abort.signal.aborted ? "no answer from the phone" : (e.message || String(e)));
  } finally { clearTimeout(timer); }
  lastRTT = performance.now() - started;
  if (r.status === 401) {
    const e = j.error || {};
    if (e.code === "ts_skew" && e.server_ts && retry) {
      clockSkew = e.server_ts - Date.now() / 1000;
      return rpc(method, params, false, base);
    }
    throw new AuthError(e.message || "key rejected");
  }
  if (!j.ct || !j.tag) throw new Error((j.error && j.error.message) || ("HTTP " + r.status));
  const rct = unb64(j.ct);
  const want = hex(hmac(kMac, cat(enc.encode("resp"), nonce, rct)));
  if (want !== j.tag) throw new Error("reply failed verification");
  const out = JSON.parse(dec.decode(keystreamXor(hmac(key, cat(enc.encode("loopctrl-v1|enc-resp"), nonce)), nonce, rct)));
  if (out.error) {
    const e = new Error(out.error.message || "error " + out.error.code);
    e.code = out.error.code; e.data = out.error.data || {};
    throw e;
  }
  // Gesture replies name the channel they used; keep the status line live.
  if (out.result && out.result.backend) noteBackend(out.result.backend);
  return out.result || {};
}

async function pair() {
  const eph = await ephemeralKey();
  $("pair-fp").textContent = hex(sha256(eph.pub)).slice(0, 8).toUpperCase().replace(/(.{4})/, "$1 ");
  show("pair-wait");
  const ua = navigator.userAgent;
  const browser = /Edg\//.test(ua) ? "Edge" : /Chrome\//.test(ua) ? "Chrome" : /Firefox\//.test(ua) ? "Firefox" : /Safari\//.test(ua) ? "Safari" : "Browser";
  const os = /iPhone|iPad/.test(ua) ? "iOS" : /Android/.test(ua) ? "Android" : /Mac/.test(ua) ? "Mac" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "";
  const r = await fetch(activeBase + "pair", { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ client_name: browser + (os ? " · " + os : ""), pub: b64(eph.pub) }) });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) {
    const e = j.error || {};
    if (e.code === "pair_denied") throw new Error(t("denied"));
    if (r.status === 429) throw new Error(t("busy", e.retry_after || 30));
    throw new Error(t("failed", e.message || e.code || r.status));
  }
  const devPub = unb64(j.pub);
  const kWrap = hmac(await eph.shared(devPub), cat(enc.encode("loopctrl-pair"), eph.pub, devPub));
  const pad = hmac(kWrap, enc.encode("loopctrl-wrap"));
  const k = unhex(j.token_ct).map((b, i) => b ^ pad[i]);
  store.set(storeName(), hex(k));
  useKey(hex(k));
}

// ───────────────────────────── screen ─────────────────────────────
const screenEl = $("screen"), videoCanvas = $("video"), mse = $("mse"), overlay = $("overlay");
const fitEl = screenEl.querySelector(".fit");
const octx = overlay.getContext("2d");
let points = { w: 0, h: 0 };               // tap space of the current frame
let decoded = 0, shownAt = 0;

function setMessage(text, spinning = true) {
  const m = $("screen-msg");
  m.hidden = !text;
  if (text) { m.querySelector("span").textContent = text; m.querySelector(".spin").hidden = !spinning; }
}

// WebCodecs: lowest latency; only in secure contexts.
class CodecPlayer {
  static ok() { return typeof VideoDecoder === "function" && window.isSecureContext; }
  constructor() { this.ctx = videoCanvas.getContext("2d"); this.decoder = null; this.needKey = true; this.conf = null; this.waiting = 0; this.shown = 0; }
  presented() { return this.shown; }
  async configure(cfg) {
    this.close();
    const conf = { codec: cfg.codec, description: unb64(cfg.description), optimizeForLatency: true };
    const support = await VideoDecoder.isConfigSupported(conf).catch(() => ({ supported: false }));
    if (!support.supported) throw new Error("unsupported codec " + cfg.codec);
    videoCanvas.width = cfg.width; videoCanvas.height = cfg.height;
    videoCanvas.hidden = false; mse.hidden = true;
    this.conf = conf;
    this.size = { w: cfg.width, h: cfg.height };
    this.start();
  }
  // A decoder that fails is closed for good: start a new one, from a keyframe.
  start() {
    this.waiting = 0;
    this.decoder = new VideoDecoder({
      output: (f) => {
        this.waiting = 0;
        checkGeometry(f, this.size, this.conf.codec);
        this.ctx.drawImage(f, 0, 0, videoCanvas.width, videoCanvas.height);
        f.close();
        this.shown++;
        frameShown();
      },
      error: (e) => { note("decoder error", (e && e.message) || ""); this.decoder = null; this.needKey = true; askKeyframe(); },
    });
    this.decoder.configure(this.conf);
    this.needKey = true;
  }
  // Fed for 2 s with nothing out and no error either: a decoder that hung
  // (seen with hardware H.265). Start over from a keyframe.
  check() {
    if (!this.decoder || !this.waiting || performance.now() - this.waiting < 2000) return;
    try { this.decoder.close(); } catch (_) {}
    this.decoder = null; this.needKey = true; this.waiting = 0;
    askKeyframe();
    decoderStalled(this.conf && this.conf.codec);
  }
  frame(keyframe, ts, data) {
    this.check();
    if (!this.decoder && this.conf) this.start();
    const d = this.decoder;
    if (!d || d.state !== "configured") return;
    if (!keyframe && (this.needKey || d.decodeQueueSize > 3)) {
      if (!this.needKey) askKeyframe();
      this.needKey = true;
      return;
    }
    this.needKey = false;
    if (!this.waiting) this.waiting = performance.now();
    try { d.decode(new EncodedVideoChunk({ type: keyframe ? "key" : "delta", timestamp: ts, data })); }
    catch (_) { this.decoder = null; this.needKey = true; askKeyframe(); }
  }
  close() { if (this.decoder && this.decoder.state !== "closed") this.decoder.close(); this.decoder = null; }
}

// Media Source Extensions, for http:// pages: each frame wrapped in
// fragmented MP4, played at a fixed pace and kept at the live edge.
class MsePlayer {
  static ok() { return !!(window.ManagedMediaSource || window.MediaSource); }
  constructor() { this.queue = []; this.sb = null; this.seq = 1; this.time = 0; this.needKey = true; }
  // What the video element painted, not what was handed to it: a media
  // element that errs or stalls keeps taking data and shows none of it.
  presented() {
    const q = mse.getVideoPlaybackQuality ? mse.getVideoPlaybackQuality() : null;
    return q ? q.totalVideoFrames : decoded;
  }
  configure(cfg) {
    this.close();
    const MS = window.ManagedMediaSource || window.MediaSource;
    const type = 'video/mp4; codecs="' + cfg.codec + '"';
    if (!MS.isTypeSupported(type)) throw new Error("unsupported codec " + cfg.codec);
    this.ms = new MS();
    mse.disableRemotePlayback = true;
    mse.src = URL.createObjectURL(this.ms);
    this.queue = [mp4Init(cfg)]; this.seq = 1; this.time = 0; this.needKey = true;
    this.ms.addEventListener("sourceopen", () => {
      this.sb = this.ms.addSourceBuffer(type);
      this.sb.mode = "segments";
      this.sb.addEventListener("updateend", () => this.pump());
      this.pump();
    }, { once: true });
    mse.hidden = false; videoCanvas.hidden = true;
    mse.play().catch(() => {});
  }
  frame(keyframe, ts, data) {
    if (!keyframe && (this.needKey || this.queue.length > 4)) {
      if (!this.needKey) askKeyframe();
      this.needKey = true;
      return;
    }
    this.needKey = false;
    this.queue.push(mp4Fragment(this.seq++, this.time, keyframe, data));
    this.time += 1500;   // 1/60 s at 90 kHz
    this.pump();
    frameShown();
  }
  pump() {
    const sb = this.sb;
    if (!sb || sb.updating || !this.queue.length) return;
    try { sb.appendBuffer(this.queue.shift()); } catch (_) { this.needKey = true; askKeyframe(); return; }
    const b = mse.buffered;
    if (b.length) {
      const end = b.end(b.length - 1);
      if (end - mse.currentTime > 0.2) mse.currentTime = Math.max(b.start(b.length - 1), end - 0.04);
      if (mse.currentTime - b.start(0) > 20 && !sb.updating) { try { sb.remove(0, mse.currentTime - 10); } catch (_) {} }
    }
    if (mse.paused) mse.play().catch(() => {});
  }
  close() {
    this.sb = null; this.queue = [];
    if (this.ms) { try { URL.revokeObjectURL(mse.src); } catch (_) {} this.ms = null; }
  }
}

function box(type, ...parts) {
  const body = cat(...parts), o = new Uint8Array(8 + body.length), d = new DataView(o.buffer);
  d.setUint32(0, o.length); o.set(enc.encode(type), 4); o.set(body, 8); return o;
}
const u8 = (...v) => new Uint8Array(v);
const u16 = (v) => u8(v >> 8 & 255, v & 255);
const u32 = (v) => be32(v >>> 0);
const zeros = (n) => new Uint8Array(n);
const MATRIX = cat(u32(0x10000), u32(0), u32(0), u32(0), u32(0x10000), u32(0), u32(0), u32(0), u32(0x40000000));
function mp4Init(cfg) {
  const desc = unb64(cfg.description), w = cfg.width, h = cfg.height, hevc = /^(hvc1|hev1)/.test(cfg.codec);
  const avc1 = box(hevc ? "hvc1" : "avc1", zeros(6), u16(1), zeros(16), u16(w), u16(h), u32(0x480000), u32(0x480000), u32(0), u16(1),
    zeros(32), u16(0x18), u16(0xffff), box(hevc ? "hvcC" : "avcC", desc));
  const stbl = box("stbl", box("stsd", u32(0), u32(1), avc1), box("stts", u32(0), u32(0)), box("stsc", u32(0), u32(0)),
    box("stsz", u32(0), u32(0), u32(0)), box("stco", u32(0), u32(0)));
  const minf = box("minf", box("vmhd", u32(1), zeros(8)), box("dinf", box("dref", u32(0), u32(1), box("url ", u32(1)))), stbl);
  const mdia = box("mdia", box("mdhd", u32(0), u32(0), u32(0), u32(90000), u32(0), u16(0x55c4), u16(0)),
    box("hdlr", u32(0), u32(0), enc.encode("vide"), zeros(12), enc.encode("LoopCtrl\0")), minf);
  const trak = box("trak", box("tkhd", u32(3), u32(0), u32(0), u32(1), u32(0), u32(0), zeros(8), u16(0), u16(0), u16(0), u16(0),
    MATRIX, u32(w << 16), u32(h << 16)), mdia);
  const moov = box("moov", box("mvhd", u32(0), u32(0), u32(0), u32(1000), u32(0), u32(0x10000), u16(0x100), zeros(10), MATRIX, zeros(24), u32(2)),
    trak, box("mvex", box("trex", u32(0), u32(1), u32(1), u32(0), u32(0), u32(0))));
  return cat(box("ftyp", enc.encode("isom"), u32(0x200), enc.encode("isomiso6avc1mp41")), moov);
}
function mp4Fragment(seq, time, keyframe, data) {
  const trun = (offset) => box("trun", u32(0x000701), u32(1), u32(offset), u32(1500), u32(data.length), u32(keyframe ? 0x02000000 : 0x01010000));
  const traf = (offset) => box("traf", box("tfhd", u32(0x020000), u32(1)), box("tfdt", u32(0x01000000), be64(time)), trun(offset));
  const size = box("moof", box("mfhd", u32(0), u32(seq)), traf(0)).length;
  return cat(box("moof", box("mfhd", u32(0), u32(seq)), traf(size + 8)), box("mdat", data));
}

function frameShown() {
  decoded++;
  if (!shownAt) { shownAt = performance.now(); setMessage(""); }
}

// The stream: framed messages, sealed when the page has WebCrypto.
let streamAbort = null, player = null, streamGen = 0;
// H.265 when this browser decodes it (and the user left the choice on Auto).
const HEVC_PROBE = "hvc1.1.6.L123.B0";
let hevcOK = null;
async function canHevc() {
  if (hevcOK !== null) return hevcOK;
  hevcOK = false;
  // Edge on Windows decoded the stream's H.265 into a wrong picture (see
  // checkGeometry). Auto stays on H.264 there; H.265 can still be chosen.
  if (/Windows/.test(navigator.userAgent)) return false;
  if (Date.now() - Number(prefs.get("hevcStalled") || 0) < 86400000) return false;
  try {
    if (CodecPlayer.ok()) hevcOK = (await VideoDecoder.isConfigSupported({ codec: HEVC_PROBE })).supported === true;
    if (!hevcOK && MsePlayer.ok()) hevcOK = (window.ManagedMediaSource || window.MediaSource).isTypeSupported('video/mp4; codecs="' + HEVC_PROBE + '"');
  } catch (_) {}
  return hevcOK;
}
async function wantedCodec() {
  const c = settings.codec;
  if (c === "h264") return "h264";
  if (c === "hevc") return "hevc";
  return (await canHevc()) ? "hevc" : "h264";
}
// What the page saw of the stream, for "Copy diagnostics" in the settings.
const diag = { events: [] };
function note(what, detail) {
  diag.events.push([new Date().toISOString().slice(11, 19), what, detail]);
  if (diag.events.length > 80) diag.events.shift();
}
// A decoder that hangs again and again on H.265 (some browsers' hardware
// decoders do): with the codec on Auto, use H.264 in this browser for a day.
let stalls = [];
function decoderStalled(codec) {
  const now = performance.now();
  note("decoder stalled", codec);
  stalls = stalls.filter((at) => now - at < 60000).concat(now);
  if (stalls.length < 2) return;
  stalls = [];
  dropHevc(codec, "hevcFallback");
}
function dropHevc(codec, message) {
  if (!/^(hvc1|hev1)/.test(codec || "") || settings.codec !== "auto") return;
  hevcOK = false;
  prefs.set("hevcStalled", String(Date.now()));
  note("switched to H.264", message);
  snack(t(message));
  if (player) player.close();
  player = null;
  runStream();
}
// A decoded frame whose size isn't what the phone sent: the decoder read the
// stream wrong (seen with H.265 in Edge on Windows: the top half of the
// screen stretched over all of it). Three in a row on H.265: use H.264.
let geometryOff = 0;
function checkGeometry(f, size, codec) {
  const vr = f.visibleRect || { x: 0, y: 0, width: f.displayWidth, height: f.displayHeight };
  const near = (a, b) => Math.abs(a - b) <= 16;
  const ok = near(vr.width, size.w) && near(vr.height, size.h) && near(f.displayWidth, size.w) && near(f.displayHeight, size.h);
  diag.frame = { codec, sent: [size.w, size.h], coded: [f.codedWidth, f.codedHeight],
                 visible: [vr.x, vr.y, vr.width, vr.height], display: [f.displayWidth, f.displayHeight] };
  if (ok) { geometryOff = 0; return; }
  if (geometryOff++ === 0) note("frame size differs", JSON.stringify(diag.frame));
  if (geometryOff === 3) dropHevc(codec, "hevcGeometry");
}
// Acknowledgements: the newest frame received, a few times a second, with
// how much later than the quickest frame lately it arrived. That difference
// is the queue on the way here, whatever the clocks say and however slow the
// acknowledgement's own trip, so the phone can keep it short.
let viewerId = "", newestTs = 0, ackedTs = 0, acksInFlight = 0, queueMs = 0, keyWanted = false;
let arrivals = [];   // [local ms, arrival minus frame ts]
function noteArrival(ts) {
  const now = performance.timeOrigin + performance.now(), lag = now - ts / 1000;
  arrivals.push([now, lag]);
  while (arrivals.length && now - arrivals[0][0] > 10000) arrivals.shift();
  let base = lag;
  for (const a of arrivals) if (a[1] < base) base = a[1];
  queueMs = lag - base;
  newestTs = ts;
}
// Not waiting for the answer: it comes back up the same link as the video,
// so on a congested link it would arrive late exactly when it matters most.
async function sendAck() {
  if (!viewerId || acksInFlight >= 4 || (newestTs <= ackedTs && !keyWanted) || !key) return;
  const ts = newestTs, params = { viewer: viewerId, ts, queue_ms: Math.round(queueMs) };
  if (keyWanted) params.key = true;
  ackedTs = ts; keyWanted = false;
  acksInFlight++;
  try { await rpc("stream_ack", params); } catch (_) { if (params.key) keyWanted = true; }
  acksInFlight--;
}
setInterval(sendAck, 150);
// The decoder dropped frames or failed and shows nothing new until a
// keyframe: say so now. The phone makes keyframes only when asked or when the
// screen changes, so on a still screen nobody else would.
function askKeyframe() { keyWanted = true; sendAck(); }
// The phone sends at least its state every few seconds, even on a still
// screen: a stream silent for longer (or one that never got going) died
// quietly, in a relay or network drop the browser didn't notice. Start anew.
let lastMessageAt = 0;
setInterval(() => {
  if (streamAbort && lastMessageAt && performance.now() - lastMessageAt > 10000 && !document.hidden) {
    lastMessageAt = 0;
    note("watchdog", "nothing for 10 s: reconnecting");
    if (apiBase) dropDirect("silent for 10 s"); else runStream();
  }
}, 2000);
// The picture, end to end. Frames that arrive and never reach the screen (a
// decoder or media element that stopped without an error) get a new player;
// an action that brings no new frame asks the phone for one, which also has
// it restart an encoder that died; and if even that brings nothing, a new
// stream. Whatever broke, the picture comes back without a reload.
let framesIn = 0, lastFrameAt = 0, lastConfig = null;
let seenIn = 0, seenShown = 0, stuckSince = 0, resets = [];
setInterval(() => {
  if (!player || !player.presented || !streamAbort || document.hidden) { stuckSince = 0; return; }
  const shown = player.presented(), now = performance.now();
  if (framesIn !== seenIn && shown === seenShown) stuckSince = stuckSince || now;
  else stuckSince = 0;
  seenIn = framesIn; seenShown = shown;
  if (!stuckSince || now - stuckSince < 3000) return;
  stuckSince = 0;
  resets = resets.filter((at) => now - at < 30000).concat(now);
  if (resets.length > 2) { note("picture stuck", "again: new stream"); resets = []; runStream(); return; }
  note("picture stuck", "frames arrive, none shown: new player");
  if (player) player.close();
  player = null;
  if (lastConfig) onConfig(lastConfig).catch((e) => note("player", e.message || String(e)));
  askKeyframe();
}, 1000);
let frameProbe = 0;
function expectFrame() {
  const since = framesIn;
  clearTimeout(frameProbe);
  frameProbe = setTimeout(() => {
    if (framesIn !== since || !streamAbort || state.paused) return;
    note("no frame after an action", "asking for one");
    askKeyframe();
    frameProbe = setTimeout(() => {
      if (framesIn !== since || !streamAbort || state.paused) return;
      note("still no frame", "new stream");
      runStream();
    }, 4000);
  }, 1500);
}
// Try the phone's LAN addresses (from its state) when this page came through
// the relay; every 20 s at most, and not again while one works.
let lanEndpoints = [], lanTryAt = 0, lanTrying = false;
async function tryDirect() {
  if (!relayed || apiBase || lanTrying || !key || !lanEndpoints.length || performance.now() < lanTryAt) return;
  lanTrying = true;
  // Soon again: the first try may have been waiting on the browser's prompt.
  lanTryAt = performance.now() + 20000;
  try {
    for (const ep of lanEndpoints) {
      const base = "http://" + ep + "/";
      try {
        const t0 = performance.now();
        // Answered under this page's key: it is this phone, not some other
        // device at the same address.
        await Promise.race([rpc("device_info", {}, true, base),
          new Promise((_, no) => setTimeout(() => no(new Error("timeout")), 3000))]);
        apiBase = base;
        note("direct", ep + " (" + Math.round(performance.now() - t0) + " ms)");
        renderSub();
        runStream();
        return;
      } catch (e) { note("direct unavailable", ep + ": " + (e.message || e)); }
    }
  } finally { lanTrying = false; }
}
function dropDirect(why) {
  if (!apiBase) return;
  note("back to the relay", why);
  apiBase = "";
  lanTryAt = performance.now() + 60000;
  renderSub();
  runStream();
}

async function runStream() {
  const gen = ++streamGen;
  if (streamAbort) streamAbort.abort();
  const abort = new AbortController();
  streamAbort = abort;
  let backoff = 1000;
  while (gen === streamGen) {
    try {
      lastMessageAt = performance.now();   // the watchdog covers getting started, too
      note("stream connecting", settings.quality);
      const ticket = (await rpc("stream_ticket")).ticket;
      if (gen !== streamGen) return;   // a newer attempt started while this one waited
      const quality = settings.quality;
      const encrypted = !!SUBTLE;
      const codec = await wantedCodec();
      const base = apiBase || activeBase;
      const r = await fetch(base + "stream?ticket=" + encodeURIComponent(ticket) + "&quality=" + quality + "&codec=" + codec + "&ack=1" +
        (encrypted ? "&enc=1" : ""), { signal: abort.signal, cache: "no-store", ...via(base) });
      if (!r.ok || !r.body) throw new Error("HTTP " + r.status);
      lastMessageAt = performance.now();
      setLink(true);
      note("stream open", codec + (encrypted ? ", encrypted" : ""));
      await readStream(r.body.getReader(), gen);
      note("stream ended", "");
      backoff = 1000;
    } catch (e) {
      if (gen !== streamGen) return;
      if (e instanceof AuthError) return needPair();
      note("stream error", (e && e.message) || String(e));
      if (apiBase) { dropDirect("stream: " + ((e && e.message) || e)); continue; }
      setLink(false);
      setMessage(t("noVideo", e.message || e), false);
    }
    if (gen !== streamGen) return;
    await new Promise((res) => setTimeout(res, backoff));
    backoff = Math.min(backoff * 2, 8000);
  }
}

async function readStream(reader, gen) {
  let buf = new Uint8Array(0), aes = null, counter = 0;
  shownAt = 0;
  setMessage(t("waitingFrame"));
  for (;;) {
    const { value, done } = await reader.read();
    if (done || gen !== streamGen) return;
    lastMessageAt = performance.now();
    buf = buf.length ? cat(buf, value) : value;
    let off = 0;
    while (buf.length - off >= 5) {
      const len = new DataView(buf.buffer, buf.byteOffset + off, 4).getUint32(0);
      if (buf.length - off < 4 + len) break;
      const type = buf[off + 4];
      let payload = buf.slice(off + 5, off + 4 + len);
      off += 4 + len;
      if (type === 0) {
        const hello = JSON.parse(dec.decode(payload));
        viewerId = hello.viewer || ""; newestTs = 0; ackedTs = 0; arrivals = []; queueMs = 0;
        if (hello.enc === "aes-256-gcm") {
          const k = hmac(key, cat(enc.encode("loopctrl-stream-v1"), unhex(hello.salt)));
          aes = await SUBTLE.importKey("raw", k, "AES-GCM", false, ["decrypt"]);
        }
        continue;
      }
      if (aes) {
        const iv = cat(zeros(4), be64(counter++));
        payload = new Uint8Array(await SUBTLE.decrypt({ name: "AES-GCM", iv, additionalData: u8(type) }, aes, payload));
      }
      if (type === 1) await onConfig(JSON.parse(dec.decode(payload)));
      else if (type === 3) onState(JSON.parse(dec.decode(payload)));
      else if (type === 4) onAction(JSON.parse(dec.decode(payload)));
      else if (type === 2 && player) {
        const view = new DataView(payload.buffer, payload.byteOffset);
        const ts = view.getUint32(1) * 4294967296 + view.getUint32(5);
        noteArrival(ts);
        framesIn++; lastFrameAt = performance.now();
        player.frame((payload[0] & 1) === 1, ts, payload.subarray(9));
      }
    }
    buf = off ? buf.slice(off) : buf;
  }
}

async function onConfig(cfg) {
  note("config", cfg.codec + " " + cfg.width + "x" + cfg.height);
  lastConfig = cfg;
  // The picture may be padded past the screen (the device's own stream is
  // 16-pixel aligned): crop it to crop_width/height so points map 1:1.
  const cw = cfg.crop_width || cfg.width, ch = cfg.crop_height || cfg.height;
  if (cfg.point_width) points = { w: cfg.point_width, h: cfg.point_height };
  codecName = /^(hvc1|hev1)/.test(cfg.codec || "") ? "H.265" : "H.264";
  screenEl.style.setProperty("--ar", cw / ch);
  if (fitEl) {
    fitEl.style.setProperty("--vw", (cfg.width / cw * 100).toFixed(3) + "%");
    fitEl.style.setProperty("--vh", (cfg.height / ch * 100).toFixed(3) + "%");
  }
  screenEl.classList.toggle("landscape", cfg.width > cfg.height);
  if (!player) player = CodecPlayer.ok() ? new CodecPlayer() : MsePlayer.ok() ? new MsePlayer() : null;
  if (!player) throw new Error("this browser can't play the stream");
  try { await player.configure(cfg); }
  catch (e) {
    if (player instanceof CodecPlayer && MsePlayer.ok()) { player = new MsePlayer(); await player.configure(cfg); }
    else throw e;
  }
  sizeOverlay();
}

function stopStream() {
  streamGen++;
  if (streamAbort) streamAbort.abort();
  streamAbort = null;
}


// ───────────────────────────── ui helpers ─────────────────────────────
function el(tag, attrs = {}, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === "class") e.className = v; else if (k === "text") e.textContent = v;
    else if (k.startsWith("on")) e.addEventListener(k.slice(2), v); else e.setAttribute(k, v);
  }
  for (const k of kids) if (k) e.append(k);
  return e;
}
let snackTimer = 0;
// One snackbar at a time; an action button when there is something to do.
function snack(text, action, sticky = false) {
  document.querySelector(".snack:not(.leaving)")?.remove();
  clearTimeout(snackTimer);
  const s = el("div", { class: "snack", role: "status" }, el("span", { text }));
  if (action) s.append(el("button", { class: "btn text", text: action[0], onclick: () => { leave(s, "leaving"); action[1](); } }));
  document.body.append(s);
  if (!sticky) snackTimer = setTimeout(() => leave(s, "leaving"), 4000);
  return s;
}
// Play an element's way out (a class with an animation), then remove it —
// or just hide it, for panels that stay in the page.
function leave(node, cls, hideOnly = false) {
  if (!node || !node.isConnected || node.classList.contains(cls)) return;
  node.classList.add(cls);
  let done = false;
  const finish = () => {
    if (done) return;
    done = true;
    node.classList.remove(cls);
    if (hideOnly) hideOnly(); else node.remove();
  };
  node.addEventListener("animationend", (e) => { if (e.target === node) finish(); });
  setTimeout(finish, 400);   // no animation (reduced motion, hidden): still go
}
// A miuix dialog (centred) or bottom sheet; resolves with the button's value.
function modal({ title, body = [], buttons = [], sheet = false }) {
  return new Promise((resolve) => {
    const box = el("div", { class: sheet ? "sheet" : "dialog" });
    const scrim = el("div", { class: "scrim" + (sheet ? " bottom" : "") }, box);
    let closed = false;
    const close = (v) => {
      if (closed) return;
      closed = true;
      resolve(v);
      leave(scrim, "closing");
    };
    scrim.addEventListener("click", (e) => { if (e.target === scrim) close(null); });
    if (sheet) box.append(el("div", { class: "handle" }));
    if (title) box.append(el("h3", { text: title }));
    for (const b of body) box.append(typeof b === "function" ? b(close) : b);
    if (buttons.length) box.append(el("div", { class: "btnrow" }, ...buttons.map(([label, value, primary]) =>
      el("button", { class: "btn" + (primary ? " primary" : ""), text: label, onclick: () => close(value) }))));
    document.body.append(scrim);
    box.querySelector("input")?.focus();
  });
}
function segmented(options, current, onPick) {
  const seg = el("div", { class: "seg" });
  seg.style.setProperty("--n", options.length);
  seg.style.setProperty("--i", Math.max(0, options.findIndex(([v]) => v === current)));
  options.forEach(([value, label], i) => {
    const b = el("button", { text: label, "aria-pressed": String(value === current) });
    b.addEventListener("click", () => {
      for (const o of seg.children) o.setAttribute("aria-pressed", String(o === b));
      seg.style.setProperty("--i", i);   // the highlight slides over
      onPick(value);
    });
    seg.append(b);
  });
  return seg;
}

// ───────────────────────────── motion ─────────────────────────────
// A ripple from the press point on every control, and the tool's own
// gesture on its icon when it runs.
const RIPPLED = ".iconbtn, .btn, .pill, .comp, .dev, .person .top, .node, .seg button, .titles";
document.addEventListener("pointerdown", (ev) => {
  const target = ev.target.closest && ev.target.closest(RIPPLED);
  if (!target || target.disabled || (ev.pointerType === "mouse" && ev.button !== 0)) return;
  const r = target.getBoundingClientRect(), size = Math.hypot(r.width, r.height) * 2;
  target.classList.add("rippling");
  const dot = el("span", { class: "ripple" });
  Object.assign(dot.style, { width: size + "px", height: size + "px",
    left: (ev.clientX - r.left - size / 2) + "px", top: (ev.clientY - r.top - size / 2) + "px" });
  dot.addEventListener("animationend", () => dot.remove());
  target.append(dot);
}, true);
document.addEventListener("click", (ev) => {
  const b = ev.target.closest && ev.target.closest(".iconbtn");
  if (!b) return;
  b.classList.remove("pop");
  void b.offsetWidth;   // restart the animation on a quick second press
  b.classList.add("pop");
}, true);
document.addEventListener("animationend", (ev) => {
  const b = ev.target.closest && ev.target.closest(".iconbtn.pop");
  if (b && ev.target.tagName.toLowerCase() === "svg") b.classList.remove("pop");
});
function bump(node) {
  if (!node) return;
  node.classList.remove("bump");
  void node.offsetWidth;
  node.classList.add("bump");
}

// ───────────────────────────── overlay ─────────────────────────────
// Everything drawn over the screen, in two hands told apart at a glance.
// A person's touches are white glass: a contact that settles under the
// finger, a comet tail behind it, a ring that fills toward a long press and
// a ripple on release; once a swipe is sent, a bead runs along its path at
// the pace the phone replays it. An agent is a blue pointer, as browser
// agents show theirs: it glides to where it acts, presses with a ripple,
// drags a trail behind it, rings the element it aims at, and the screen's
// edge glows while it works.
// Other people's touches come in a hue of their own.
let hot = null, wireManual = false, hiddenScreen = false, nodes = [];
let fx = [];          // effects in flight: each draw(now) says whether it goes on
const clamp01 = (x) => Math.min(Math.max(x, 0), 1);
const easeOut = (x) => 1 - Math.pow(1 - clamp01(x), 3);
const easeInOut = (x) => { x = clamp01(x); return x < .5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2; };
const springOut = (x) => { x = clamp01(x); return 1 - Math.exp(-7 * x) * Math.cos(10 * x); };
const wireOn = () => wireManual || hiddenScreen;
// The agent's colours: one blue in a few lights, as browser agents draw their pointer.
const RAINBOW = ["#8ab8ff", "#5d9bff", "#3b7ff2", "#2f6fe0", "#3b7ff2", "#5d9bff", "#b3d0ff"];
const WHITE = [255, 255, 255];
const rgba = (c, a) => "rgba(" + c[0] + "," + c[1] + "," + c[2] + "," + Math.max(0, Math.min(1, a)).toFixed(3) + ")";
// Someone else's colour, the same on every page.
function hueOf(id) {
  let h = 0;
  for (const ch of String(id)) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  const hue = h % 360, s = .78, l = .66;
  const f = (n) => { const k = (n + hue / 30) % 12; return Math.round(255 * (l - s * Math.min(l, 1 - l) * Math.max(-1, Math.min(k - 3, 9 - k, 1)))); };
  return [f(0), f(8), f(4)];
}
function sizeOverlay() {
  const r = overlay.getBoundingClientRect(), dpr = devicePixelRatio || 1;
  overlay.width = Math.round(r.width * dpr); overlay.height = Math.round(r.height * dpr);
  draw();
}
// Screen points to canvas pixels, and effect sizes to canvas pixels, for the
// frame being drawn. Effects keep to the screen they are drawn on: full size
// on a desktop's tall screen, down to about half on a phone's small one.
let SX = 1, SY = 1, DPR = 1, FIT = 1;
const cx = (x) => x * SX, cy = (y) => y * SY, px = (n) => n * DPR * FIT;
// Where a path is at `s` seconds from its start.
function pathAt(path, s) {
  if (s <= path[0].t) return path[0];
  for (let i = 1; i < path.length; i++) {
    const a = path[i - 1], b = path[i];
    if (s <= b.t) { const k = b.t > a.t ? (s - a.t) / (b.t - a.t) : 1; return { x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k, t: s }; }
  }
  return path[path.length - 1];
}
const pathEnd = (path) => path[path.length - 1].t;

// ── a person's hand ──
// The contact under a finger: a soft disc, a bright rim, a dot at its heart.
function drawContact(x, y, grow, color, alpha = 1) {
  const r = px(6 + 3.5 * grow);
  octx.save();
  octx.shadowColor = "rgba(0,0,0,.35)"; octx.shadowBlur = px(10);
  octx.fillStyle = rgba(color, .2 * alpha);
  octx.beginPath(); octx.arc(cx(x), cy(y), r, 0, Math.PI * 2); octx.fill();
  octx.shadowBlur = px(4);
  octx.strokeStyle = rgba(color, .95 * alpha); octx.lineWidth = px(1.6);
  octx.stroke();
  octx.shadowBlur = 0;
  octx.fillStyle = rgba(color, .95 * alpha);
  octx.beginPath(); octx.arc(cx(x), cy(y), px(2.4), 0, Math.PI * 2); octx.fill();
  octx.restore();
}
// A comet along a path: the whole path faint, and the last `tail` seconds of
// it bright, fading toward the tail. `head`: seconds into the path.
function drawComet(path, head, color, alpha = 1, tail = .28) {
  if (path.length < 2) return;
  const h = pathAt(path, head), pts = [];
  octx.save();
  octx.lineCap = "round"; octx.lineJoin = "round";
  octx.strokeStyle = rgba(color, .16 * alpha); octx.lineWidth = px(3);
  octx.beginPath(); octx.moveTo(cx(path[0].x), cy(path[0].y));
  for (const p of path) { if (p.t > head) break; octx.lineTo(cx(p.x), cy(p.y)); if (head - p.t < tail) pts.push(p); }
  octx.lineTo(cx(h.x), cy(h.y)); octx.stroke();
  if (pts.length && pts[0] !== path[0]) pts.unshift(pathAt(path, Math.max(head - tail, 0)));
  pts.push(h);
  const a = pts[0];
  if (pts.length > 1 && Math.hypot(cx(h.x) - cx(a.x), cy(h.y) - cy(a.y)) > 1) {
    const fade = clamp01(1 - (head - a.t) / tail);   // how bright the tail end still is
    const shade = octx.createLinearGradient(cx(a.x), cy(a.y), cx(h.x), cy(h.y));
    shade.addColorStop(0, "rgba(0,0,0," + (.2 * alpha * fade).toFixed(3) + ")"); shade.addColorStop(1, "rgba(0,0,0," + (.2 * alpha).toFixed(3) + ")");
    const light = octx.createLinearGradient(cx(a.x), cy(a.y), cx(h.x), cy(h.y));
    light.addColorStop(0, rgba(color, .9 * alpha * fade)); light.addColorStop(1, rgba(color, .95 * alpha));
    octx.beginPath(); octx.moveTo(cx(a.x), cy(a.y));
    for (const p of pts) octx.lineTo(cx(p.x), cy(p.y));
    octx.strokeStyle = shade; octx.lineWidth = px(7); octx.stroke();
    octx.strokeStyle = light; octx.lineWidth = px(4); octx.stroke();
  }
  octx.restore();
}
// A press filling toward a long press, around a contact.
function drawHoldRing(x, y, k, color, done) {
  octx.save();
  octx.lineCap = "round"; octx.lineWidth = px(2.6);
  octx.strokeStyle = "rgba(0,0,0,.2)";
  octx.beginPath(); octx.arc(cx(x), cy(y), px(15), 0, Math.PI * 2); octx.stroke();
  octx.strokeStyle = done ? "rgba(52,130,255,.98)" : rgba(color, .95);
  octx.beginPath(); octx.arc(cx(x), cy(y), px(15), -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * easeOut(k)); octx.stroke();
  octx.restore();
}
// Release: a ring opening out and the contact letting go.
function rippleFx(x, y, color, delay = 0) {
  const at = performance.now() + delay;
  return (now) => {
    const k = (now - at) / 480;
    if (k < 0) return true;
    if (k >= 1) return false;
    const e = easeOut(k);
    octx.save();
    octx.shadowColor = "rgba(0,0,0,.3)"; octx.shadowBlur = px(6);
    octx.strokeStyle = rgba(color, .9 * (1 - k)); octx.lineWidth = px(1.8 * (1 - k) + .5);
    octx.beginPath(); octx.arc(cx(x), cy(y), px(7 + 11 * e), 0, Math.PI * 2); octx.stroke();
    octx.shadowBlur = 0;
    const d = clamp01(k * 2);
    octx.fillStyle = rgba(color, .32 * (1 - d));
    octx.beginPath(); octx.arc(cx(x), cy(y), px(7 * (1 - d * .6)), 0, Math.PI * 2); octx.fill();
    octx.restore();
    return true;
  };
}
// A sent swipe from another person: a contact point moving along the path
// as the phone replays it, without a long trail.
function replayFx(paths, color) {
  const dur = Math.max(...paths.map(pathEnd));
  const r = { start: 0, end: 0, gone: 0 };
  const fade = 320;
  r.draw = (now) => {
    if (r.gone && now - r.gone > fade) return false;
    if (r.start && now - r.start > dur * 1000 + fade + 200) return false;
    const playing = r.start && now >= r.start;
    const s = playing ? (now - r.start) / 1000 : 0;
    const out = r.gone ? 1 - (now - r.gone) / fade : playing && s > dur ? 1 - (s - dur) * 1000 / fade : 1;
    for (const path of paths) {
      if (!playing) continue;
      const h = pathAt(path, Math.min(s, pathEnd(path)));
      if (s <= pathEnd(path) + .05) drawContact(h.x, h.y, .4, color, .9 * out);
    }
    return true;
  };
  r.hooks = {
    // The phone starts it about half a round trip after it is sent.
    start: () => { r.start = performance.now() + 120; draw(); },
    drop: () => { r.gone = performance.now(); draw(); },
  };
  return r;
}

// ── an agent's hand ──
const ai = { x: 0, y: 0, shown: 0, from: null, to: null, glideAt: 0, glideDur: 0, act: null, actAt: 0,
             lastAt: 0, typing: 0, frame: null, frameAt: 0, frameOut: 0 };
const conic = !!octx.createConicGradient;
// Colour turning around (x, y); `r`: how far it reaches where conic
// gradients are missing and a linear one stands in.
function rainbowAround(x, y, now, r = px(20)) {
  const a = (now / 1400) % (Math.PI * 2);
  let g;
  if (conic) g = octx.createConicGradient(a, x, y);
  else g = octx.createLinearGradient(x - r * Math.cos(a), y - r * Math.sin(a), x + r * Math.cos(a), y + r * Math.sin(a));
  RAINBOW.forEach((c, i) => g.addColorStop(i / RAINBOW.length, c));
  g.addColorStop(1, RAINBOW[0]);
  return g;
}
const hueAt = (i, now) => RAINBOW[(Math.floor(now / 160) + i) % RAINBOW.length];
// The cursor itself: a rounded blue arrowhead with a white rim, in a wide
// soft glow, the pointer browser agents show while they act.
const ARROW = [[0, 0], [21, 8.6], [10.2, 11.2], [7.6, 22]];
function drawCursor(x, y, scale, alpha, now) {
  if (alpha <= 0) return;
  const X = cx(x), Y = cy(y), breathe = 1 + .06 * Math.sin(now / 520);
  octx.save();
  octx.globalAlpha = alpha;
  const hx = X + px(8 * scale), hy = Y + px(9 * scale), hr = px(24 * breathe);
  const glow = octx.createRadialGradient(hx, hy, 0, hx, hy, hr);
  glow.addColorStop(0, "rgba(120,160,235,.34)");
  glow.addColorStop(.45, "rgba(100,140,220,.14)");
  glow.addColorStop(1, "rgba(100,140,220,0)");
  octx.fillStyle = glow;
  octx.beginPath(); octx.arc(hx, hy, hr, 0, Math.PI * 2); octx.fill();
  octx.translate(X, Y); octx.scale(px(scale), px(scale));
  octx.beginPath();
  ARROW.forEach(([a, b], i) => (i ? octx.lineTo(a, b) : octx.moveTo(a, b)));
  octx.closePath();
  octx.lineJoin = "round";
  octx.shadowColor = "rgba(0,0,0,.4)"; octx.shadowBlur = px(5); octx.shadowOffsetY = px(1);
  octx.lineWidth = 4.2; octx.strokeStyle = "#fff"; octx.stroke();   // the rim, and its rounded corners
  octx.shadowColor = "transparent";
  const fill = octx.createLinearGradient(0, 0, 14, 18);
  fill.addColorStop(0, "#5a96ff"); fill.addColorStop(1, "#2f6fe6");
  octx.fillStyle = fill; octx.fill();
  octx.lineWidth = 1.2; octx.strokeStyle = fill; octx.stroke();     // round the fill's corners too
  octx.restore();
}
function hexA(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  return "rgba(" + (n >> 16) + "," + ((n >> 8) & 255) + "," + (n & 255) + "," + a + ")";
}
// A press: a ring of colour opening out and sparks flying off it.
function burstFx(x, y, delay = 0) {
  const at = performance.now() + delay, sparks = 8, spin = Math.random() * Math.PI;
  return (now) => {
    const k = (now - at) / 620;
    if (k < 0) return true;
    if (k >= 1) return false;
    const e = easeOut(k), X = cx(x), Y = cy(y);
    octx.save();
    octx.lineWidth = px(2.2 * (1 - k) + .6);
    octx.strokeStyle = rainbowAround(X, Y, now); octx.globalAlpha = 1 - k;
    octx.beginPath(); octx.arc(X, Y, px(5 + 12 * e), 0, Math.PI * 2); octx.stroke();
    const k2 = clamp01((now - at - 90) / 560);
    if (k2 > 0 && k2 < 1) {
      octx.globalAlpha = .5 * (1 - k2); octx.lineWidth = px(1.4);
      octx.beginPath(); octx.arc(X, Y, px(5 + 18 * easeOut(k2)), 0, Math.PI * 2); octx.stroke();
    }
    octx.globalAlpha = 1;
    for (let i = 0; i < sparks; i++) {
      const a = spin + i * Math.PI * 2 / sparks, d = px(6 + 10 * e), s = px(1.6 * (1 - k));
      octx.fillStyle = hexA(RAINBOW[i % RAINBOW.length], 1 - k);
      octx.beginPath(); octx.arc(X + d * Math.cos(a), Y + d * Math.sin(a), s, 0, Math.PI * 2); octx.fill();
    }
    octx.restore();
    return true;
  };
}
// A ribbon of colour along a path, behind the cursor, fading after it: one
// stroke, its colours running from the tail to the head and on with time.
function drawRibbon(path, head, alpha, now) {
  if (path.length < 2 || alpha <= 0) return;
  const pts = [];
  for (const p of path) { if (p.t > head) break; pts.push(p); }
  pts.push(pathAt(path, head));
  const a = pts[0], b = pts[pts.length - 1];
  if (Math.hypot(cx(b.x) - cx(a.x), cy(b.y) - cy(a.y)) < 1) return;
  const g = octx.createLinearGradient(cx(a.x), cy(a.y), cx(b.x), cy(b.y)), shift = Math.floor(now / 140);
  for (let i = 0; i < RAINBOW.length; i++) {
    const k = i / (RAINBOW.length - 1);
    g.addColorStop(k, hexA(RAINBOW[(i + shift) % RAINBOW.length], .25 + .75 * k));
  }
  octx.save();
  octx.lineCap = "round"; octx.lineJoin = "round"; octx.strokeStyle = g;
  octx.beginPath(); octx.moveTo(cx(a.x), cy(a.y));
  for (const p of pts) octx.lineTo(cx(p.x), cy(p.y));
  octx.globalAlpha = .3 * alpha; octx.lineWidth = px(14); octx.stroke();
  octx.globalAlpha = .95 * alpha; octx.lineWidth = px(4.5); octx.stroke();
  octx.globalAlpha = .9 * alpha; octx.strokeStyle = "rgba(255,255,255,.85)"; octx.lineWidth = px(1.2); octx.stroke();
  octx.restore();
}
// The element the agent aims at: a rounded frame in moving colour.
function drawAim(f, alpha, now) {
  if (!f || alpha <= 0) return;
  const pad = px(3), x = cx(f[0]) - pad, y = cy(f[1]) - pad, w = f[2] * SX + pad * 2, h = f[3] * SY + pad * 2;
  const r = Math.min(px(12), w / 2, h / 2);
  octx.save();
  octx.globalAlpha = alpha;
  octx.lineWidth = px(2);
  octx.strokeStyle = rainbowAround(x + w / 2, y + h / 2, now);
  octx.shadowColor = hexA(hueAt(0, now), .6); octx.shadowBlur = px(12);
  octx.beginPath();
  if (octx.roundRect) octx.roundRect(x, y, w, h, r); else octx.rect(x, y, w, h);
  octx.stroke();
  octx.restore();
}
// Typing: three dots by the cursor, bobbing in turn.
function drawTyping(x, y, now) {
  for (let i = 0; i < 3; i++) {
    const b = Math.sin(now / 140 - i * .9);
    octx.fillStyle = hexA(RAINBOW[(i * 2 + Math.floor(now / 300)) % RAINBOW.length], .95);
    octx.beginPath(); octx.arc(cx(x) + px(20 + i * 8), cy(y) + px(28 - Math.max(b, 0) * 4), px(2.8), 0, Math.PI * 2); octx.fill();
  }
}
// Where the cursor is now, and how pressed.
function aiPose(now) {
  if (ai.to && now < ai.actAt) {
    const k = easeInOut((now - ai.glideAt) / ai.glideDur), a = ai.from, b = ai.to;
    // A slight arc, as a hand moves, not a straight line.
    const mx = (a.x + b.x) / 2 - (b.y - a.y) * .18, my = (a.y + b.y) / 2 + (b.x - a.x) * .18;
    const q = 1 - k;
    return { x: q * q * a.x + 2 * q * k * mx + k * k * b.x, y: q * q * a.y + 2 * q * k * my + k * k * b.y, scale: 1 };
  }
  const act = ai.act;
  if (!act) return { x: ai.x, y: ai.y, scale: 1 };
  const s = (now - ai.actAt) / 1000, f = act.fingers[0];
  const p = act.touch === "path" ? pathAt(f, s) : f[0];
  let scale = 1;
  const pressEnds = act.touch === "path" || act.touch === "long_press" ? pathEnd(f) : act.touch === "double_tap" ? .2 : .06;
  if (s >= 0 && s <= pressEnds) scale = .84;
  else if (s > pressEnds) scale = .84 + .16 * springOut((s - pressEnds) / .35);
  if (act.touch === "double_tap" && s > .06 && s < .12) scale = 1;
  return { x: p.x, y: p.y, scale };
}
function aiTouch(ev) {
  const fingers = (ev.fingers || []).map((f) => f.map(([x, y, t]) => ({ x, y, t })))
    .filter((f) => f.length);
  if (!fingers.length || !points.w) return;
  const now = performance.now(), here = aiPose(now), start = fingers[0][0];
  const dist = Math.hypot(start.x - here.x, start.y - here.y);
  const fresh = ai.shown < .05;
  ai.from = fresh ? start : { x: here.x, y: here.y };
  ai.to = start;
  ai.glideAt = now;
  ai.glideDur = fresh ? 1 : Math.min(Math.max(dist * 1.1, 200), 460);
  ai.actAt = now + ai.glideDur;
  ai.act = { touch: ev.touch, fingers };
  ai.x = start.x; ai.y = start.y;
  ai.lastAt = ai.actAt + pathEnd(fingers[0]) * 1000;
  if (ev.frame) { ai.frame = ev.frame; ai.frameAt = now; ai.frameOut = ai.lastAt + 700; }
  const end = fingers[0][fingers[0].length - 1];
  ai.x = end.x; ai.y = end.y;
  const delay = ai.actAt - now;
  if (ev.touch === "tap") fx.push(burstFx(start.x, start.y, delay));
  else if (ev.touch === "double_tap") { fx.push(burstFx(start.x, start.y, delay)); fx.push(burstFx(start.x, start.y, delay + 120)); }
  else if (ev.touch === "long_press") fx.push(aiHoldFx(start, pathEnd(fingers[0]), ai.actAt));
  else fx.push(aiPathFx(fingers, ai.actAt));
  aiActive(true);
  draw();
}
function aiHoldFx(p, dur, at) {
  return (now) => {
    const s = (now - at) / 1000;
    if (s < 0) return true;
    if (s > dur) { fx.push(burstFx(p.x, p.y)); return false; }
    octx.save();
    octx.lineCap = "round"; octx.lineWidth = px(3);
    octx.strokeStyle = rainbowAround(cx(p.x), cy(p.y), now);
    octx.beginPath(); octx.arc(cx(p.x), cy(p.y), px(14), -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * easeOut(s / dur)); octx.stroke();
    octx.restore();
    return true;
  };
}
function aiPathFx(fingers, at) {
  const dur = Math.max(...fingers.map(pathEnd)), fade = 600;
  return (now) => {
    const s = (now - at) / 1000;
    if (s < 0) return true;
    if (s > dur + fade / 1000) return false;
    fingers.forEach((f, i) => {
      // The other fingers of a pinch: a ring each.
      if (i && s <= pathEnd(f)) {
        const p = pathAt(f, s);
        octx.save(); octx.lineWidth = px(2.4); octx.strokeStyle = rainbowAround(cx(p.x), cy(p.y), now);
        octx.beginPath(); octx.arc(cx(p.x), cy(p.y), px(10), 0, Math.PI * 2); octx.stroke(); octx.restore();
      }
    });
    return true;
  };
}
// An agent's action with no touch of its own (typing, Home, opening an app):
// the cursor shows it's typing; the screen's edge brightens for the rest.
function aiPhase(ev) {
  if (ev.phase === "begin") {
    aiActive(true);
    if (ev.method === "type") { ai.typing = ev.id; ai.lastAt = performance.now() + 600; }
    else if (!/tap|press|swipe|drag|gesture|scroll|page|collect/.test(ev.method)) pulseGlow();
    if (ev.method === "home") fx.push(homeFx());
  } else if (ev.phase === "end") {
    if (ai.typing === ev.id) ai.typing = 0;
    ai.lastAt = Math.max(ai.lastAt, performance.now());
  }
  draw();
}
// Home: a band of colour sweeping up from the bottom edge.
function homeFx() {
  const at = performance.now();
  return (now) => {
    const k = (now - at) / 700;
    if (k >= 1) return false;
    const W = overlay.width, H = overlay.height, y = H * (1 - .45 * easeOut(k));
    const g = octx.createLinearGradient(0, H, 0, y - px(40));
    g.addColorStop(0, hexA(RAINBOW[4], .0));
    g.addColorStop(.6, hexA(RAINBOW[5], .28 * (1 - k)));
    g.addColorStop(1, hexA(RAINBOW[6], 0));
    octx.fillStyle = g; octx.fillRect(0, y - px(40), W, H - y + px(40));
    return true;
  };
}
// The edge glow while an agent works: on with its actions, off a while
// after the last one (or when the phone says it stopped operating).
let glowTimer = 0, aiSeenAt = -Infinity;
function aiActive(now) {
  if (now) aiSeenAt = performance.now();
  clearTimeout(glowTimer);
  const left = aiSeenAt + 8000 - performance.now();
  const on = !state.paused && (left > 0 || state.people.some((p) => p.kind === "agent" && p.operating && p.tok !== tok));
  $("ai-glow").classList.toggle("on", on);
  if (left > 0) glowTimer = setTimeout(() => aiActive(false), left + 50);
}
function pulseGlow() {
  const g = $("ai-glow");
  g.classList.remove("pulse"); void g.offsetWidth; g.classList.add("pulse");
}
// Someone else's touch, as their page drew it, in their colour.
function personTouch(ev) {
  const fingers = (ev.fingers || []).map((f) => f.map(([x, y, t]) => ({ x, y, t }))).filter((f) => f.length);
  if (!fingers.length || !points.w) return;
  const color = hueOf(ev.tok), at = performance.now(), p = fingers[0][0];
  if (ev.touch === "tap" || ev.touch === "double_tap") {
    fx.push(rippleFx(p.x, p.y, color));
    if (ev.touch === "double_tap") fx.push(rippleFx(p.x, p.y, color, 120));
  } else if (ev.touch === "long_press") {
    const dur = pathEnd(fingers[0]);
    fx.push((now) => {
      const s = (now - at) / 1000;
      if (s > dur) { fx.push(rippleFx(p.x, p.y, color)); return false; }
      drawContact(p.x, p.y, easeOut(s / .12), color);
      drawHoldRing(p.x, p.y, s / dur, color, false);
      return true;
    });
  } else {
    const r = replayFx(fingers, color);
    r.hooks.start();
    fx.push(r.draw);
  }
  draw();
}
function onAction(ev) {
  if (!ev || ev.tok === tok || state.paused) return;
  if (ev.kind === "agent") { if (ev.phase === "touch") aiTouch(ev); else aiPhase(ev); }
  else if (ev.phase === "touch") personTouch(ev);
}

// One frame at a time. A frame asked for while the tab was hidden may never
// come; after half a second without it, ask again rather than stay stuck.
let drawQueued = 0;
function draw() {
  if (drawQueued && performance.now() - drawQueued < 500) return;
  drawQueued = performance.now();
  requestAnimationFrame(() => {
    drawQueued = 0;
    const W2 = overlay.width, H2 = overlay.height;
    octx.clearRect(0, 0, W2, H2);
    if (!points.w) return;
    SX = W2 / points.w; SY = H2 / points.h; DPR = devicePixelRatio || 1;
    FIT = Math.min(Math.max(W2 / DPR / 420, .5), 1);
    const sx = SX, sy = SY, dpr = DPR;
    if (wireOn()) {
      octx.lineWidth = dpr; octx.font = (10 * dpr) + "px -apple-system, system-ui, sans-serif";
      for (const n of nodes) {
        if (n.w <= 0 || n.h <= 0) continue;
        octx.strokeStyle = n.label ? "rgba(52,130,255,.9)" : "rgba(255,255,255,.22)";
        octx.strokeRect(n.x * sx, n.y * sy, n.w * sx, n.h * sy);
        if (n.label && n.h * sy > 12 * dpr) {
          octx.fillStyle = "rgba(255,255,255,.92)";
          octx.fillText(n.label.slice(0, 40), n.x * sx + 3 * dpr, n.y * sy + 11 * dpr, Math.max(0, n.w * sx - 6 * dpr));
        }
      }
    }
    if (hot) {
      octx.fillStyle = "rgba(52,130,255,.18)"; octx.strokeStyle = "#3482ff"; octx.lineWidth = 2 * dpr;
      octx.fillRect(hot.x * sx, hot.y * sy, hot.w * sx, hot.h * sy);
      octx.strokeRect(hot.x * sx, hot.y * sy, hot.w * sx, hot.h * sy);
    }
    const now = performance.now();
    let again = false;
    // The agent's aim, under everything else.
    if (ai.frame) {
      const a = now < ai.frameOut ? easeOut((now - ai.frameAt) / 250) : 1 - (now - ai.frameOut) / 400;
      if (a <= 0 && now > ai.frameOut) ai.frame = null;
      else { drawAim(ai.frame, a, now); again = true; }
    }
    // Effects in flight; each says whether it goes on.
    if (fx.length) {
      fx = fx.filter((f) => f(now));
      again = again || fx.length > 0;
    }
    // Fingers on the screen: the contact under each (hidden once dragged
    // outside the screen frame so it never appears stuck on the border), and
    // for one that stays put a ring filling toward the long press (0.5 s).
    for (const f of fingers.values()) {
      if (f.up) continue;
      const raw = f.path[f.path.length - 1], p = clampPoint(raw, 1), held = (now - f.down) / 1000;
      if (!f.outside) {
        drawContact(p.x, p.y, springOut(held / .25), WHITE);
        if (pinch) { const m = mirror([clampPoint(f.path[0], 1), p])[1]; drawContact(m.x, m.y, 1, WHITE, .7); }
        if (!f.moved && fingers.size === 1 && held > .15) drawHoldRing(p.x, p.y, (held - .15) / .35, WHITE, held >= .5);
      }
      again = true;
    }
    // The agent's cursor, on top: shown while it acts, fading once idle.
    const idle = now - ai.lastAt;
    const want = ai.act && idle < 6000 && !state.paused ? 1 : 0;
    ai.shown += (want - ai.shown) * (want ? .25 : .06);
    if (ai.shown > .01) {
      const pose = aiPose(now);
      drawCursor(pose.x, pose.y, (.6 + .05 * ai.shown) * pose.scale, ai.shown, now);
      if (ai.typing) drawTyping(pose.x, pose.y, now);
      again = true;
    } else if (!want) ai.act = null;
    if (again) draw();
  });
}

// ───────────────────────────── actions ─────────────────────────────
// Actions run one after another; a backlog is dropped rather than replayed
// late. A touch whose outcome is unknown is never sent again.
const actions = [];
let acting = false;
const LABELS = { tap: ["Tap", "点按"], long_press: ["Long press", "长按"], gesture: ["Gesture", "手势"], drag: ["Swipe", "滑动"],
  type: ["Typing", "输入"], home: ["Home", "主屏幕"], lock: ["Lock", "锁屏"], unlock: ["Wake", "唤醒"], launch_app: ["Opening the app", "打开 App"],
  power: ["Power", "电源键"], action_button: ["Action button", "操作按钮"], volume: ["Volume", "音量"],
  clipboard: ["Clipboard", "剪贴板"], keep_awake: ["Keep awake", "保持唤醒"], system_screenshot: ["Screenshot", "截图"],
  rotate: ["Rotate", "旋转屏幕"], app_switcher: ["App switcher", "多任务"],
  notification_center: ["Notification Center", "通知中心"], control_center: ["Control Center", "控制中心"], double_tap: ["Double tap", "双击"], swipe: ["Swipe", "滑动"],
  scroll: ["Scroll", "滚动"], clear_text: ["Clear text", "清空文本"], activate_app: ["Switching app", "切换 App"],
  terminate_app: ["Closing the app", "关闭 App"], open_url: ["Opening a link", "打开链接"], tap_element: ["Tap", "点按"], find_and_tap: ["Tap", "点按"] };
const label = (m) => (LABELS[m] || [m, m])[zh ? 1 : 0];
// `hooks` hears what became of it: start (sent now), done, drop (never sent).
function act(method, params = {}, hooks = {}) {
  if (actions.length > 6) dropActions();
  actions.push([method, params, hooks]);
  record(method, params);
  pumpActions();
}
function dropActions() {
  for (const [, , hooks] of actions.splice(0)) if (hooks.drop) hooks.drop();
}
async function pumpActions() {
  if (acting) return;
  acting = true;
  while (actions.length) {
    const [method, params, hooks] = actions.shift();
    if (hooks.start) hooks.start();
    try { await rpc(method, params); expectFrame(); }
    catch (e) { if (hooks.drop) hooks.drop(); if (!actionFailed(method, e)) { if (hooks.done) hooks.done(); break; } }
    if (hooks.done) hooks.done();
    if (treeOpen() || wireOn()) scheduleTree(500);
  }
  acting = false;
}
// What to tell the person, and whether the queue may go on.
function actionFailed(method, e) {
  if (e instanceof AuthError) { dropActions(); needPair(); return false; }
  const d = (e && e.data) || {};
  if (d.code === "paused_by_owner") { dropActions(); onState({ ...state, paused: true }); return false; }
  if (d.outcome === "unknown" || d.outcome === "queued" || !e.code) {
    // A dropped connection or a late reply: it may have landed. Stop, don't resend.
    dropActions();
    snack(t("unknownOutcome", label(method)));
    return false;
  }
  snack(t("failedAction", label(method), (e.message || "").slice(0, 120)));
  return true;
}

// ───────────────────────────── control ─────────────────────────────
// Anyone paired may operate; the pill says how many watch and operate, and
// opens everyone's own log of actions.
let state = { paused: false, people: [], hidden: false, source: "" };
// The input channel: `info` is device_info's coredevice block (availability
// and why), `backend` is the channel the last gesture actually used. The
// top-left status line shows whichever is fresher.
let channel = { info: null, backend: "" };
let pageVersion = 0;
function onState(s) {
  const was = state;
  // A newer page was pushed to the phone (page_update): offer it.
  if (s.page) {
    if (!pageVersion) pageVersion = s.page;
    else if (s.page !== pageVersion) { pageVersion = s.page; snack(t("pageUpdated"), [t("reload"), () => location.reload()], true); }
  }
  state = { paused: !!s.paused, people: Array.isArray(s.people) ? s.people : [], hidden: !!s.hidden, source: s.source || "" };
  if (state.source !== was.source) { if (was.source) note("source", state.source); renderSub(); }
  const prevLan = lanEndpoints.join(",");
  lanEndpoints = Array.isArray(s.lan) ? s.lan.filter((e) => typeof e === "string") : [];
  if (lanEndpoints.join(",") !== prevLan && device.id) rememberThisDevice();
  if (apiBase && !lanEndpoints.some((e) => apiBase === "http://" + e + "/")) dropDirect("the phone left the LAN");
  else tryDirect();
  hiddenScreen = state.hidden && !state.paused;
  $("paused-msg").hidden = !state.paused;
  $("paused-msg").querySelector("span").textContent = t("paused");
  $("paused-msg").querySelector("span").style.whiteSpace = "pre-line";
  $("hidden-tag").hidden = !hiddenScreen;
  $("hidden-tag").textContent = t("hiddenTag");
  renderPeople();
  if (peopleView) peopleView();
  aiActive(false);
  // The phone repeats its state every few seconds: read the tree again only
  // when the outlines just came on or the pause just ended.
  if (wireOn() && !state.paused && (was.paused || was.hidden !== state.hidden)) loadTree();
  draw();
}
function renderPeople() {
  const pill = $("people"), long = pill.querySelector(".long"), short = pill.querySelector(".short");
  pill.className = "pill";
  if (state.paused) {
    pill.hidden = false; pill.classList.add("other");
    long.textContent = t("pausedPill"); short.replaceChildren(PAUSE_ICON.cloneNode(true));
    return;
  }
  const ops = state.people.filter((p) => p.operating), watching = state.people.filter((p) => p.watching).length;
  pill.hidden = !state.people.length;
  const text = [ops.length && t("operatingN", ops.length), watching && t("watchingN", watching)].filter(Boolean).join(" · ");
  if (text !== long.textContent && long.textContent) bump(pill);
  pill.title = long.textContent = text;
  // Narrow screens: an icon and a count each.
  short.replaceChildren(...(ops.length ? [HAND_ICON.cloneNode(true), String(ops.length)] : []),
                        ...(watching ? [EYE_ICON.cloneNode(true), String(watching)] : []));
  if (ops.some((p) => p.tok !== tok)) pill.classList.add("other");
  else if (ops.length) pill.classList.add("mine");
}
const icon = (d) => { const e = document.createElementNS("http://www.w3.org/2000/svg", "svg"); e.setAttribute("viewBox", "0 0 24 24"); e.innerHTML = d; return e; };
const EYE_ICON = icon('<path d="M2 12s3.6-7 10-7 10 7 10 7-3.6 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/>');
const HAND_ICON = icon('<path d="M9 11V5.5a1.5 1.5 0 0 1 3 0V11M12 10V4.5a1.5 1.5 0 0 1 3 0V11M15 10.5V6.5a1.5 1.5 0 0 1 3 0V15a6 6 0 0 1-6 6h-.5a6 6 0 0 1-4.8-2.4L4 14.5a1.5 1.5 0 0 1 2.3-1.9L9 15V8.5a1.5 1.5 0 0 0-3 0"/>');
const PAUSE_ICON = icon('<circle cx="12" cy="12" r="9"/><path d="M10 9v6M14 9v6"/>');
let peopleView = null;
$("people").addEventListener("click", async () => {
  const list = el("div", { class: "people" }), open = new Set();
  let logs = [];
  const clock = (at) => new Date(at * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
  const render = () => {
    const byTok = new Map(logs.map((l) => [l.tok, l.actions || []]));
    const rows = state.people.map((p) => ({ ...p }));
    for (const l of logs) if (!rows.some((p) => p.tok === l.tok)) rows.push({ tok: l.tok, name: l.name, kind: l.kind, gone: true });
    list.replaceChildren(...rows.map((p) => {
      const entries = byTok.get(p.tok) || [], name = p.tok === tok ? t("you") : p.name || p.tok;
      const box = el("div", { class: "person" }, el("div", { class: "top", onclick: () => {
        if (!open.delete(p.tok)) open.add(p.tok);
        render();
      } },
        el("div", { class: "avatar" + (p.kind === "agent" ? " agent" : ""), text: p.kind === "agent" ? "AI" : [...name][0].toUpperCase() }),
        el("div", { class: "t" },
          el("div", { class: "title" }, name, p.kind === "agent" && el("i", { class: "chip", text: t("agent") })),
          el("div", { class: "summary", text: t(p.gone ? "gone" : p.operating ? "operatingNow" : "watchingNow", Math.max(p.actions || 0, entries.length)) })),
        el("i", { class: "status-dot" + (p.operating ? " on" : "") })));
      if (open.has(p.tok)) box.append(el("div", { class: "log" }, ...(entries.length ? entries.slice().reverse().map((a) =>
        el("div", {}, el("time", { text: clock(a.at) }), el("span", { text: label(a.method) + (a.detail ? " " + a.detail : "") }),
           a.outcome !== "applied" && el("b", { class: a.outcome === "sent" ? "" : "bad", text: t("o_" + a.outcome) })))
        : [el("div", { class: "empty", text: t("noActions") })])));
      return box;
    }));
  };
  const load = async () => {
    try { logs = (await rpc("control", { action: "log", limit: 200 })).logs || []; render(); }
    catch (e) { if (e instanceof AuthError) needPair(); }
  };
  peopleView = render;
  render(); load();
  const timer = setInterval(load, 3000);
  await modal({ title: t("people"), sheet: true, body: [list], buttons: [[t("done"), null, true]] });
  clearInterval(timer);
  peopleView = null;
});

// ───────────────────────────── input ─────────────────────────────
function rawPoint(ev) {
  const r = overlay.getBoundingClientRect();
  if (!r.width || !r.height) return { x: 0, y: 0, outside: true };
  const u = (ev.clientX - r.left) / r.width, v = (ev.clientY - r.top) / r.height;
  return {
    x: Math.round(u * points.w * 10) / 10,
    y: Math.round(v * points.h * 10) / 10,
    outside: u < 0 || u > 1 || v < 0 || v > 1,
  };
}
function clampPoint(p, pad = 1) {
  const w = Math.max(points.w, pad * 2), h = Math.max(points.h, pad * 2);
  return {
    x: Math.round(Math.min(Math.max(p.x, pad), w - pad) * 10) / 10,
    y: Math.round(Math.min(Math.max(p.y, pad), h - pad) * 10) / 10,
  };
}
function toPoint(ev) { return clampPoint(rawPoint(ev), 1); }
// Fit a gesture path that went outside the screen frame back into the safe
// interior [pad, w - pad] × [pad, h - pad] while keeping its full travel
// span and end-of-stroke velocity intact (rather than flattening out-of-bounds
// motion against the screen edge and zeroing lift-off momentum).
function fitPath(path, pad = 2) {
  if (!path.length || !points.w || !points.h) return path;
  const minB = pad, maxW = Math.max(points.w - pad, minB), maxH = Math.max(points.h - pad, minB);
  const availW = Math.max(maxW - minB, 1), availH = Math.max(maxH - minB, 1);
  let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
  for (const p of path) {
    if (p.x < minX) minX = p.x;
    if (p.x > maxX) maxX = p.x;
    if (p.y < minY) minY = p.y;
    if (p.y > maxY) maxY = p.y;
  }
  const spanX = maxX - minX, spanY = maxY - minY;
  const outX = minX < minB || maxX > maxW, outY = minY < minB || maxY > maxH;
  const dx = !outX ? 0 : spanX <= availW ? (minX < minB ? minB - minX : maxW - maxX) : 0;
  const dy = !outY ? 0 : spanY <= availH ? (minY < minB ? minB - minY : maxH - maxY) : 0;
  return path.map((p) => {
    const nx = !outX ? p.x : spanX <= availW ? p.x + dx : minB + ((p.x - minX) / spanX) * availW;
    const ny = !outY ? p.y : spanY <= availH ? p.y + dy : minB + ((p.y - minY) / spanY) * availH;
    return {
      x: Math.round(Math.min(Math.max(nx, minB), maxW) * 10) / 10,
      y: Math.round(Math.min(Math.max(ny, minB), maxH) * 10) / 10,
      t: p.t,
    };
  });
}
// Every finger on the screen, with its path. When the last one lifts: a tap
// or long press for one finger that stayed put, otherwise one gesture with
// each finger's real path (a curved drag, a pinch, a two-finger hold).
// Alt/Option while dragging with a mouse mirrors a second finger: a pinch.
const fingers = new Map();
let gestureStart = 0, pinch = false;
const since = () => Math.round((performance.now() - gestureStart)) / 1000;
function pruneStaleFingers(isMouse) {
  const now = performance.now();
  for (const [id, g] of fingers.entries()) {
    if ((isMouse && g.pointerType === "mouse") || now - g.down > 8000) fingers.delete(id);
  }
}
overlay.addEventListener("pointerdown", (ev) => {
  if (!points.w || state.paused || (ev.button !== 0 && ev.pointerType === "mouse")) return;
  pruneStaleFingers(ev.pointerType === "mouse");
  try { overlay.setPointerCapture(ev.pointerId); } catch (_) { /* a pointer the browser no longer tracks */ }
  if (!fingers.size) { gestureStart = performance.now(); pinch = ev.altKey && ev.pointerType === "mouse"; }
  const p = toPoint(ev);
  fingers.set(ev.pointerId, {
    path: [{ x: p.x, y: p.y, t: since() }],
    moved: false, outside: false, pointerType: ev.pointerType,
    px: ev.clientX, py: ev.clientY, down: performance.now(), up: false,
  });
  draw();
});
// Every sample the browser has (a touch screen or a fast mouse reports
// several per frame). The phone moves a finger in a straight line from one
// sample to the next over the time between them, so a pause would play
// back as a slow drift: one that ends gets a sample where it began.
function onPointerMove(ev) {
  const f = fingers.get(ev.pointerId);
  if (!f) {
    if (ev.target === overlay && (treeOpen() || wireOn())) hover(toPoint(ev));
    return;
  }
  if (f.up) return;
  if (ev.pointerType === "mouse" && (ev.buttons & 1) === 0) { lift(ev, false); return; }
  if (!f.moved && Math.hypot(ev.clientX - f.px, ev.clientY - f.py) > 6) f.moved = true;
  if (!f.moved) return;
  const list = ev.getCoalescedEvents ? ev.getCoalescedEvents() : [];
  for (const e of list.length ? list : [ev]) {
    const p = rawPoint(e), tt = Math.round(e.timeStamp && e.timeStamp >= gestureStart ? e.timeStamp - gestureStart : performance.now() - gestureStart) / 1000;
    f.outside = p.outside;
    const last = f.path[f.path.length - 1];
    if (tt - last.t < 0.008 || (p.x === last.x && p.y === last.y)) continue;
    if (tt - last.t > 0.05 && f.path.length > 1) f.path.push({ x: last.x, y: last.y, t: Math.round((tt - 0.016) * 1000) / 1000 });
    f.path.push({ x: p.x, y: p.y, t: tt });
  }
  draw();
}
addEventListener("pointermove", onPointerMove, { passive: true });
function lift(ev, cancelled) {
  const f = fingers.get(ev.pointerId);
  if (!f || f.up) return;
  // If the browser cancels a touch because the finger crossed outside the
  // element or viewport, still complete the swipe if the finger already moved.
  if (cancelled && !f.moved) {
    fingers.delete(ev.pointerId);
    if (fingers.size && [...fingers.values()].every((g) => g.up)) finishGesture();
    draw();
    return;
  }
  const p = f.moved ? rawPoint(ev) : toPoint(ev), last = f.path[f.path.length - 1];
  // A finger that rested before lifting leaves with no speed; past a third
  // of a second more rest changes nothing but how long the phone waits. A
  // finger that lifts while still moving (< 80 ms since the last move sample)
  // lifts right on that sample so iOS keeps its flick velocity.
  const rest = since() - last.t;
  if (f.path.length < 2 || p.x !== last.x || p.y !== last.y || rest >= 0.08) {
    f.path.push({ x: p.x, y: p.y, t: Math.max(Math.min(since(), last.t + 0.35), last.t + 0.01) });
  }
  f.up = true;
  if ([...fingers.values()].every((g) => g.up)) finishGesture();
  if (ev.pointerType === "mouse") focusKeyboard();
}
addEventListener("pointerup", (ev) => lift(ev, false));
addEventListener("pointercancel", (ev) => lift(ev, true));
overlay.addEventListener("lostpointercapture", (ev) => {
  const f = fingers.get(ev.pointerId);
  if (!f || f.up) return;
  if (ev.pointerType !== "mouse" || (ev.buttons & 1) === 0) lift(ev, false);
});
addEventListener("blur", () => {
  if (!fingers.size) return;
  if ([...fingers.values()].some((f) => f.moved)) {
    for (const f of fingers.values()) f.up = true;
    finishGesture();
  } else {
    fingers.clear();
    draw();
  }
});
function mirror(path) {
  const o = path[0];
  return path.map((q) => ({ x: Math.min(Math.max(2 * o.x - q.x, 1), points.w - 1),
                           y: Math.min(Math.max(2 * o.y - q.y, 1), points.h - 1), t: q.t }));
}
function thin(path) {
  if (path.length <= 120) return path;
  const step = path.length / 119, out = [];
  for (let i = 0; i < 119; i++) out.push(path[Math.floor(i * step)]);
  out.push(path[path.length - 1]);
  return out;
}
function finishGesture() {
  const list = [...fingers.values()];
  fingers.clear();
  const single = list.length === 1 && !list[0].moved && !pinch;
  if (single) {
    const p = clampPoint(list[0].path[0], 1), held = (performance.now() - list[0].down) / 1000;
    fx.push(rippleFx(p.x, p.y, WHITE));
    if (held >= 0.5) act("long_press", { x: p.x, y: p.y, duration: Math.min(held, 5), settle: false, manual: true });
    else act("tap", { x: p.x, y: p.y, settle: false, manual: true });
    draw();
    return;
  }
  let paths = list.map((f) => fitPath(f.path, 2));
  if (pinch && paths.length === 1) paths.push(mirror(paths[0]));
  paths = paths.map(thin);
  act("gesture", { fingers: paths, manual: true });
  draw();
}
overlay.addEventListener("contextmenu", (ev) => {
  ev.preventDefault();
  if (state.paused) return;
  const p = toPoint(ev);
  fx.push(rippleFx(p.x, p.y, WHITE));
  act("long_press", { x: p.x, y: p.y, duration: 1, settle: false, manual: true });
});
// Wheel and trackpad. What turns while one scroll is on its way is gathered
// and sent as the next, so a long scroll never piles up behind itself (it
// used to: a queue of drags, then all of them dropped at once). Vertical
// scrolls rest before lifting, so the content moves by what the wheel
// turned and no more (a trackpad sends its own momentum as more wheel);
// sideways ones lift while moving, so pages and carousels turn.
let wheel = null, wheeling = false, wheelTimer = 0;
overlay.addEventListener("wheel", (ev) => {
  ev.preventDefault();
  if (!points.w || state.paused) return;
  const r = overlay.getBoundingClientRect(), scale = points.h / r.height;
  const unit = ev.deltaMode === 1 ? 16 : ev.deltaMode === 2 ? r.height : 1;
  if (!wheel) wheel = { at: toPoint(ev), dx: 0, dy: 0, since: performance.now() };
  wheel.dx -= ev.deltaX * unit * scale; wheel.dy -= ev.deltaY * unit * scale;
  if (ev.shiftKey && !ev.deltaX) { wheel.dx += wheel.dy; wheel.dy = 0; }
  if (!wheelTimer) wheelTimer = setTimeout(sendWheel, 50);
}, { passive: false });
function sendWheel() {
  wheelTimer = 0;
  if (wheeling || !wheel) return;
  const w = wheel, side = Math.abs(w.dx) > Math.abs(w.dy);
  const d = side ? w.dx : w.dy, len = side ? points.w : points.h;
  // Too little for the phone to count as a scroll: wait for more, a while.
  if (Math.abs(d) < 12) {
    if (performance.now() - w.since > 600) wheel = null;
    else wheelTimer = setTimeout(sendWheel, 80);
    return;
  }
  wheel = null;
  const span = Math.min(Math.abs(d), len * 0.7) * Math.sign(d), margin = Math.min(40, len * .1);
  const at = side ? w.at.x : w.at.y;
  // Start where the whole drag stays on the screen, centred on the pointer.
  const from = Math.min(Math.max(at - span / 2, margin + Math.max(0, -span)), len - margin - Math.max(0, span));
  const other = Math.min(Math.max(side ? w.at.y : w.at.x, margin), (side ? points.h : points.w) - margin);
  const dur = Math.min(Math.max(Math.abs(span) / 1600, 0.1), 0.3), n = Math.max(4, Math.round(dur / 0.016));
  const path = [];
  for (let i = 0; i <= n; i++) {
    const k = easeInOut(i / n), v = Math.round((from + span * (side ? i / n : k)) * 10) / 10;
    path.push(side ? { x: v, y: other, t: Math.round(dur * i / n * 1000) / 1000 } : { x: other, y: v, t: Math.round(dur * i / n * 1000) / 1000 });
  }
  const end = path[path.length - 1];
  if (!side) for (const s of [.04, .08, .12]) path.push({ ...end, t: Math.round((dur + s) * 1000) / 1000 });
  else path.push({ ...end, t: Math.round((dur + .01) * 1000) / 1000 });
  wheeling = true;
  const next = () => { wheeling = false; if (wheel && !wheelTimer) wheelTimer = setTimeout(sendWheel, 0); };
  act("gesture", { fingers: [path], manual: true }, {
    done: next,
    drop: next,
  });
  draw();
}

// Typing: a hidden field takes the keys (and the input method's composed
// text), and they go to the phone in short batches.
const kbd = $("kbd");
let composing = false, typed = "", typeTimer = 0, keyboardOn = false;
const desktop = matchMedia("(pointer: fine)").matches;
function focusKeyboard() { if (desktop || keyboardOn) kbd.focus({ preventScroll: true }); }
function flushTyping() {
  clearTimeout(typeTimer);
  if (!typed) return;
  const text = typed; typed = "";
  act("type", { text, fast: true, settle: false, manual: true });
}
function typeText(s) { typed += s; clearTimeout(typeTimer); typeTimer = setTimeout(flushTyping, 90); }
kbd.addEventListener("compositionstart", () => { composing = true; });
kbd.addEventListener("compositionend", (ev) => { composing = false; if (ev.data) typeText(ev.data); kbd.value = ""; });
kbd.addEventListener("input", (ev) => {
  if (composing || ev.isComposing) return;
  if (ev.inputType === "insertText" && ev.data) typeText(ev.data);
  else if (ev.inputType === "insertLineBreak") typeText("\n");
  kbd.value = "";
});
kbd.addEventListener("keydown", (ev) => {
  if (composing || ev.isComposing || ev.keyCode === 229) return;
  if (ev.key === "Backspace") { ev.preventDefault(); typeText("\b"); }
  else if (ev.key === "Enter") { ev.preventDefault(); typeText("\n"); }
  else if (ev.key === "Tab") { ev.preventDefault(); typeText("\t"); }
});
kbd.addEventListener("paste", (ev) => {
  const s = ev.clipboardData && ev.clipboardData.getData("text");
  if (s) { ev.preventDefault(); typeText(s); }
});

async function openApp() {
  const input = el("input", { class: "keyfield", type: "text", placeholder: t("appPrompt"), autocomplete: "off", spellcheck: "false" });
  input.style.fontFamily = "var(--font)";
  const name = await modal({ title: t("app"), body: [(close) => {
    input.addEventListener("keydown", (e) => { if (e.key === "Enter") close(input.value); });
    return input;
  }], buttons: [[t("close"), null], [t("app"), "go", true]] }).then((v) => v === "go" ? input.value : v);
  if (!name || !name.trim()) return;
  try {
    const found = await rpc("resolve_app", { text: name.trim(), distance: 3 });
    const app = (found.apps || []).find((a) => a.installed_here !== false) || (found.apps || [])[0];
    if (!app) return snack(t("notFound", name));
    act("launch_app", { bundle_id: app.bundle_id });
  } catch (e) { if (e instanceof AuthError) needPair(); else snack(e.message); }
}
// Physical side buttons on the phone frame + toolbar actions for Power and
// Action button. If the phone's runner predates the `power` RPC (-32601),
// fall back to `is_locked` → `home` (wake) / `lock` (sleep) so the button
// works even before the app binary is reinstalled.
async function triggerPower(duration = 0.005) {
  if (state.paused) return;
  const dur = Math.min(Math.max(duration, 0.005), 5);
  record("power", { duration: dur, manual: true });
  try {
    await rpc("power", { duration: dur, manual: true });
    expectFrame();
    setTimeout(askKeyframe, 350);
  } catch (e) {
    if (e && e.code === -32601) {
      try {
        const st = await rpc("is_locked");
        if (st && st.locked) {
          await rpc("home", { manual: true });
          expectFrame();
          setTimeout(askKeyframe, 350);
          return;
        }
      } catch (e2) { actionFailed("power", e2); return; }
    }
    actionFailed("power", e);
  }
}
async function triggerActionButton(duration = 0.5) {
  if (state.paused) return;
  const dur = Math.min(Math.max(duration, 0.05), 5);
  act("action_button", { duration: dur, manual: true });
}
function bindHoldButton(btn, onRelease) {
  if (!btn) return;
  let downAt = 0;
  const finish = (ev, cancelled) => {
    if (!downAt) return;
    const held = (performance.now() - downAt) / 1000;
    downAt = 0;
    btn.classList.remove("pressing");
    if (!cancelled) onRelease(held, ev);
  };
  btn.addEventListener("pointerdown", (ev) => {
    if (state.paused || (ev.pointerType === "mouse" && ev.button !== 0)) return;
    ev.preventDefault(); ev.stopPropagation();
    try { btn.setPointerCapture(ev.pointerId); } catch (_) {}
    downAt = performance.now();
    btn.classList.add("pressing");
  });
  btn.addEventListener("pointerup", (ev) => finish(ev, false));
  btn.addEventListener("pointercancel", (ev) => finish(ev, true));
  btn.addEventListener("lostpointercapture", (ev) => finish(ev, false));
}
function bindRepeatButton(btn, stepFn) {
  if (!btn) return;
  let active = false, delayTimer = 0, repeatTimer = 0;
  const stop = () => {
    if (!active) return;
    active = false;
    clearTimeout(delayTimer); clearInterval(repeatTimer);
    btn.classList.remove("pressing");
  };
  btn.addEventListener("pointerdown", (ev) => {
    if (state.paused || (ev.pointerType === "mouse" && ev.button !== 0)) return;
    ev.preventDefault(); ev.stopPropagation();
    try { btn.setPointerCapture(ev.pointerId); } catch (_) {}
    active = true;
    btn.classList.add("pressing");
    stepFn();
    delayTimer = setTimeout(() => {
      if (active) repeatTimer = setInterval(stepFn, 220);
    }, 360);
  });
  btn.addEventListener("pointerup", stop);
  btn.addEventListener("pointercancel", stop);
  btn.addEventListener("lostpointercapture", stop);
}
bindHoldButton($("hw-power"), (held) => triggerPower(held >= 0.55 ? Math.round(held * 10) / 10 : 0.005));
bindHoldButton($("hw-action"), (held, ev) => {
  const dur = ev && ev.shiftKey ? 0.05 : held >= 0.55 ? Math.round(held * 10) / 10 : 0.5;
  triggerActionButton(dur);
});
bindRepeatButton($("hw-volup"), () => act("volume", { direction: "up", manual: true }));
bindRepeatButton($("hw-voldown"), () => act("volume", { direction: "down", manual: true }));

// One ordered list of rail actions. The first RAIL_PRIMARY stay on the bar;
// the rest live in "More". The order is per browser, and Sort changes it.
function runRailAction(id, b) {
  switch (id) {
    case "home": act("home", { manual: true }); break;
    case "switcher": act("app_switcher", { manual: true }); break;
    case "rotate": act("rotate", { manual: true }); break;
    case "notifications": act("notification_center", { manual: true }); break;
    case "controls": act("control_center", { manual: true }); break;
    case "volup": act("volume", { direction: "up", manual: true }); break;
    case "voldown": act("volume", { direction: "down", manual: true }); break;
    case "power": triggerPower(0.005); break;
    case "action": triggerActionButton(0.5); break;
    case "more": openMore(); break;
    case "clipboard": openClipboard(); break;
    case "shot": systemScreenshot(); break;
    case "app": openApp(); break;
    case "keyboard":
      keyboardOn = !keyboardOn; if (b) b.classList.toggle("on", keyboardOn);
      if (keyboardOn) kbd.focus({ preventScroll: true }); else kbd.blur();
      break;
    case "wire":
      wireManual = !wireManual; if (b) b.classList.toggle("on", wireManual);
      if (wireOn()) loadTree(); else draw();
      break;
  }
}
$("tools").addEventListener("click", (ev) => {
  const b = ev.target.closest("[data-act]");
  if (b) runRailAction(b.dataset.act, b);
});

// ───────────────────────────── view tree ─────────────────────────────
const LINE = /^( *)([A-Za-z0-9]+)(?:, label: '(.*?)')?(?:, value: '(.*?)')?(?:, id: '(.*?)')?, \{\{(-?\d+), (-?\d+)\}, \{(-?\d+), (-?\d+)\}\}/;
function parseTree(src) {
  const out = [];
  for (const line of src.split("\n")) {
    const m = LINE.exec(line);
    if (!m) continue;
    out.push({ depth: m[1].length / 2, type: m[2], label: m[3] || "", value: m[4] || "", id: m[5] || "",
               x: +m[6], y: +m[7], w: +m[8], h: +m[9] });
  }
  return out;
}
const treeOpen = () => !$("tree-panel").hidden;
let treeTimer = 0, treeBusy = false;
function scheduleTree(ms) { clearTimeout(treeTimer); treeTimer = setTimeout(loadTree, ms); }
async function loadTree() {
  if (state.paused) return;
  if (treeBusy) return scheduleTree(400);
  treeBusy = true;
  try {
    const r = await rpc("page_source", { visible_only: true });
    nodes = parseTree(r.source || "");
    renderTree();
    $("tree-foot").textContent = t("nodes", nodes.length);
  } catch (e) {
    if (e instanceof AuthError) { treeBusy = false; return needPair(); }
    $("tree-foot").textContent = t("treeErr", e.message);
  }
  treeBusy = false;
  draw();
  if (wireOn()) scheduleTree(hiddenScreen ? 1500 : 2500);
}
function renderTree() {
  const list = $("tree"), q = $("tree-filter").value.trim().toLowerCase();
  list.textContent = "";
  const frag = document.createDocumentFragment();
  nodes.forEach((n, i) => {
    const text = n.label || n.value || n.id;
    if (q && !(text + " " + n.type).toLowerCase().includes(q)) return;
    const row = el("div", { class: "node" + (text ? "" : " empty") },
      el("div", { class: "t" }, el("b", { text: text || n.type }), el("span", { text: text ? n.type : n.w + "×" + n.h })));
    row.style.paddingLeft = (16 + Math.min(n.depth, 24) * 10) + "px";
    row.dataset.i = i;
    frag.append(row);
  });
  list.append(frag);
}
$("tree").addEventListener("mouseover", (ev) => {
  const row = ev.target.closest(".node");
  hot = row ? nodes[+row.dataset.i] : null; draw();
});
$("tree").addEventListener("mouseleave", () => { hot = null; draw(); });
$("tree").addEventListener("click", (ev) => {
  const row = ev.target.closest(".node");
  if (!row) return;
  const n = nodes[+row.dataset.i];
  if (n.w <= 0 || n.h <= 0) return;
  const x = n.x + n.w / 2, y = n.y + n.h / 2;
  fx.push(rippleFx(x, y, WHITE)); draw();
  act("tap", { x, y, settle: false, manual: true });
});
$("tree-filter").addEventListener("input", renderTree);
$("tree-refresh").addEventListener("click", loadTree);
// Under the pointer: the smallest element containing it.
function hover(p) {
  let best = null;
  for (const n of nodes) {
    if (n.w <= 0 || n.h <= 0 || p.x < n.x || p.y < n.y || p.x > n.x + n.w || p.y > n.y + n.h) continue;
    if (!best || n.w * n.h <= best.w * best.h) best = n;
  }
  if (best === hot) return;
  hot = best; draw();
  for (const e of document.querySelectorAll(".node.hot")) e.classList.remove("hot");
  if (best) {
    const row = document.querySelector('.node[data-i="' + nodes.indexOf(best) + '"]');
    if (row) { row.classList.add("hot"); row.scrollIntoView({ block: "nearest" }); }
  }
}
overlay.addEventListener("pointerleave", () => { if (!fingers.size) { hot = null; draw(); } });
function setTree(open) {
  const panel = $("tree-panel");
  // In a drawer or sheet it slides away; beside the screen it just goes.
  if (!open && !panel.hidden && getComputedStyle(panel).position === "fixed") {
    leave(panel, "closing", () => { panel.hidden = true; setTimeout(sizeOverlay, 0); });
    $("btn-tree").classList.remove("on");
    hot = null; draw();
    return;
  }
  panel.hidden = !open;
  $("btn-tree").classList.toggle("on", open);
  if (open) loadTree(); else { hot = null; draw(); }
  setTimeout(sizeOverlay, 0);
}
$("btn-tree").addEventListener("click", () => setTree(!treeOpen()));
$("tree-close").addEventListener("click", () => setTree(false));

// ───────────────────────────── settings ─────────────────────────────
const RAIL_ACTIONS = [
  ["home", "home", '<path d="M4 11l8-7 8 7v9h-5v-6H9v6H4z"/>'],
  ["switcher", "switcher", '<rect x="8" y="3" width="12" height="14" rx="2.5"/><path d="M4 7v11a3 3 0 0 0 3 3h9"/>'],
  ["keyboard", "keyboard", '<rect x="3" y="6" width="18" height="12" rx="3"/><path d="M7 10h.01M11 10h.01M15 10h.01M7 14h10"/>'],
  ["voldown", "voldown", '<path d="M4 9v6h4l5 4V5L8 9H4z"/><path d="M16 9a4 4 0 0 1 0 6"/>'],
  ["volup", "volup", '<path d="M4 9v6h4l5 4V5L8 9H4z"/><path d="M16 8a5 5 0 0 1 0 8M18.5 5.5a9 9 0 0 1 0 13"/>'],
  ["power", "power", '<path d="M12 3v9"/><path d="M7.05 6.05a7 7 0 1 0 9.9 0"/>'],
  ["action", "action", '<rect x="6" y="4" width="12" height="16" rx="6"/><circle cx="12" cy="12" r="2.5" fill="currentColor"/>'],
  ["notifications", "notifications", '<path d="M6 16V11a6 6 0 0 1 12 0v5l1.5 2h-15z"/><path d="M10 20.5a2 2 0 0 0 4 0"/>'],
  ["controls", "controls", '<rect x="3" y="4" width="8" height="8" rx="4"/><rect x="13" y="4" width="8" height="8" rx="2.5"/><rect x="3" y="14" width="8" height="6" rx="2.5"/><rect x="13" y="14" width="8" height="6" rx="3"/>'],
  ["rotate", "rotate", '<rect x="3" y="10" width="14" height="10" rx="2.5"/><path d="M11 3.5a8 8 0 0 1 9 7.5"/><path d="M21 7.5l-1 3.5-3.4-1.3"/>'],
  ["app", "app", '<rect x="4" y="4" width="6" height="6" rx="1.8"/><rect x="14" y="4" width="6" height="6" rx="1.8"/><rect x="4" y="14" width="6" height="6" rx="1.8"/><path d="M17 14v6M14 17h6"/>'],
  ["clipboard", "clipboard", '<rect x="5" y="4" width="14" height="17" rx="2.5"/><path d="M9 4.5V3h6v1.5M9 10h6M9 14h6"/>'],
  ["shot", "systemShot", '<path d="M4 8h3l1.5-2h7L17 8h3v11H4z"/><circle cx="12" cy="13" r="3.5"/>'],
  ["wire", "wire", '<rect x="4" y="3" width="16" height="18" rx="3"/><path d="M4 9h16M10 9v12"/>'],
];
/// How many actions stay on the bar on a narrow screen; the rest go to More.
const RAIL_PRIMARY = 5;
const railDefaults = RAIL_ACTIONS.map(([id]) => id);
let railOrder = (() => {
  try {
    const saved = JSON.parse(prefs.get("railOrder") || "null");
    if (Array.isArray(saved)) {
      const known = new Set(railDefaults);
      const kept = saved.filter((id) => known.has(id));
      for (const id of railDefaults) if (!kept.includes(id)) kept.push(id);
      if (kept.length === railDefaults.length) return kept;
    }
  } catch (_) {}
  return railDefaults.slice();
})();
const railSpec = (id) => RAIL_ACTIONS.find(([a]) => a === id);
function saveRailOrder() { prefs.set("railOrder", JSON.stringify(railOrder)); }
function railButton(id, inMore) {
  const [, tip, path] = railSpec(id);
  const b = el("button", { class: "iconbtn labeled", "data-act": id, "data-tip": tip });
  if (inMore) b.dataset.more = "";
  b.append(icon(path), el("span", { class: "lbl", text: t(tip) }));
  return b;
}
function renderRail() {
  const tools = $("tools");
  tools.replaceChildren(...railOrder.map((id, i) => railButton(id, i >= RAIL_PRIMARY)));
  const more = el("button", { class: "iconbtn more labeled", "data-act": "more", "data-tip": "more" });
  more.append(icon('<path d="M6 12h.01M12 12h.01M18 12h.01"/>'), el("span", { class: "lbl", text: t("more") }));
  tools.append(more);
  applyLabels();
}
function moveRail(id, delta) {
  const i = railOrder.indexOf(id), j = i + delta;
  if (i < 0 || j < 0 || j >= railOrder.length) return;
  railOrder.splice(j, 0, railOrder.splice(i, 1)[0]);
  saveRailOrder();
  renderRail();
}
renderRail();
for (const b of document.querySelectorAll(".topbar .iconbtn[data-tip]")) {
  b.classList.add("labeled");
  b.append(el("span", { class: "lbl", text: b.title }));
}
function applyLabels() {
  document.body.classList.remove("labels-icon", "labels-text", "labels-both");
  document.body.classList.add("labels-" + settings.labels);
  setTimeout(sizeOverlay, 0);
}
applyLabels();
$("btn-settings").addEventListener("click", () => {
  const row = (title, seg) => el("div", { class: "row" }, el("b", { text: title }), seg);
  modal({ title: t("settings"), sheet: true, body: [
    row(t("quality"), segmented([["low", "480p"], ["medium", "720p"], ["high", "1080p"]], settings.quality, (v) => {
      settings.quality = v; prefs.set("quality", v); runStream();
    })),
    row(t("codec"), segmented([["auto", t("auto")], ["h264", "H.264"], ["hevc", "H.265"]], settings.codec, (v) => {
      settings.codec = v; prefs.set("codec", v);
      if (player) player.close();
      player = null;
      runStream();
    })),
    row(t("theme"), segmented([["system", t("system")], ["light", t("light")], ["dark", t("dark")]], settings.theme, (v) => {
      settings.theme = v; prefs.set("theme", v); applyTheme();
    })),
    row(t("labels"), segmented([["icon", t("icons")], ["text", t("words")], ["both", t("both")]], settings.labels, (v) => {
      settings.labels = v; prefs.set("labels", v); applyLabels();
    })),
    row(t("keepAwake"), segmented([["0", t("off")], ["900", "15m"], ["1800", "30m"], ["3600", "60m"]], settings.keepAwake, (v) => {
      settings.keepAwake = v; prefs.set("keepAwake", v);
      rpc("keep_awake", { seconds: Number(v) })
        .then((r) => snack(r.active ? t("keepAwake") : t("off")))
        .catch((e) => snack(e.message || String(e)));
    })),
    (close) => el("div", { class: "comp", onclick: () => { close(null); $("flow-file").click(); } },
      el("div", { class: "t" }, el("div", { class: "title", text: t("replay") }), el("div", { class: "summary", text: t("replayHint") }))),
    (close) => el("div", { class: "comp", onclick: () => { close(null); guide(); } },
      el("div", { class: "t" }, el("div", { class: "title", text: t("guideAgain") }), el("div", { class: "summary", text: t("guideHint") }))),
    (close) => el("div", { class: "comp", onclick: () => { close(null); copyDiagnostics(); } },
      el("div", { class: "t" }, el("div", { class: "title", text: t("copyDiag") }), el("div", { class: "summary", text: t("copyDiagHint") }))),
  ], buttons: [[t("done"), null, true]] });
});
function openMore() {
  const items = railOrder.slice(RAIL_PRIMARY);
  modal({ title: t("more"), sheet: true,
    body: [(close) => el("div", { class: "moregrid" }, ...items.map((id) => {
      const [, tip, path] = railSpec(id);
      return el("button", { class: "moreitem", onclick: () => {
        close(null);
        runRailAction(id, $("tools").querySelector('[data-act="' + id + '"]'));
      } }, icon(path), el("span", { text: t(tip) }));
    })),
    (close) => el("button", { class: "btn sortbtn", onclick: () => { close(null); openSort(); } }, t("sort"))],
    buttons: [[t("done"), null, true]] });
}
function openSort() {
  const list = el("div", { class: "sortlist" });
  const paint = () => {
    const rows = railOrder.map((id, i) => {
      const [, tip, path] = railSpec(id);
      const up = el("button", { class: "sortmove", "aria-label": t("moveUp"), onclick: () => { moveRail(id, -1); paint(); } }, "↑");
      const down = el("button", { class: "sortmove", "aria-label": t("moveDown"), onclick: () => { moveRail(id, 1); paint(); } }, "↓");
      up.disabled = i === 0;
      down.disabled = i === railOrder.length - 1;
      return el("div", { class: "sortrow" }, el("span", { class: "sortico" }, icon(path)),
        el("span", { class: "sortname", text: t(tip) }), up, down);
    });
    list.replaceChildren(...rows.slice(0, RAIL_PRIMARY),
      el("div", { class: "sortcut", text: t("sortCut") }), ...rows.slice(RAIL_PRIMARY));
  };
  paint();
  modal({ title: t("sort"), sheet: true,
    body: [el("div", { class: "summary", text: t("sortHint") }), list],
    buttons: [[t("reset"), "reset"], [t("done"), null, true]] })
    .then((v) => {
      if (v === "reset") { railOrder = railDefaults.slice(); saveRailOrder(); renderRail(); openSort(); }
    });
}
async function openClipboard() {
  const area = el("textarea", { class: "clipboard", rows: "6", placeholder: t("clipboardPlaceholder") });
  const status = el("div", { class: "summary" });
  const send = el("button", { class: "btn primary", text: t("sendToPhone"), onclick: async () => {
    try { const r = await rpc("clipboard", { action: "set", text: area.value }); status.textContent = t("copiedToPhone") + " (" + r.length + ")"; }
    catch (e) { status.textContent = e.message || String(e); }
  }});
  const read = el("button", { class: "btn", text: t("readPhone"), onclick: async () => {
    try { const r = await rpc("clipboard", { action: "get" }); area.value = r.text || ""; status.textContent = t("readFromPhone", String(r.length || 0)); }
    catch (e) { status.textContent = e.message || String(e); }
  }});
  modal({ title: t("clipboard"), sheet: true,
    body: [area, status, el("div", { class: "btnrow" }, read, send)],
    buttons: [[t("done"), null, true]] });
}
async function systemScreenshot() {
  try { await rpc("system_screenshot"); snack(t("systemShotSent")); }
  catch (e) { snack(e.message || String(e)); }
}
async function copyDiagnostics() {
  const text = JSON.stringify({
    page: pageVersion, browser: navigator.userAgent, secure: window.isSecureContext,
    player: player ? player.constructor.name : null, codec_setting: settings.codec, quality: settings.quality,
    decoded_frames: decoded, shown_at: shownAt ? Math.round(shownAt) : 0, now: Math.round(performance.now()),
    hevc_ok: hevcOK, link: $("sub").textContent, direct: apiBase || null, lan: lanEndpoints, source: state.source,
    frames_in: framesIn, presented: player && player.presented ? player.presented() : null,
    frame: diag.frame || null, events: diag.events,
  }, null, 1);
  try { await navigator.clipboard.writeText(text); }
  catch (_) {
    const area = el("textarea", { style: "position:fixed;opacity:0" });
    area.value = text; document.body.append(area); area.select(); document.execCommand("copy"); area.remove();
  }
  snack(t("copied"));
}
$("btn-full").addEventListener("click", () => {
  if (document.fullscreenElement) document.exitFullscreen();
  else ($("app").requestFullscreen || $("app").webkitRequestFullscreen || (() => {})).call($("app"));
});
new ResizeObserver(sizeOverlay).observe(overlay);

// ───────────────────────────── guide ─────────────────────────────
// Shown once per browser: a spotlight on each part of the page in turn.
function guide() {
  const legend = () => el("div", { class: "legend" }, ...[...document.querySelectorAll("#tools [data-tip]")]
    .filter((b) => getComputedStyle(b).display !== "none").map((b) =>
      el("div", {}, b.querySelector("svg").cloneNode(true), el("span", { text: b.title }))));
  const steps = [
    ["screen", "g1t", desktop ? "g1d" : "g1m"], ["tools", "g2t", "g2", legend],
    [wide.matches ? "devices" : ".titles", "g7t", "g7"], [".titles, #people", "g3t", "g3"],
    ["btn-rec", "g4t", "g4"], ["btn-tree", "g5t", "g5"], ["btn-settings", "g6t", "g6"],
  ];
  const block = el("div", { class: "coach-block" }), hole = el("div", { class: "coach" }), card = el("div", { class: "coach-card" });
  document.body.append(block, hole, card);
  let i = 0;
  const end = () => { block.remove(); hole.remove(); card.remove(); removeEventListener("resize", place); prefs.set("guided", "1"); };
  function place() {
    // Every visible element the step names, as one box.
    const boxes = [...document.querySelectorAll(steps[i][0].split(", ").map((q) => /^[.#]/.test(q) ? q : "#" + q).join(", "))]
      .map((e) => e.getBoundingClientRect()).filter((b) => b.width && b.height);
    if (!boxes.length) { if (++i < steps.length) render(); else end(); return; }   // not on screen at this size
    const r = { left: Math.min(...boxes.map((b) => b.left)), top: Math.min(...boxes.map((b) => b.top)),
                right: Math.max(...boxes.map((b) => b.right)), bottom: Math.max(...boxes.map((b) => b.bottom)) };
    r.width = r.right - r.left; r.height = r.bottom - r.top;
    const pad = 6, gap = 14, m = 16, vw = innerWidth, vh = innerHeight;
    Object.assign(hole.style, { left: r.left - pad + "px", top: r.top - pad + "px", width: r.width + 2 * pad + "px", height: r.height + 2 * pad + "px" });
    const cw = card.offsetWidth, ch = card.offsetHeight;
    let x = r.left + r.width / 2 - cw / 2, y;
    if (r.bottom + pad + gap + ch <= vh - m) y = r.bottom + pad + gap;
    else if (r.top - pad - gap - ch >= m) y = r.top - pad - gap - ch;
    else if (r.right + pad + gap + cw <= vw - m) { x = r.right + pad + gap; y = r.top + r.height / 2 - ch / 2; }
    else if (r.left - pad - gap - cw >= m) { x = r.left - pad - gap - cw; y = r.top + r.height / 2 - ch / 2; }
    else y = vh - ch - m;
    card.style.left = Math.min(Math.max(x, m), vw - cw - m) + "px";
    card.style.top = Math.min(Math.max(y, m), vh - ch - m) + "px";
  }
  function render() {
    const [, title, text, extra] = steps[i], last = i === steps.length - 1;
    card.replaceChildren(...[el("div", { class: "step", text: (i + 1) + " / " + steps.length }),
      el("h3", { text: t(title) }), el("p", { text: t(text) }), extra && extra(),
      el("div", { class: "go" }, !last && el("button", { class: "btn text", text: t("skip"), onclick: end }),
        el("button", { class: "btn primary", text: t(last ? "gotIt" : "next"), onclick: () => { if (++i < steps.length) render(); else end(); } }))]
      .filter(Boolean));
    place();
  }
  addEventListener("resize", place);
  render();
}

// ───────────────────────────── recording ─────────────────────────────
// What a person does here, as steps another session can replay: each the
// call it made and the pause before it.
let recording = null, replaying = null;
// "wait" is never recorded, but a recording may be edited to wait for a text
// ({method:"wait", params:{text, timeout}}) before its next step.
const RECORDED = new Set(["tap", "long_press", "gesture", "drag", "type", "home", "lock", "unlock", "power", "action_button", "launch_app", "rotate", "app_switcher", "notification_center", "control_center", "volume", "wait"]);
function record(method, params) {
  if (!recording || replaying || !RECORDED.has(method)) return;
  const now = performance.now();
  recording.steps.push({ method, params, wait: Math.round(now - recording.last) / 1000 });
  recording.last = now;
  const badge = $("btn-rec").querySelector(".badge");
  badge.hidden = false; badge.textContent = recording.steps.length;
  bump(badge);
}
$("btn-rec").addEventListener("click", async () => {
  const btn = $("btn-rec"), badge = btn.querySelector(".badge");
  if (replaying) { replaying.stop = true; return; }
  if (!recording) { recording = { steps: [], last: performance.now() }; btn.classList.add("rec"); return; }
  const steps = recording.steps;
  recording = null; btn.classList.remove("rec"); badge.hidden = true;
  if (!steps.length) return snack(t("recEmpty"));
  const choice = await modal({ title: t("recSaved", steps.length), buttons: [[t("discard"), null], [t("download"), "save"], [t("play"), "play", true]] });
  if (choice === "save") saveFlow(steps);
  if (choice === "play") replayFlow(steps);
});
function saveFlow(steps) {
  const flow = { loopctrl_flow: 1, device: device.name || "", recorded: new Date().toISOString(), steps };
  const a = el("a", { href: URL.createObjectURL(new Blob([JSON.stringify(flow, null, 1)], { type: "application/json" })),
                      download: "loopctrl-" + new Date().toISOString().slice(0, 19).replace(/[:T]/g, "-") + ".json" });
  document.body.append(a); a.click(); a.remove();
}
async function replayFlow(steps) {
  replaying = { stop: false };
  $("btn-rec").classList.add("rec");
  const stop = () => { if (replaying) replaying.stop = true; };
  let i = 0;
  for (; i < steps.length && !replaying.stop; i++) {
    snack(t("replaying", i + 1, steps.length), [t("stop"), stop], true);
    await new Promise((r) => setTimeout(r, Math.min(Math.max(steps[i].wait || 0, 0), 10) * 1000));
    if (replaying.stop) break;
    try { await rpc(steps[i].method, { ...steps[i].params, manual: true }); }
    catch (e) { actionFailed(steps[i].method, e); break; }
  }
  if (i >= steps.length) snack(t("replayDone"));
  else document.querySelector(".snack")?.remove();
  replaying = null;
  $("btn-rec").classList.remove("rec");
}
$("flow-file").addEventListener("change", async () => {
  const file = $("flow-file").files[0];
  $("flow-file").value = "";
  if (!file) return;
  try {
    const flow = JSON.parse(await file.text());
    if (flow.loopctrl_flow !== 1 || !Array.isArray(flow.steps)) throw new Error("format");
    replayFlow(flow.steps.filter((s) => s && RECORDED.has(s.method)));
  } catch (_) { snack(t("badFlow")); }
});

// ───────────────────────────── status ─────────────────────────────
let relayed = location.protocol === "https:", linkUp = false;
function setLink(up) { linkUp = up; renderSub(); renderDevices(); }
let lastDecoded = 0, fps = 0, codecName = "";

// Which channel is driving the phone: CoreDevice (HID over the on-device
// tunnel) or the XCTest fallback. The last gesture that actually ran wins
// over the availability device_info reported, so a fallback shows at once.
function channelName() {
  const input = channel.backend || (channel.info && channel.info.input);
  return input === "xctest" ? "XCTest" : input === "coredevice" ? "CoreDevice" : "";
}
function noteBackend(backend) {
  if (!backend || backend === channel.backend) return;
  channel.backend = backend;
  renderSub();
  // A fallback is worth explaining: ask once for the fresh state + reason.
  if (backend === "xctest") refreshChannelInfo();
}
async function refreshChannelInfo() {
  try {
    const info = await rpc("device_info", {}, true);
    if (info.coredevice) { channel.info = info.coredevice; renderSub(); }
  } catch (_) {}
}

function renderSub() {
  const parts = [linkUp ? t(relayed && !apiBase ? "relay" : "direct") : t("offline")];
  // Right after the link, so a narrow bar truncates codec/fps first.
  if (linkUp) { const name = channelName(); if (name) parts.push(name); }
  // How the phone takes its screen: screenshots, or the system's screen
  // recording while one runs (docs/remote-control.md, "System broadcast").
  if (linkUp && state.source) parts.push(t(state.source === "broadcast" ? "srcBroadcast"
    : state.source === "device" ? "srcDevice" : "srcCapture"));
  if (linkUp && shownAt) parts.push(codecName, fps + " fps", Math.round(lastRTT) + " ms");
  $("sub").textContent = parts.join(" · ");
  const why = channelName() === "XCTest" && channel.info && channel.info.reason;
  if (why) $("sub").title = why; else $("sub").removeAttribute("title");
}
setInterval(() => {
  fps = decoded - lastDecoded; lastDecoded = decoded; renderSub();
  if (player && player.check) player.check();   // also when frames stop coming
}, 1000);
// A quick look at another tab or window keeps the stream: a new one would
// cost a keyframe and start its bitrate low again, every time. Only a page
// hidden for a while lets it go.
let hideTimer = 0;
document.addEventListener("visibilitychange", () => {
  note("page " + document.visibilityState, "");
  if (!key) return;
  clearTimeout(hideTimer);
  if (document.hidden) hideTimer = setTimeout(stopStream, 15000);
  else if (streamAbort) askKeyframe();   // frames may have been skipped meanwhile
  else runStream();
});

// ───────────────────────────── devices ─────────────────────────────
// Every phone opened in this browser on this site, to switch between. Under
// a relay all phones share the site, so each one's page lists the others; a
// phone at another address (a LAN or tailnet IP) can be added by its URL.
// Choosing one switches this page to it: same URL, stream and pairing key,
// without a reload. Each phone keeps its own pairing key.
const pageURL = () => activeURL;
const wide = matchMedia("(min-width: 1100px)");
function readWindowDevices() {
  try {
    if (!window.name || !window.name.startsWith("{")) return [];
    const parsed = JSON.parse(window.name);
    return Array.isArray(parsed.loopctrl_devices) ? parsed.loopctrl_devices : [];
  } catch (_) { return []; }
}
function writeWindowDevices(list) {
  try {
    let base = {};
    if (window.name && window.name.startsWith("{")) {
      try { base = JSON.parse(window.name) || {}; } catch (_) { base = {}; }
    }
    base.loopctrl_devices = list;
    window.name = JSON.stringify(base);
  } catch (_) {}
}
function mergeDeviceLists(primary, secondary) {
  const out = primary.map((d) => ({ ...d }));
  for (const s of secondary) {
    if (!s || !s.url) continue;
    const at = out.findIndex((d) => d.url === s.url);
    if (at >= 0) {
      out[at] = {
        ...s,
        ...out[at],
        alias: out[at].alias || s.alias || "",
        pinned: out[at].pinned ?? s.pinned ?? false,
        model: out[at].model || s.model || "",
        os: out[at].os || s.os || "",
        name: (out[at].name && out[at].name !== new URL(out[at].url, location.href).host) ? out[at].name : (s.name || out[at].name),
      };
    } else {
      out.push({ ...s });
    }
  }
  return out.slice(0, 30);
}
function deviceList() {
  let local = [];
  try { const l = JSON.parse(prefs.get("devices") || "[]"); if (Array.isArray(l)) local = l; } catch (_) {}
  const shared = readWindowDevices();
  if (!shared.length) return local;
  const merged = mergeDeviceLists(local, shared);
  if (merged.length !== local.length) {
    try { prefs.set("devices", JSON.stringify(merged)); } catch (_) {}
  }
  return merged;
}
function saveDevices(list) {
  const trimmed = list.slice(0, 30);
  prefs.set("devices", JSON.stringify(trimmed));
  writeWindowDevices(trimmed);
}
function findDeviceIndex(list, d) {
  const byUrl = list.findIndex((x) => x.url === d.url);
  if (byUrl >= 0) return byUrl;
  return d.id ? list.findIndex((x) => x.id === d.id) : -1;
}
function isCurrentDevice(d, list) {
  const here = activeURL;
  if (d.url === here) return true;
  return !list.some((x) => x.url === here) && !!(device.id && d.id === device.id);
}
function currentDeviceDisplayName() {
  const list = deviceList();
  const entry = list.find((d) => isCurrentDevice(d, list));
  return (entry && entry.alias) || device.name || (entry && entry.name) || "LoopCtrl";
}
function updateTopbarName() {
  const display = currentDeviceDisplayName();
  $("name").textContent = $("pair-name").textContent = display;
  document.title = display;
}
function rememberThisDevice(extra = {}) {
  const list = deviceList(), url = activeURL;
  const at = list.findIndex((d) => d.url === url || (!list.some((x) => x.url === url) && device.id && d.id === device.id));
  const prev = at >= 0 ? list[at] : {};
  const entry = {
    ...prev,
    id: device.id || prev.id || url,
    name: device.name || prev.name || activeHost(),
    url,
    via: relayed ? "relay" : "direct",
    ...(lanEndpoints.length ? { lan: lanEndpoints.slice(0, 4) } : {}),
    ...extra,
    lastSeen: Date.now(),
  };
  if (at >= 0) list[at] = entry; else list.push(entry);
  saveDevices(list);
  updateTopbarName();
}
function shortAddr(urlStr) {
  try {
    const u = new URL(urlStr, location.href);
    const m = u.pathname.match(/\/d\/([^/]+)\//);
    if (m) return m[1];
    return u.host.replace(/:8300$/, "");
  } catch (_) { return urlStr; }
}
// Resolve a user-entered address: full URL, IP(:port), hostname, or a relay slug.
function parseDeviceUrl(raw) {
  const s = (raw || "").trim();
  if (!s) return null;
  if (/^[a-z0-9_-]{4,32}$/i.test(s) && !s.includes(".") && !s.includes(":")) {
    const m = location.pathname.match(/^(.*\/d\/)[^/]+\/remote\/?$/);
    if (m) return new URL(m[1] + s + "/remote", location.origin);
    const parts = location.hostname.split(".");
    if (parts.length >= 3 && location.protocol === "https:") {
      const u = new URL(location.href);
      u.hostname = [s, ...parts.slice(1)].join(".");
      u.pathname = "/remote"; u.search = ""; u.hash = "";
      return u;
    }
  }
  let candidate = s;
  if (!/^[a-z]+:\/\//i.test(candidate)) {
    const isLocal = /^(localhost|\d{1,3}(\.\d{1,3}){3}|\[[0-9a-f:]+\])(:\d+)?(\/|$)/i.test(candidate) || /\.local(:\d+)?(\/|$)/i.test(candidate);
    const hasPort = /:\d+(\/|$)/.test(candidate) || /\]:\d+/.test(candidate);
    if (isLocal && !hasPort) {
      const slash = candidate.indexOf("/");
      candidate = slash >= 0 ? candidate.slice(0, slash) + ":8300" + candidate.slice(slash) : candidate + ":8300";
    }
    candidate = (isLocal ? "http://" : "https://") + candidate;
  }
  try {
    const u = new URL(candidate);
    if (!/^https?:$/.test(u.protocol)) return null;
    u.hash = ""; u.search = "";
    if (!/\/remote\/?$/.test(u.pathname)) u.pathname = u.pathname.replace(/\/?$/, "/remote");
    return u;
  } catch (_) { return null; }
}
const devKey = (d) => d.url || d.id;
const devState = {};   // id → "on" | "off" | "unknown"
const devRTT = {};     // id → ms
async function probe(d) {
  let u;
  try { u = new URL(d.url, location.href); } catch (_) { return "off"; }
  const abort = new AbortController(), timer = setTimeout(() => abort.abort(), 6000);
  const t0 = performance.now();
  try {
    if (u.origin === location.origin) {
      const r = await fetch(new URL("whoami", u), { cache: "no-store", signal: abort.signal });
      const who = r.ok ? await r.json() : null;
      if (!who || (d.id && !d.id.startsWith("http") && who.device_id !== d.id)) return "off";
      devRTT[devKey(d)] = Math.round(performance.now() - t0);
      const list = deviceList(), idx = findDeviceIndex(list, d), e = idx >= 0 ? list[idx] : null;
      if (e) {
        let changed = false;
        if (who.name && who.name !== e.name) { e.name = who.name; changed = true; }
        if (who.device_id && who.device_id !== e.id) { e.id = who.device_id; changed = true; }
        if (changed) saveDevices(list);
      }
      return "on";
    }
    // Cross-origin device: /remote/icon.png carries Access-Control-Allow-Origin: *.
    if (location.protocol === "https:" && u.protocol === "http:") {
      const r = await fetch(new URL("remote/icon.png", u), { cache: "no-store", signal: abort.signal, ...LAN_FETCH });
      if (!r.ok) return "off";
      devRTT[devKey(d)] = Math.round(performance.now() - t0);
      return "on";
    }
    const r = await fetch(new URL("remote/icon.png", u), { cache: "no-store", signal: abort.signal });
    if (!r.ok) return "off";
    devRTT[devKey(d)] = Math.round(performance.now() - t0);
    return "on";
  } catch (_) {
    return (location.protocol === "https:" && u.protocol === "http:") ? "unknown" : "off";
  } finally { clearTimeout(timer); }
}
const PHONE_ICON = icon('<rect x="7" y="2.5" width="10" height="19" rx="2.5"/><path d="M11 18.5h2"/>');
const PIN_ICON = icon('<path d="M12 3v18M7 8l5-5 5 5"/>');
const MORE_DOTS_ICON = icon('<circle cx="6" cy="12" r="1.4" fill="currentColor"/><circle cx="12" cy="12" r="1.4" fill="currentColor"/><circle cx="18" cy="12" r="1.4" fill="currentColor"/>');
const NEWTAB_ICON = icon('<path d="M14 4h6v6M20 4l-9 9M19 14v5a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1h5"/>');
function sortedDevices(list) {
  return list.slice().sort((a, b) => (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0));
}
function renderDevices() {
  const rawList = deviceList(), all = sortedDevices(rawList);
  const q = ($("dev-filter")?.value || "").trim().toLowerCase();
  const searchWrap = $("dev-search-wrap");
  if (searchWrap) searchWrap.hidden = all.length < 4 && !q;
  const nameCounts = {};
  for (const d of all) {
    const title = (d.alias || d.name || shortAddr(d.url)).trim();
    nameCounts[title] = (nameCounts[title] || 0) + 1;
  }
  const titleEl = $("devices-title");
  if (titleEl) {
    const onCount = all.filter((d) => {
      const cur = isCurrentDevice(d, rawList);
      return cur ? linkUp : devState[devKey(d)] === "on";
    }).length;
    titleEl.textContent = all.length > 1 ? t("devicesTitle") + " (" + onCount + "/" + all.length + ")" : t("devicesTitle");
  }
  const filtered = q ? all.filter((d) => [d.alias, d.name, d.model, d.url, shortAddr(d.url)].filter(Boolean).join(" ").toLowerCase().includes(q)) : all;
  if (!filtered.length) {
    $("devlist").replaceChildren(el("div", { class: "node empty", style: "padding:12px 14px;cursor:default" },
      el("div", { class: "t" }, el("b", { text: t("devNoMatch") }))));
    return;
  }
  $("devlist").replaceChildren(...filtered.map((d, k) => {
    const current = isCurrentDevice(d, rawList);
    const dk = devKey(d);
    const st = current ? (linkUp ? "on" : "off") : devState[dk] || "unknown";
    const rtt = current ? (linkUp && lastRTT ? Math.round(lastRTT) : 0) : (st === "on" ? devRTT[dk] || 0 : 0);
    const title = d.alias || d.name || shortAddr(d.url);
    const addr = shortAddr(d.url);
    const subParts = [t(d.via === "relay" ? "relay" : "direct")];
    if (current) subParts.push(t("devThis"));
    else if (st === "on") subParts.push(rtt ? rtt + " ms" : t("devOn"));
    else subParts.push(t(st === "off" ? "devOff" : "devOpen"));
    if ((d.alias && d.name && d.alias !== d.name) || (nameCounts[title] > 1 && addr && addr !== title)) {
      subParts.push(d.alias && d.name && d.alias !== d.name ? d.name : addr);
    } else if (d.model && d.model !== title) {
      subParts.push(d.model);
    }
    const row = el("div", { class: "dev" + (current ? " current" : ""), style: "--k:" + k,
      ...(current ? {} : { role: "link", tabindex: "0" }) },
      el("div", { class: "ic" }, PHONE_ICON.cloneNode(true), d.pinned && el("i", { class: "pin" }, PIN_ICON.cloneNode(true))),
      el("div", { class: "t" }, el("div", { class: "title", text: title }),
        el("div", { class: "summary" }, el("i", { class: "dot" + (st === "on" ? " on" : st === "off" ? " off" : "") }),
          el("span", { text: subParts.join(" · ") }))),
      el("div", { class: "acts" },
        !current && el("button", { class: "iconbtn act", title: t("devNewTab"), "aria-label": t("devNewTab"), onclick: (ev) => {
          ev.preventDefault(); ev.stopPropagation();
          writeWindowDevices(deviceList());
          window.open(d.url, "_blank");
        } }, NEWTAB_ICON.cloneNode(true)),
        el("button", { class: "iconbtn act", title: t("devManage"), "aria-label": t("devManage"), onclick: (ev) => {
          ev.preventDefault(); ev.stopPropagation();
          openDeviceDialog(d, current);
        } }, MORE_DOTS_ICON.cloneNode(true))));
    if (!current) {
      row.addEventListener("click", (ev) => {
        if (ev.target.closest(".acts")) return;
        if (ev.metaKey || ev.ctrlKey || ev.shiftKey) {
          writeWindowDevices(deviceList());
          window.open(d.url, "_blank");
          return;
        }
        switchDevice(d);
      });
      row.addEventListener("keydown", (ev) => {
        if (ev.key !== "Enter" && ev.key !== " ") return;
        ev.preventDefault();
        switchDevice(d);
      });
    }
    row.addEventListener("contextmenu", (ev) => {
      ev.preventDefault();
      openDeviceDialog(d, current);
    });
    return row;
  }));
}
async function openDeviceDialog(d, current) {
  const aliasInput = el("input", { class: "keyfield", type: "text", value: d.alias || "",
    placeholder: (d.name && d.name !== shortAddr(d.url) ? d.name + " · " : "") + t("devNamePlaceholder"), autocomplete: "off", spellcheck: "false" });
  aliasInput.style.fontFamily = "var(--font)";
  const urlInput = el("input", { class: "keyfield", type: "url", value: d.url || "",
    placeholder: t("devAddrPlaceholder"), autocomplete: "off", spellcheck: "false", ...(current ? { readonly: "readonly" } : {}) });
  const list = deviceList(), idx = findDeviceIndex(list, d);
  const actions = el("div", { class: "moregrid" });
  const makeAct = (label, svgEl, onClick) => el("button", { class: "moreitem", style: "min-height:68px", onclick: onClick }, svgEl, el("span", { text: label }));
  const body = [
    (close) => {
      const onEnter = (e) => { if (e.key === "Enter") close("save"); };
      aliasInput.addEventListener("keydown", onEnter);
      urlInput.addEventListener("keydown", onEnter);
      actions.replaceChildren(
        makeAct(d.pinned ? t("devUnpin") : t("devPin"), PIN_ICON.cloneNode(true), () => {
          const cur = deviceList(), i = findDeviceIndex(cur, d), e = i >= 0 ? cur[i] : null;
          if (e) { e.pinned = !e.pinned; saveDevices(cur); renderDevices(); }
          close(null);
        }),
        makeAct(t("devCopyUrl"), icon('<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V6a2 2 0 0 1 2-2h9"/>'), async () => {
          try { await navigator.clipboard.writeText(d.url); }
          catch (_) {
            const area = el("textarea", { style: "position:fixed;opacity:0" });
            area.value = d.url; document.body.append(area); area.select(); document.execCommand("copy"); area.remove();
          }
          close(null);
          snack(t("copied"));
        }),
        makeAct(t("devNewTab"), NEWTAB_ICON.cloneNode(true), () => {
          writeWindowDevices(deviceList());
          window.open(d.url, "_blank");
          close(null);
        }),
      );
      if (idx > 0) {
        actions.append(makeAct(t("moveUp"), icon('<path d="M12 19V5M6 11l6-6 6 6"/>'), () => {
          const cur = deviceList(), i = findDeviceIndex(cur, d);
          if (i > 0) { cur.splice(i - 1, 0, cur.splice(i, 1)[0]); saveDevices(cur); renderDevices(); }
          close(null);
        }));
      }
      if (idx >= 0 && idx < list.length - 1) {
        actions.append(makeAct(t("moveDown"), icon('<path d="M12 5v14M6 13l6 6 6-6"/>'), () => {
          const cur = deviceList(), i = findDeviceIndex(cur, d);
          if (i >= 0 && i < cur.length - 1) { cur.splice(i + 1, 0, cur.splice(i, 1)[0]); saveDevices(cur); renderDevices(); }
          close(null);
        }));
      }
      if (!current) {
        actions.append(makeAct(t("remove"), icon('<path d="M6 6l12 12M18 6L6 18"/>'), () => {
          const cur = deviceList(), i = findDeviceIndex(cur, d);
          if (i >= 0) cur.splice(i, 1);
          saveDevices(cur);
          renderDevices();
          close(null);
        }));
      }
      const wrap = el("div", { style: "display:flex;flex-direction:column;gap:10px" }, aliasInput, urlInput, actions);
      return wrap;
    }
  ];
  const res = await modal({
    title: d.alias || d.name || shortAddr(d.url),
    body,
    buttons: [[t("close"), null], [t("devSave"), "save", true]],
  });
  if (res !== "save") return;
  const cur = deviceList(), entryIdx = findDeviceIndex(cur, d), entry = entryIdx >= 0 ? cur[entryIdx] : null;
  if (!entry) return;
  entry.alias = aliasInput.value.trim();
  if (!current && urlInput.value.trim()) {
    const parsed = parseDeviceUrl(urlInput.value);
    if (!parsed) return snack(t("badUrl"));
    entry.url = parsed.href;
    entry.via = parsed.protocol === "https:" ? "relay" : "direct";
  }
  saveDevices(cur);
  if (current) updateTopbarName();
  renderDevices();
  if (!current) refreshDevices();
}
let refreshingDevices = false, refreshQueued = false;
async function refreshDevices() {
  if (refreshingDevices) { refreshQueued = true; return; }
  refreshingDevices = true;
  const btn = $("devices-refresh");
  if (btn) btn.classList.add("spinning");
  const rawList = deviceList();
  try {
    await Promise.all(rawList.filter((d) => !isCurrentDevice(d, rawList)).map(async (d) => {
      devState[devKey(d)] = await probe(d);
      renderDevices();
    }));
  } finally {
    refreshingDevices = false;
    if (btn) btn.classList.remove("spinning");
    renderDevices();
    if (refreshQueued) { refreshQueued = false; refreshDevices(); }
  }
}
setInterval(() => { if (!document.hidden && devicesShown()) refreshDevices(); }, 20000);
const devicesShown = () => getComputedStyle($("devices")).display !== "none" && !$("devices").classList.contains("collapsed");
let drawerScrim = null;
function setDevices(show) {
  const panel = $("devices");
  $("title-btn").setAttribute("aria-expanded", String(show));
  if (wide.matches) {
    panel.classList.toggle("collapsed", !show);
    prefs.set("devicesCollapsed", show ? "" : "1");
    setTimeout(sizeOverlay, 0);
  } else if (show) {
    panel.classList.add("open");
    if (!drawerScrim) {
      drawerScrim = el("div", { class: "drawer-scrim", onclick: () => setDevices(false) });
      document.body.append(drawerScrim);
    }
  } else {
    leave(panel, "closing", () => panel.classList.remove("open"));
    if (drawerScrim) { leave(drawerScrim, "closing"); drawerScrim = null; }
  }
  if (show) {
    const list = $("devlist");
    list.classList.add("entering");
    setTimeout(() => list.classList.remove("entering"), 700);
    renderDevices();
    refreshDevices();
  }
}
$("title-btn").addEventListener("click", () => setDevices(!devicesShown()));
$("devices-refresh").addEventListener("click", () => refreshDevices());
$("devices-close").addEventListener("click", () => setDevices(false));
$("dev-filter").addEventListener("input", () => renderDevices());
wide.addEventListener("change", () => {
  $("devices").classList.remove("open");
  if (drawerScrim) { drawerScrim.remove(); drawerScrim = null; }
  $("devices").classList.toggle("collapsed", !!prefs.get("devicesCollapsed"));
  setTimeout(sizeOverlay, 0);
});
$("devices").classList.toggle("collapsed", !!prefs.get("devicesCollapsed"));
$("dev-add").addEventListener("click", async () => {
  const input = el("input", { class: "keyfield", type: "text", placeholder: t("devAddrPlaceholder"), autocomplete: "off", spellcheck: "false" });
  const aliasInput = el("input", { class: "keyfield", type: "text", placeholder: t("devNamePlaceholder"), autocomplete: "off", spellcheck: "false" });
  aliasInput.style.fontFamily = "var(--font)";
  const value = await modal({ title: t("addDevice"), body: [el("p", { text: t("addHint") }), (close) => {
    const onEnter = (e) => { if (e.key === "Enter") close("go"); };
    input.addEventListener("keydown", onEnter);
    aliasInput.addEventListener("keydown", onEnter);
    return el("div", { style: "display:flex;flex-direction:column;gap:10px" }, input, aliasInput);
  }], buttons: [[t("close"), null], [t("add"), "go", true]] });
  if (value !== "go" || !input.value.trim()) return;
  const u = parseDeviceUrl(input.value);
  if (!u) return snack(t("badUrl"));
  const alias = aliasInput.value.trim();
  const list = deviceList();
  const existing = list.find((d) => d.url === u.href);
  if (existing) {
    if (alias) existing.alias = alias;
  } else {
    list.push({
      id: u.href,
      name: u.pathname.match(/\/d\/([^/]+)\//)?.[1] || u.host.replace(/:8300$/, ""),
      alias,
      url: u.href,
      via: u.protocol === "https:" ? "relay" : "direct",
    });
  }
  saveDevices(list);
  setDevices(true);
});
// Followed in other tabs too: a phone added or renamed there shows up here.
addEventListener("storage", (e) => { if (e.key === "loopctrl.devices") renderDevices(); });

// ───────────────────────────── start ─────────────────────────────
function show(id) {
  for (const e of ["pair-start", "pair-wait"]) $(e).hidden = e !== id;
}
function needPair() {
  stopStream();
  key = null;
  store.del(storeName());
  $("pair").hidden = false;
  show("pair-start");
}
$("pair-btn").addEventListener("click", async () => {
  $("pair-err").textContent = "";
  $("pair-btn").disabled = true;
  try { await pair(); begin(); }
  catch (e) { $("pair-err").textContent = e.message || String(e); show("pair-start"); }
  $("pair-btn").disabled = false;
});
$("key-toggle").addEventListener("click", () => { $("key-input").hidden = !$("key-input").hidden; $("key-input").focus(); });
$("key-input").addEventListener("change", () => {
  const v = $("key-input").value.trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(v)) return;
  store.set(storeName(), v); useKey(v); begin();
});

async function begin(adopt = "") {
  $("pair").hidden = true;
  setMessage(t("connecting"));
  try {
    const info = await rpc("device_info");
    // A phone first reached by address has no id yet: its key was stored
    // under the host. Now that it named itself, file the key under that id
    // so the same phone is known at every address it answers on.
    const liveId = info.device_id || device.id || "";
    if (liveId && liveId !== device.id) {
      const held = key ? hex(key) : "";
      const from = storeName();
      device.id = liveId;
      if (held) store.set(storeName(), held);
      if (from !== storeName() && store.get(from) === held) store.del(from);
    }
    if (adopt) store.set(storeName(), adopt);
    if (info.point_width) points = { w: info.point_width, h: info.point_height };
    if (info.coredevice) channel.info = info.coredevice;
    renderSub();
    if (info.device_name || info.name) device.name = info.device_name || info.name;
    rememberThisDevice({
      ...(info.model ? { model: info.model } : {}),
      ...(info.system_version ? { os: info.system_version } : {}),
    });
    renderDevices();
    const c = await rpc("control");
    onState({ ...state, paused: c.paused, people: c.people });
    if (!prefs.get("guided")) setTimeout(guide, 400);
  } catch (e) {
    if (e instanceof AuthError) return needPair();
    setMessage(e.message || String(e), false);
    return;
  }
  runStream();
}

// Kept by the browser, so that with the phone offline (the relay answers
// for it) the page still opens: the device list, the tools and the settings
// work, and only the screen says the phone is away.
if ("serviceWorker" in navigator && window.isSecureContext) navigator.serviceWorker.register("remote-sw.js").catch(() => {});

function waitForPhone() {
  setLink(false);
  setMessage(t("phoneOffline"), true);
  const gen = connectGen;
  const timer = setInterval(async () => {
    if (gen !== connectGen) { clearInterval(timer); return; }
    try {
      const r = await fetch(activeBase + "whoami", { cache: "no-store" });
      if (r.ok) { clearInterval(timer); connectActive(); }
    } catch (_) {}
  }, 5000);
}

// Bring the page onto activeURL: learn who answers there, then take the key
// this browser keeps for that phone. The address bar may still name another
// device, so nothing here reads location except to compare origins.
let connectGen = 0;
async function connectActive() {
  const gen = ++connectGen;
  const sameOrigin = new URL(activeBase).origin === location.origin;
  let reachable = false;
  if (sameOrigin) {
    try {
      const r = await fetch(activeBase + "whoami", { cache: "no-store" });
      if (!r.ok) throw new Error("HTTP " + r.status);
      const who = await r.json();
      if (gen !== connectGen) return;
      device = { id: who.device_id || "", name: who.name || "" };
      relayed = who.via === "relay";
      reachable = true;
    } catch (_) {}
  } else {
    // /whoami is same-origin only — deliberately, it carries the device id.
    // A listed phone at another origin is reached by its own key instead;
    // the RPC reply is what says whether it is really there.
    relayed = new URL(activeBase).protocol === "https:";
    reachable = true;
  }
  if (!reachable) {
    // Offline: what this browser remembers of the phone.
    const known = deviceList().find((d) => d.url === activeURL);
    if (known) {
      device = { id: String(known.id || "").startsWith("http") ? "" : known.id, name: known.name };
      relayed = known.via === "relay";
    }
  }
  if (!settings.quality) settings.quality = relayed ? "medium" : "high";
  if (reachable) rememberThisDevice();
  updateTopbarName();
  renderDevices();
  if (devicesShown()) refreshDevices();
  renderSub();
  if (!reachable) return waitForPhone();
  // Pages before this one kept the key under the site's name, which every
  // phone on one relay shares. Try such a key once; keep it under this
  // phone's id if the phone takes it.
  const own = store.get(storeName()), legacy = store.get("loopctrl.key." + activeHost());
  const saved = own || legacy;
  if (saved && /^[0-9a-f]{64}$/.test(saved)) { useKey(saved); begin(!own && device.id ? saved : ""); }
  else needPair();
}

// Choose another phone from the list: same page, same tab, new device. The
// key is per phone, not per origin, so a phone reached through the relay can
// be driven on its LAN address and vice versa without pairing again.
let switching = false;
async function canReach(u) {
  const abort = new AbortController(), timer = setTimeout(() => abort.abort(), 2500);
  try {
    const r = await fetch(new URL("remote/icon.png", u), { cache: "no-store", signal: abort.signal,
      ...(location.protocol === "https:" && u.protocol === "http:" ? LAN_FETCH : {}) });
    return r.ok;
  } catch (_) { return false; } finally { clearTimeout(timer); }
}
async function switchDevice(d) {
  if (!d || switching) return;
  const list = deviceList();
  if (isCurrentDevice(d, list)) return;
  if (devState[devKey(d)] === "off") { snack(t("devUnreachable")); return; }
  let u;
  try { u = new URL(d.url, location.href); } catch (_) { return snack(t("badUrl")); }
  const priorKey = key ? hex(key) : "", priorId = device.id;
  switching = true;
  try {
    if (!(await canReach(u))) return snack(t("devUnreachable"));
    clearTimeout(hideTimer);
    dropActions();
    stopStream();
    if (player) { try { player.close(); } catch (_) {} player = null; }
    key = null; tok = "";
    apiBase = ""; lanEndpoints = []; lanTryAt = 0; lanTrying = false;
    state = { paused: false, people: [], hidden: false, source: "" };
    linkUp = false; shownAt = 0; lastRTT = 0; fps = 0; decoded = 0; framesIn = 0; lastDecoded = 0;
    codecName = ""; points = { w: 0, h: 0 }; pageVersion = 0; geometryOff = 0;
    activeURL = u.href;
    activeBase = new URL("./", u).href;
    relayed = u.protocol === "https:";
    const samePhone = !!priorId && d.id === priorId;
    device = { id: samePhone ? priorId : (String(d.id || "").startsWith("http") ? "" : d.id || ""),
               name: d.alias || d.name || shortAddr(u.href) };
    // The address bar follows when the origin stays the same; a phone at
    // another origin cannot be put there without a navigation, and the point
    // of switching is not to make one.
    if (u.origin === location.origin) {
      try { history.replaceState(null, "", u.pathname + u.search); } catch (_) {}
    }
    // A reload (a pushed page update, say) has to come back to the phone the
    // person chose, not the one still named in the address bar.
    try { sessionStorage.setItem("loopctrl.switch", JSON.stringify({ from: location.href, url: activeURL })); } catch (_) {}
    $("pair").hidden = true;
    $("paused-msg").hidden = true;
    $("hidden-tag").hidden = true;
    setMessage(t("connecting"));
    updateTopbarName();
    renderDevices();
    renderSub();
    const own = store.get(storeName());
    const legacy = store.get("loopctrl.key." + u.host);
    const saved = own || legacy || (samePhone ? priorKey : "");
    if (saved && /^[0-9a-f]{64}$/.test(saved)) { useKey(saved); begin(!own && device.id ? saved : ""); }
    else needPair();
  } finally { switching = false; }
}

// A tab that was switched keeps its phone across reloads. Only for the page
// it was switched on: opening another phone's URL here must win.
try {
  const last = JSON.parse(sessionStorage.getItem("loopctrl.switch") || "null");
  if (last && last.from === location.href && last.url && last.url !== activeURL) {
    const known = deviceList().find((d) => d.url === last.url);
    if (known) {
      activeURL = known.url;
      activeBase = new URL("./", activeURL).href;
      device = { id: String(known.id || "").startsWith("http") ? "" : known.id, name: known.alias || known.name || "" };
      relayed = new URL(activeBase).protocol === "https:";
    }
  }
} catch (_) {}

connectActive();
})();
</script>
</body>
</html>
"""#
}

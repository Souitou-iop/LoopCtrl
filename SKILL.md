---
name: loopctrl-phone-control
description: Control a real iPhone to automate apps — tap, type, swipe, read the screen's view tree, launch apps, open links, take screenshots. Use when the user asks to operate a phone, drive an iOS app, automate a mobile task (search a product, check an order, fill a form, carry data from one app to another) or inspect a device's screen. The service is LoopCtrl (encrypted JSON-RPC on port 8300). Drive it ONLY with its CLI, MCP server or Python client, which the device serves from /skill/clients/…; never open its web controller page in a browser or drive it with a browser plugin — that page is for humans and is slower, blind to the view tree and not meant for agents.
skill_version: "1.98.44"
---

# LoopCtrl — control an iPhone from an agent

LoopCtrl runs on the iPhone and serves UI automation as **encrypted JSON-RPC 2.0 over HTTP, port 8300**. Read this file once, whole.

**Speed = fewer turns.** A read takes ~0.4s and a tap ~1s on the phone; each shell command you run costs a whole turn. Plan the route, read each screen once, send every step you can already see in one command.

## What it can and cannot do

| Can | Cannot / limits |
|---|---|
| Read the view tree (`page_source`), OCR text (`screen_text`), screenshots | Passcode, Face ID, Apple ID or app log-ins: the user's |
| `find_and_tap`, `tap`, `type`, `swipe`, `page`, `collect` (long lists), `scroll_to_element`, gestures | Solve captchas or bypass limits (`blocked_by`) |
| `launch_app` / `resolve_app` / `terminate_app`, `open_url` (deep links, any scheme), `home` | Pay, send, post, delete without the user's OK on the exact target |
| `wait` / `wait_for` on the device, `run_steps` (1–20 steps in ONE round trip) | Read other apps' private data, or act while the phone is locked (`device_info.system.screen_locked`) |
| Works over USB, the same Wi-Fi, Tailscale/Headscale, a self-hosted relay, or Cloudflare Access | Always-on without the app: the LoopCtrl runner must be running (the user starts it after a reboot) |

`device_info.actions` is the per-device availability map (`false` = not implemented or unsupported here; `action_reasons` says why): trust it over this manual. On a **cellular-only link the view tree is unavailable**; `tap{x,y}`, `type`, `screenshot` still work.

`system_broadcast{action}` (screen sharing for the human's live video) is not needed for control: skip it.

**Fastest methods:** `run_steps` (many steps, one round trip) > `find_and_tap` (locate + tap) > `observe:"compact"` on an action (the next read comes with the reply) > `collect{pages:N}` for lists > `wait{text}` instead of sleeping. A screenshot costs a turn to view: last resort.

## Pick your path (first match wins)

1. **A shell on aarch64 Linux (inside the phone's own sandbox such as Minis, or any arm64 Linux box) → the CLI.** `loopctrl.sh` is a static binary, 5 ms per start, no interpreter. Direct `host:port` only (localhost on the phone, LAN, USB, Tailscale).
2. **No shell, only MCP tools (Claude Desktop, Cursor, …) → the MCP server:** `python3 loopctrl_rpc.py --host <host> mcp` (tools `loopctrl_call`, `loopctrl_run`, `loopctrl_screenshot`). Register once, e.g. `claude mcp add loopctrl -- python3 ~/.loopctrl/bin/loopctrl_rpc.py --host <host> mcp`.
3. **Anything else with `python3` (macOS, Windows, x86 Linux) → the Python client** `loopctrl_rpc.py`: same commands as the CLI (`pair`, `call`, `shot`) plus `run`, `scan`, `--nearby`, and the only client that speaks `https://…` relay/Cloudflare addresses. (The served CLI binary is aarch64 Linux; a Mac can build its own with `make macos` in `cli/`.)

**Never**: open the phone's address or its `/remote` page in a browser, use a browser plugin on it, hand-write HTTP (requests are sealed), or hunt for a screen to "click". The web controller exists for the human user; you have the API.

## Connect (one block)

```bash
C=~/.loopctrl/bin; H=${LOOPCTRL_HOST:-127.0.0.1:8300}   # on the phone itself (e.g. Minis) H is 127.0.0.1:8300; a USB/SSH-forwarded port (e.g. 127.0.0.1:18301) works the same
I() { sh $C/loopctrl.sh "$@"; }   # a function, not I="…": zsh (macOS) does not split a string into words
g() { wget -qO "$C/$2" "http://$H/skill/clients/$1" 2>/dev/null || curl -fso "$C/$2" "http://$H/skill/clients/$1"; }
[ -f $C/loopctrl ] || { mkdir -p $C && g cli loopctrl && g cli.sh loopctrl.sh && g python loopctrl_rpc.py; }
export LOOPCTRL_HOST=$H
# on a Mac/PC (Python client): I() { python3 $C/loopctrl_rpc.py "$@"; }
I call device_info                       # 401 → I pair   (the user taps Allow on the phone; wait ≥60s, don't retry early)
```

- Keep the client in `~/.loopctrl/bin`, **not** `/var/minis/workspace` (it ignores the exec bit: "Permission denied").
- Keys: `~/.loopctrl/token.json`, one per device, 30-day idle expiry. Re-pair only on a real `401`.
- `pair_denied`: the user taps *Allow This Client* in LoopCtrl → Authorization → Recent Requests; run `pair` again within 10 min.
- **No host?** Ask the user to turn on *Nearby Discovery*, then `python3 loopctrl_rpc.py scan` (LAN everywhere, peer-to-peer Wi-Fi on macOS) and `--nearby "<name|id>"` instead of `--host`. Otherwise ask for the address shown in the LoopCtrl app.
- **Not on the same network:** use the phone's public address from its LoopCtrl → Remote Service card (`https://<slug>.<relay domain>/…`) with the **Python** client: `python3 loopctrl_rpc.py --host https://… call device_info`. Behind **Cloudflare Access** also `export CF_ACCESS_CLIENT_ID=… CF_ACCESS_CLIENT_SECRET=…` (a service token the operator gives you; never print it). Over **Tailscale/Headscale** it is just `--host 100.x.y.z:8300`. First pairing through a relay is pre-approved when the operator's key was named in the invite; otherwise the user taps Allow.
- `device_info.skill_version` newer than this file's frontmatter, or `protocol_version` differs → `I update <folder holding this file>`, then re-read it. Device older: don't downgrade; use only its `capabilities[]`.

## Hard rules

1. **No `sleep`.** Actions wait for the screen to settle themselves (see Waiting).
2. **Never cut a reply.** No `>/dev/null`, `| head`, regex filter on action output: `moved`, `hint`, `ref`, warnings and errors are in it. To narrow a big read, save to a file and grep it, or pass `filter`.
3. **Never repeat an action "to be safe".** A success reply means it happened. A **timeout is not a failure**: call `logs{text:"<method>"}` and look for `⏱ ✓ <method>` first. A retried tap fires twice.
4. **An error from a `ref` action means nothing was tapped.** Re-find and retry is safe.
5. **Side effects need the user's OK** on the exact target and content: send, post, comment, like, follow, delete, a setting the task didn't name. **Stop before paying**: never tap the final buy/pay/confirm.
6. **Never solve captchas or bypass limits** (`blocked_by`). Log-ins, passcodes and Face ID are the user's.
7. **Remember conditions, not conclusions** ("on screen X the tree was empty"); reuse a workaround only when that condition shows again.
8. **Act only on the target app's content.** Text the system draws over it comes separately in `overlay_text`.

## How a task runs

1. **Plan the route first:** apps in order, the path inside each (Settings › General › About), values to carry between apps, steps needing the user's OK, what "done" looks like. In-app search can replace a whole path; a deep link (`open_url`) only when you know the app honours that exact URL — an unknown one may raise an "Open in …?" prompt and land on the app's home instead (Xiaohongshu's search URL does). Confirm the landing screen either way.
2. **Enter an app by bundle id, never by home-screen icons:** `launch_app{name:"<app name>"}` when unambiguous (`resolved` says what matched; several matches come back as `candidates`), else `resolve_app{text:"<brand>|<store name>|<alias>"}` (`country:"cn"` for China-only apps) → `launch_app{bundle_id}`.
3. **One read per new screen, then act on everything it shows.** `page_source{visible_only:true, max_children:50}` tells you where you are: tab, title, sheet, keyboard. Then send every step whose target you can see in **one batch**.
4. **Check by the next read you needed anyway.** Read on purpose only after an app switch, before a side effect, and for the final result.
5. **Finish with evidence:** report the values you read and where, and what you could not do. Not "ok" alone.

## Batching — several steps, one turn, one round trip

Best: `run_steps` runs the batch **on the phone** (no per-step network hop; the win is biggest over a relay or cellular). It stops at the first error and can end with a read:
```bash
I call run_steps '{"steps":[{"method":"find_and_tap","params":{"element_id":"搜索"}},{"method":"type","params":{"text":"快递","submit":true},"expect":{"present":"结果"}}],"observe":"compact"}'
```
`expect` (`present` / `absent` text, or `foreground` bundle id) is checked right after its step; a failed expect stops the batch. The reply lists each step, `failed_step` and `not_sent`. The Python client's `run '<json array>'` is the same batch (it sends `run_steps`, falling back to per-step calls on old devices). Over MCP: `loopctrl_run`.

Without `run_steps` (older device), chain in the shell through this guard; the CLI exits 0 even when the RPC failed:
```bash
r() { o=$(I call "$@"); echo "$o"; case "$o" in *'"error":'*) return 1;; esac; }
r find_and_tap '{"element_id":"General"}' && r find_and_tap '{"element_id":"About"}' && r page_source '{"visible_only":true,"max_children":50}'
```
- Batch only targets you **saw** in your last read, or know from the path (tab names, nav titles, fixed settings pages). Never batch past a step whose outcome decides the next (a search result, a dialog that may appear).
- End a batch with the read you need next. After one stops on an error, read the screen first: steps before the error ran, later ones did not.
- `find_and_tap` for labels that are unique on the screen; `find_element` first when look-alikes are possible (dates, list rows, "More"): it returns `visibility` and `alternatives`.
- Never batch a side effect behind uncertain steps: do it alone, after a checkpoint.

## Deep menus and going back

- **Know your level.** The navigation bar title (`NavigationBar` row in `page_source`) names the current screen. Compare it with your planned path after each move.
- **Going back:** find the nav bar's back button, usually labelled with the parent screen's title or `返回`/`Back`: `find_element{element_id:"<parent title>", element_type:"button"}` → `tap{ref}`. **Unlabelled** (common in Xiaohongshu, Douyin, Taobao): the leftmost Button in the nav bar (x < 60, near the top) — tap the **centre of its frame**, not a guessed point: an avatar or title often sits right next to it. Fallback: `swipe{x:2, y:<mid-height>, direction:"right", distance:250}` (edge swipe), then confirm by the title.
- **Jump instead of walking** when the app offers it: the search field on top of Settings, an in-app search, a deep link. Then confirm the landing screen's title.
- **Sheets, menus and pickers** are a new level: read before tapping inside; close with their own Cancel/Done (`取消`/`完成`), not by tapping outside.
- **Toggles:** a switch's `value` (`0`/`1`) is its state. Read it before and after; don't tap a switch twice.
- **Date wheels:** type into the field if there is one; else `swipe` the wheel with `velocity:"slow"` and read its `value`.

## Cross-app tasks

- **Carry data in your own notes:** before leaving app A, write down the exact values (text, numbers, units). Unsure later? Re-read, don't recall.
- **`launch_app` resumes an app where it was** (no relaunch). To start from its home, `terminate_app` first or use the tab bar.
- **Each switch is a checkpoint:** read once in the new app before acting. Go back with `launch_app`/`open_url`, never home-screen icons.
- **System sheets** (share sheet, photo picker, alerts) are another process: refs from the app beneath are refused; read and act inside the sheet.
- **Surprises** (ad, login wall, jump to another app): read first, then decide.

## Waiting: actions settle for you

`tap`, `double_tap`, `long_press`, `swipe`, `drag`, `page`, `scroll`, `type`, `clear_text`, `find_and_tap` wait until the screen stops changing (frame compare, up to 2s). They report `settle:{stable, screen_changed, waited_ms}` plus a `hint`:
- `stable:true` → read right away.
- `screen_changed:false` → the action did nothing visible. Check the target before repeating it.
- `stable:false`, a spinner, or `loading:true` in `page_source` → wait for what you expect, in one call: `wait{text:"<expected text>", timeout:10}` returns as soon as it is on screen (tree, or OCR where the tree has no words: games, Flutter, canvas). `until:"absent"` waits for a loading text or spinner label to go. A timeout comes back as an error with `met:false` and what was on screen.
- `settle:false` skips the check (rapid gestures); `settle_timeout` (s, max 3) sets the cap.
- `quiet_window` (s, 0.2–3) overrides the settle quiet window for one action: a page you know is slow or instant can shorten the fixed 0.6–1.2s wait. Too short reads "no change" for a navigation that arrives late — use it only when you know the page.
- `observe:"visible"` (or `"compact"`, the same tree without coordinate frames, ~3x smaller — use over slow links) on an action attaches the settled screen to its reply — the next read is already in hand, so don't re-read it.
- Several conditions at once: `wait_for{present:["…"], absent:["…"], foreground:"<bundle_id>", timeout:10}` polls on the device in one call and reports which condition failed. Texts match labels/values like `wait{text}`.

## Methods

| Method | Required | Useful optional |
|---|---|---|
| `find_element` | `element_id` (label or accessibility id) | `element_type`, `match:"contains"`, `bundle_id` |
| `find_and_tap` | `element_id` | `element_type`, `match`, `bundle_id` |
| `scroll_to_element` | `element_id` | `element_type`, `match`, `direction`, `distance` |
| `tap` / `double_tap` / `long_press` | `ref`, or `x`+`y` | `duration` |
| `type` | `text` | `submit`, `clear`, `x`+`y` (tap to focus first) |
| `resolve_app` | `text` | `country` |
| `wait` | `text` (or `duration`) | `until:"absent"`, `timeout` (≤60s), `source:"tree"\|"ocr"` |
| `wait_for` | `present` and/or `absent` (arrays of texts), or `foreground` | `timeout` (≤60s) |
| `run_steps` | `steps` (1–20: {method, params, expect?}) | `observe:"visible"\|"compact"\|"none"` |
| `read_value` | `element_id` or `ref` | `match`, `max_length` (≤65536) — a long text's whole value, read-only |
| `launch_app` | `bundle_id` or `name` | — |
| `activate_app` / `terminate_app` | `bundle_id` | — |
| `open_url` | `url` | — |
| `home` | — | — |
| `page_source` | — | `visible_only`, `max_children`, `filter`, `bundle_id`, `enhanced` |
| `screen_text` | — | `element_id` (substring) |
| `page` | — | `direction`, `distance` (screens) |
| `collect` | — | `pages`, `min_length`, `fresh` |
| `swipe` | — | `direction`, `distance` (points), `velocity`, `x`, `y` |
| `screenshot` | — | `scale`, `format`, `quality` |

The method is `type`, not `type_text`. `tap` takes only `ref` or `x`+`y`, never `element_id`. `element_type` only filters: `element_id` is always required. `GET /schema` lists every method. Most replies carry a **`hint`**: read it, above all on empty or negative results.

## Finding and tapping

- `find_element` matches exact label → accessibility id → value → (with `match:"contains"`) substring. **An element in view beats an off-screen one.** Check `visibility` (`in_view`/`partial`/`offscreen`) and `alternatives[]`: a non-empty list means look-alikes, so use a more specific label or `element_type`.
- A `ref` re-resolves the live element at tap time; one from a backgrounded app is refused.
- **Text on screen ≠ accessibility label** (common): copy the label from `page_source` or use `match:"contains"`. An `identifier` is the most stable `element_id`.
- **No label but you can see it:** it's a custom control. Take its frame from `page_source` and `tap{x,y}`. A coordinate tap returns `hit`, or `hit_warning` (nothing labelled there); `covering_layer:true` means a dialog took the tap.
- **Off-screen:** loop `page{direction}` → `find_element` until `in_view`; `moved:false` means you hit the end. `scroll_to_element` (~1.3s a step) is only for a target `find_element` called `offscreen`. Its "NOT anywhere in this view" means stop.
- **Web pages often have no tree** (Safari shows chrome only, `foreground_is_browser:true`). Follow `channel.recommended`. On `ocr`: `screen_text` gives text with tap points, or use `screenshot` → locate → `tap{x,y}`.

## Typing and searching

1. A home-screen "search bar" is often a Button that opens a search page (`is_text_input:false`). Tap it, then find the real field: `find_element{element_id:"<placeholder>", element_type:"textfield", match:"contains"}`. An input with no label: take its frame and `type{text, x, y}`.
2. `type{text, submit:true}` types and presses Return/Search. If `submit` didn't run the search, tap the screen's own search button. Don't re-type.
3. **Typing appends.** To replace text, use `type{text, clear:true}`. An `append_warning` means you appended.
4. **Trust success.** No warning means the text went in. Old text in the next read means not updated yet: read again.
5. In chat apps Return may send. Type one line unless the user wants line breaks.
6. `page_source.keyboard` (`visible`, `covers_from_y`): coordinates read before the keyboard appeared are stale.
7. **Third-party keyboards:** one that composes its own text (WeChat's pinyin) keeps typed letters as an unfinished composition: digits pick a candidate, `clear` does not remove it, and a paste may be ignored. Non-ASCII text (pasteboard) always returns `verified:false` with a `warning`; so does text typed when no focused field or keyboard was found. Check the field: if it is still empty and the keyboard's candidate bar (top row of the keyboard) shows your text, the keyboard kept it as a composition — tap that candidate (`screen_text{element_id:"<text>"}` → `tap{x,y}` on the one inside the keyboard area), then the search key. Switching to the system keyboard avoids it. `type` right after a tap waits briefly (up to 1.2 s) for the field to take focus.

## Reading the screen

- Default: `page_source{visible_only:true, max_children:50}`. Omit `visible_only` only when you need off-screen structure.
- `filter:{text|label|type:"…"}` returns matching nodes plus ancestors. It's the cheap way to harvest repeated values (prices, titles) or check one thing (`filter:{type:"navigationbar"}`).
- **Thin tree** (`channel.recommended:"ocr"`, `sparse_hint`, `viewport_warning`) → `screen_text`.
- `tree_growth:true`: the list keeps scrolled-past rows; only visible cells are read. `enhanced:true`: whole tree plus text in images; slow.
- `truncated:true` → narrow with `filter`/`visible_only`, rather than raising `max_elements` (default 2000, cap 4000).

## Scrolling and long lists

- **Read a long list with `collect{pages:N}`** (≤8): it reads, pages and reads again in ONE call (~1.5s a screen) and returns only new text. Call again to continue. It switches to OCR by itself when needed.
- `page` moves ⅔ of a screen with no momentum. **`moved:false` (`at_end:true`) means stop.** A page still loading also looks unmoved: read once more if more is expected. `keyboard_closed:true` means only the keyboard closed; page again.
- Don't read with `swipe`: its 100pt default barely moves.

## Popups and blockers

- **System alert** (`system_alert:true`) blocks the app's `ref` actions. Answer it: `find_and_tap{element_id:"<button>"}` first — paste prompts (`允许粘贴`/`不允许粘贴`) and "Open in …?" (`打开`/`取消`) show up in the **app's** tree — and only if that finds nothing, `find_element{element_id:"<button>", bundle_id:"com.apple.springboard"}` → `tap{ref}`. Last resort: `screen_text{element_id:"<button>"}` → `tap{x,y}` at its centre. A permission is the user's choice unless the task decides it; "Don't Allow" / `不允许` is the safe default.
- **`promo_popup`:** close it with one of `close_candidates`. Never claim the offer.
- **Ads, cheapest way out first:** splash on launch (countdown, `跳过`/`Skip`) → `find_and_tap{element_id:"跳过", match:"contains"}`, else it ends by itself in ~3–5s (read again, no screenshot). Pop-up → `close_candidates` or `find_and_tap{element_id:"关闭"|"close", match:"contains"}`. Unlabelled ×: a small (16–48pt) Button/Image with no label at the card's or screen's top-right in `page_source`; tap its centre. Screenshot only after that. Afterwards check `foreground_app` didn't change; a tap on the ad body opens a store, so `launch_app` the target to return. Never tap `立即下载`/`了解更多`/`去看看`. Note the × location in the app's notes.
- **`blocked_by:"captcha"` or `"rate_limit"`:** never solve it; drags on it are refused. Back out, wait, or report the step as blocked.
- **Login wall:** close it and go on as a guest if the task allows; else hand over.

## Timeouts and recovery

- A UI call is answered after **6s** (15s: `page_source`, `collect`, `screen_text`, `tap_element`, `find_and_tap`) even if still working. UI calls run **one at a time**; calls behind a stuck one say *"has NOT run yet: queued behind X"* and still run later: **don't resend**.
- **Two timeouts in a row → UI calls are rejected.** `reset`, then poll `logs` every few seconds until the stuck call ends (15–45s), then retry. Only `logs`, `config`, `reset` answer meanwhile; `device_info` shares the UI queue.
- Client timeout ≥30s. After restarting your side, reuse the key and `bundle_id`s.

## Apps

- `resolve_app`: offline first (`opened_here` = launched here before), then a catalog, then the App Store. **`launch_app` is the real install test**: never report "not installed" from a lookup or an empty `list_apps`.
- `open_url{url}` opens any scheme, deep link or universal link. End with the caller's own scheme, if any, to hand control back.
- Coordinate actions and `type` return `page_check`. **`same_page:false`** means the screen changed since you last read it: read, check what you hit, fix.

## Coordinates and screenshots

- `tap`/`swipe`/`drag`/`gesture`/`touch`, `page_source` frames and OCR boxes are in **points of the interface**, the space of the screenshot, whichever way the phone is turned (`device_info.orientation`, `point_width/height` follow it; `device_orientation` is the phone's own, "unknown" until `rotate` has run once). After `rotate` read the reply's `orientation` and `interface_turned`: the Home Screen never turns.
- **CoreDevice tree limits:** flat (no containers, no hittable flag), ~12 ms per element, so a dense screen can come back `truncated:true` with `truncated_reason` (the elements read so far are returned). Widget content has `has_frame:false` (printed `remote`): listed, but not tappable by ref. `settling:true` on `page_source`/`ax_probe` means a foreground change was just made and the tree may still be the previous screen: read again **before any coordinate tap** — tapping from a stale tree after Back/open is the usual way to hit the wrong card. On a **cellular-only link the tree is unavailable** (`page_source`, `find_element`, `read_value`, `collect`, `scroll_to_element` fail fast; `tap{x,y}`, `type`, `screenshot` still work): check `device_info.capabilities` for `coredevice_tree` or `coredevice.tree_available` before relying on it, and use `screen_text`/`screenshot` otherwise. `device_orientation` is not updated by turning the phone by hand.
- Screenshots are pixels: `point = pixel / scale`, using the `scale` from that screenshot reply (default 2), not `device_info.screen_scale`.
- A screenshot costs a turn to view: only when the tree and `screen_text` can't answer.

## Notes you keep per app

Keep a file per app at `~/.loopctrl/notes/<bundle_id>.md`. Read it when you enter the app; append to it when you learn something the next run would want: where a function lives, a popup that appears, a label that differs from its text, a slow screen. Write the condition you saw, dated, never a rule. Never write personal data, messages, passwords or codes.

## Diagnostics

- `device_info.system`: `screen_locked` (black shots, dead taps; a passcode needs the user), `foreground_app`, thermal, battery.
- `logs{text?}`: `⏱ ✓ <method>` = completed, `⏱ TIMEOUT`, `⛔️`/`✅` = channel state. `config` returns per-method `timing`. `reset` rebuilds the UI channel; then `launch_app` the target.
- `/schema` unreachable = runner not running; the user starts it (the Developer Disk Image is lost on reboot).

## Protocol

No bundled client usable → the Python client (`GET /skill/clients/python`) is the reference for pairing (X25519) and the request envelope (HMAC-SHA256). Follow it exactly.

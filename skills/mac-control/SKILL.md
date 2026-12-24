---
name: mac-control
description: >-
  Safely inspect and automate macOS desktop applications using a CLI-first, zero-focus native Swift
  MCP (`mac-control_native`: AXUIElement, ScreenCaptureKit, PID background input with remote-desktop
  scancode typing, Mini-DSL batch & recipes), with polite foreground Peekaboo fallback, Retina-aware
  capture, automatic modifier cleanup, and optional Feishu remote handoff. Activate when operating
  native Mac apps, diagnosing stuck modifier keys, verifying desktop UI changes, or setting up
  mac-control.
---

# macOS Desktop Control (`mac-control`)

Operate macOS applications reliably and safely by preferring deterministic Tier-0 CLIs first, then zero-focus `mac-control_native` background automation (`ax_tree`, `ax_action`, `bg_input`, `batch`, `capture`), and reserving foreground `mac-control_peekaboo` for fallback only.

All bundled helper scripts live in `../../scripts/` relative to this skill file (i.e. `~/.gemini/config/plugins/mac-control/scripts/`).

---

## Step 0: 4-Tier Non-Disruptive Decision Tree

Before moving the physical mouse or interrupting the user's active window, follow this priority order:

1. **Tier 1 — Native CLI, Tier-0 Bypass & `/browser`**:
   - **Web pages & consoles**: Use Antigravity's built-in `/browser` tool when available before touching desktop GUI.
   - **Zero-GUI macOS bridges**: Prefer official app CLIs (see [references/app-cli-cheatsheet.md](./references/app-cli-cheatsheet.md)) and Tier-0 macOS bypasses — `osascript` (AppleScript/JXA), `shortcuts run`, `x-apple.systempreferences:` deep links, `defaults`, and `ssh` for remote Linux hosts (see [references/tier0-bypass-cheatsheet.md](./references/tier0-bypass-cheatsheet.md)) — to eliminate GUI turns entirely.
2. **Tier 2 — Native Background MCP Engine (`mac-control_native`) [Preferred GUI Path]**:
   - Use `mac-control_native` tools first — they execute in-process in Swift without stealing window focus, hijacking the cursor, or writing temp files:
     - `windows`: `<1ms` cached `CGWindowList` lookup (`windowId`, `pid`, `bounds`, `frontmostApp`), automatically filtering system ghost/menubar overlays (pass `include_all: true` if needed).
     - `ax_tree` → `ax_action`: Batch-IPC (`AXUIElementCopyMultipleAttributeValues`) sparse tree inspection + **1-turn window metadata**. Pass `format: "lines"` for ultra-compact `e12 Button "Save" @420,310` output (~65% fewer tokens than JSON objects). `ax_action` / `bg_input` / `batch` default to `observe_diff: true` so repeat actions on the same app return only `+ added / - removed` UI changes (~70–90% fewer tokens).
     - `bg_input`: Route `click`/`double_click`/`right_click`/`scroll`/`type`/`key` directly to a background `pid` (`CGEvent.postToPid`, chunked Unicode typing for native apps; automatic **US-ANSI hardware scancode typing + temporary ASCII input-source guard** for ≤160-char ASCII commands in VNC/X11/remote desktops—extensible via `MAC_CONTROL_REMOTE_APPS` or `~/.config/antigravity-mac-control/remote-apps.json`—so readable plaintext shell commands with symbols `| > ' " $ - / _` work cleanly without Base64 encoding, and atomic clipboard paste for longer text), or pass `fallback_foreground: true` (in `drive` mode) for polite human-yield + focus/cursor restoration.
     - `capture`: Single-shot `SCScreenshotManager`-first capture (0% idle CPU) with on-demand warm 6-slot `SCStream` + `VideoToolbox` ring-buffer, Apple Vision ANE offline OCR (`ocr_only: true` for 0-image-byte text+coords), Set-of-Mark `som: true`, `blankFrame: true` detection, `region` crop, `max_width` resize, and `skip_if_unchanged: true`.
     - `batch` (**Mini-DSL + Parameterized Recipes**): Execute full multi-step workflows with local control flow in **1 single LLM round-trip**:
       - `smart_click`: tries zero-focus AX first, automatically falls back to Vision OCR `click_text` without an extra discovery turn.
       - `scroll_until`: loops locally (`scroll` + AX/OCR check + `dHash` end-of-scroll detection) at ~140ms/step and optionally clicks on match — turns a 5-turn scroll search into 1 step.
       - `if_element` / `if_text`: conditional `then` / `else` branching inside `batch` (e.g., dismiss optional popups without a separate LLM turn).
       - `click_template`: local grayscale NCC template matching (~15–40ms, 0 vision tokens) for pure-icon controls saved in `~/.config/antigravity-mac-control/templates/`.
       - Per-step `optional: true` (ignore missing optional dialog) and `fallback: {tool, args}` (in-place backup step).
       - **Self-healing Recipes**: `save_recipe: "name"` saves parameterized `{{var}}` steps to `~/.config/antigravity-mac-control/recipes/<name>.json`; next time call `batch(recipe="name", params={...})` for 1-turn execution (and automatic `failedStep` + UI snapshot on failure for 1-turn self-healing); manage via `recipe_action: "list"|"delete"`.
     - `annotate`: Draw a non-intrusive HUD highlight (`box` / `circle` / `pulse` + label) on screen without clicking.
     - `lease`: Optional L3 short-TTL exclusive lease (`acquire` / `renew` / `release` / `list`, default 15s, max 60s, auto-released on disconnect) on an `app`, `window`, or `foreground` for multi-turn workflows on a shared target.
     - **Multi-Agent Broker & 4-Level Scheduler**: Concurrent agents automatically share one persistent `MacControlEngine --broker` daemon over a private Unix socket (`~/.cache/antigravity-mac-control/broker.sock`, falling back to standalone mode if `MAC_CONTROL_BROKER=0` or sandboxed): **L0** lock-free parallel reads (`windows`, `capture`, `ax_tree`) with per-client isolated `refs` & `FrameHashCache` + a 6-slot multi-stream warm `SCStream` pool; **L1** per-app/PID FIFO locks (different apps run in parallel, same app serializes cleanly); **L2** serialized foreground micro-transactions (`fallback_foreground`, `open_app`, and `peekaboo-mcp-proxy.py`) with queue handoff (restoring human focus/cursor only when the queue drains) and `CGEvent` agent tagging (`0x4D434147`); **L3** explicit short-TTL leases. The `Stop` hook also defers modifier reset & HUD `session_end` while another agent is actively executing or holding a lease.
     - **4 Execution Safety Modes & 3 Action Speeds**: Switch anytime via `python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py exec-mode <guide|dry_run|background|drive>` (or `MAC_CONTROL_MODE`) and `hud.py action-speed <slow|balanced|fast>` (or `MAC_CONTROL_ACTION_SPEED`).
     - **Double-Esc emergency abort**: When the user double-taps `Esc` during active GUI control, all 8 modifier keys are immediately released and mutating `native` / `peekaboo` calls pause cleanly (`aborted: true`); reset via `status(clear_abort=true)` only with user confirmation.
   - See [references/model-routing.md](./references/model-routing.md) for optimal Antigravity (`Orchestrator`, `Neon`, `Helium`, `flash` subagents, and Gemini Live API) routing combinations.
3. **Tier 3 — `capture.sh --jpeg` (File-Based Capture)**:
   - Use `~/.gemini/config/plugins/mac-control/scripts/capture.sh --jpeg /path/to/out.jpg` whenever an on-disk image file is required (e.g. delivering screenshots via `feishu_send_file`).
4. **Tier 4 — Foreground `mac-control_peekaboo` Fallback**:
   - Reserve `mac-control_peekaboo` for apps/canvases that reject background `AX` and `postToPid` events. The proxy automatically waits briefly if the user is actively typing/mousing (`MAC_CONTROL_POLITE_YIELD=1`) and resets stuck modifiers via the `Stop` hook.
   - **Rule of thumb**: **CLI / `ax_action` / `bg_input` executes silently; `native:capture` / `batch` verifies in 1 turn.**

### Fewest-Turns Recipe (default for every GUI task)

A model turn costs seconds, a local step milliseconds. The slow pattern is *capture → open image → click → capture → open image*. Avoid it:

1. **Do not open the image by default.** `capture` lists the visible text as `screenText` (`"label @x,y"`, screen points). If the target is listed, act on it immediately. Open the image (`read_file`) only for icons, layout or colors.
2. **Do not capture after an action.** `ax_action`, `bg_input`, `batch` and Peekaboo actions reply with the resulting UI (`tree` with fresh refs, and `screenText` for web, Electron, canvas and remote-desktop windows). Continue from that reply.
3. **Send several steps as one `batch`**: everything you can already predict (open, wait, click, type, confirm) belongs in the same call.
4. **Know the label? Skip the look**: `ax_action(app, query="Save")` or a `click_text` step finds and presses in one call.
5. **Wait for a condition, never a fixed time**: `wait_for_element` (~2 ms per check), `wait_for_text` for windows without AX, or `wait_for_change` directly after the action.
6. Pass `observe: false` / `text: false` when the reply does not matter; `ax_tree(verbose: true)` restores `frame` and default states.

```json
{"steps":[{"tool":"open_app","args":{"app":"Notes"}},
          {"tool":"wait_for_element","args":{"app":"Notes","query":"New Note"}},
          {"tool":"ax_action","args":{"app":"Notes","query":"New Note"}}],
 "action_speed":"fast"}
```

### Fast-Path Model Delegation (`Gemini Helium` Desktop Operator)

Because `mac-control_native` local operations run in milliseconds (`windows` `<15 ms`, warm `capture` `<20 ms`, `ax_tree` `~30–60 ms`), >95% of end-to-end GUI latency comes from LLM turn latency and long conversation context.

- **1–2 steps** (single screenshot, quick window check, one click): run directly in the current turn to avoid subagent startup latency (~1–2 s).
- **3+ step GUI loops** (multi-step app navigation, form filling, iterative capture/verify cycles) when the main session is on a heavy model (e.g., Neon High / Carbon): delegate the desktop execution loop via `invoke_subagent`:
  - `TypeName`: `"self"`
  - `Role`: `"Fast Desktop Operator"`
  - `Model`: `"Gemini Helium (Low)"` for native AppKit/AX or SoM workflows; upgrade to `"Gemini Helium (Medium)"` for dense Electron/Canvas/WebGL visual targeting (or `"flash"` if Helium is unavailable).
  - Skip delegation if the current conversation is already running on `Gemini Helium`.
  - When dispatching follow-up GUI tasks in the same conversation, **reuse the existing `Fast Desktop Operator` subagent via `send_message`** instead of spawning a new subagent each time (saves ~1–2 s cold startup per follow-up task).
  - Pass a self-contained brief (target app/window, exact goal, safety constraints, and explicit instruction to follow the Fewest-Turns Recipe: `ax_tree(format="lines")` or `capture(ocr_only=true)`, Mini-DSL `batch` / `recipe`, and incremental `observe_diff` replies) and return a concise structured summary.

---

## Step 1: Environment & Permission Check

Before a multi-step GUI workflow (or when troubleshooting missing tools/permissions):

```bash
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json
```

- Confirm `"ok": true` (`mac-control_native` engine ready, `Screen Recording: true`, `Accessibility: true`, and `peekaboo` available for fallback).
- Note `"display"` (`logicalWidth`, `logicalHeight`, `scale`), `"modifiersOk": true`, `"pythonAccessibilityTrusted"`, and `"captureScriptOk": true`.
- **MCP server selection**: Use `mac-control_native` as the primary GUI engine; if falling back to Peekaboo and `"duplicateGlobalPeekabooMcp": true`, explicitly call `mac-control_peekaboo` rather than any duplicate global `peekaboo` MCP server.
- If required permissions are missing, prompt the user or run `doctor.py --open-settings` so they can enable them in **System Settings > Privacy & Security**. Never click or bypass permission prompts yourself.

---

## Step 2: Retina-Safe Screenshots & Coordinate Mapping

- **Prefer `native:capture` (inline) or `capture.sh --jpeg` + `read_file` over `peekaboo see`**: `SCScreenshotManager.captureImage` inside `mac-control_native` returns a compact 1x JPEG + metadata in a single MCP response (~100ms, even for occluded background windows). When a saved file is needed, run:
  ```bash
  ~/.gemini/config/plugins/mac-control/scripts/capture.sh --jpeg /path/to/scratch/screen.jpg
  ```
  Pass `--png` for lossless PNG, `--quality <1-100>` (default `80`) for JPEG, `--display <n>` for secondary monitors, or `--raw` for native 2x Retina pixels.
- By default, primary full-screen captures automatically downsample Retina 2x captures to logical 1x (`scaleX == 1.0`, ~75% fewer pixels and direct 1:1 logical screen coordinates) using cached display geometry. Pass `--raw` if full native Retina pixels are explicitly needed.
- Inspect the returned JSON (`pixelWidth`, `pixelHeight`, `logicalWidth`, `logicalHeight`, `scaleX`, `scaleY`, `resampled`) and only open the image with `read_file` when `screenText` / OCR cannot target an icon or layout detail:
  - **1x / scaled 1:1 display (`scaleX == 1.0`)**: pixel coordinates in the image equal logical screen click coordinates directly.
  - **Retina 2x display (`scaleX == 2.0`)**: divide full-screen image pixel coordinates by `scaleX` / `scaleY`:
    ```text
    click_x = round(image_x / scaleX)
    click_y = round(image_y / scaleY)
    ```
- Also avoid `peekaboo image` with `app_target` when overlapping panels exist unless you verified window bounds; prefer `mac-control_native:capture(app=...)` or full-screen `capture.sh` for unambiguous modal/sheet positions.
- **Sandbox note**: Running `agy --sandbox` can restrict `/usr/sbin/screencapture` inside `capture.sh` and access to the HUD Unix socket (`hud.sock`); run desktop capture/control workflows outside `--sandbox` or allow desktop access.

---

## Step 3: Text Input Under Active CJK IME & Remote Desktops (VNC / X11)

- **Preferred (Tier 2 — `mac-control_native:bg_input`)**: Always use `mac-control_native:bg_input(action="type", app=..., text=..., key_mode="auto")` FIRST (or chain it inside `batch`).
  - On **VNC / X11 / remote desktops**: `key_mode="auto"` automatically uses ~0.3s US-ANSI hardware scancodes with a temporary ASCII input-source guard for ≤160-char ASCII shell commands (so symbols like `| > ' " $ - / _` arrive cleanly without Base64 encoding or CJK IME corruption), and atomic clipboard paste for longer text or non-ASCII text. Custom remote-desktop clients can be registered locally in `~/.config/antigravity-mac-control/remote-apps.json` (`{"apps": ["..."]}`) or via `MAC_CONTROL_REMOTE_APPS`.
  - On **native macOS apps**: `key_mode="auto"` injects Unicode directly to the target PID without stealing focus or clobbering the clipboard.
  - **Do NOT fall back to `mac-control_peekaboo` (12–20s)** unless `bg_input` is explicitly rejected by the target window.
- **Tier-4 Fallback (`mac-control_peekaboo`, only if `bg_input` fails)**:
  - **Do NOT use `peekaboo type` for ASCII identifiers, code, URLs, or symbols** whenever an OS input method (Chinese Pinyin, Wubi, Japanese, Korean IME, etc.) may be active — the IME intercepts keystrokes and corrupts characters.
  - Instead:
    1. `peekaboo click` the target input box.
    2. Call `peekaboo paste` with `{ "text": "..." }` and **omit the `app` parameter** when targeting browsers or multi-window Electron apps (matching by `app` name can fail to focus auxiliary windows). Note that `peekaboo paste` atomically backs up and restores the user's previous clipboard after `restore_delay_ms` (default `150` ms; raise to `300` ms on slower Electron/web inputs if restore races with paste).
    3. **Modifier cleanup**: MCP calls through `mac-control_peekaboo` are cleaned automatically by `peekaboo-mcp-proxy.py` and the `Stop` hook—**never spend an extra `run_command` turn calling `reset-modifiers.py` or `sleep` after MCP calls**. Only append `python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --force` at the end of a shell script when invoking the raw `peekaboo` CLI binary directly.
    4. Check the pasted text in the `screenText` of the reply before clicking Submit; capture only if it is not listed.

---

## Step 4: Window Control & Delayed Layout Shifts

- **Launch URLs/files via `open`**:
  ```bash
  open -a "Google Chrome" "https://example.com"
  ```
  Avoid `osascript` scripting Google Chrome or System Events, which frequently triggers macOS TCC automation blocks or AppleEvent timeouts (`-1712`).
- **Un-minimize Dock windows with `open -a`**: Dock-minimized windows (especially Electron apps such as Obsidian) may still be reported as `ON-SCREEN` by `peekaboo list`, fail `peekaboo window focus`, and remain minimized in the Dock after `peekaboo app focus`. Run `open -a "<AppName>"` first to reliably un-minimize and bring the window to the foreground.
- **Move/focus windows by title substring**: Use `peekaboo window` matching a stable title substring rather than assuming a numeric `window_id`, and move the target window clear of overlays before clicking.
- **Late layout shifts**: Web pages often inject banners that shift `y` by ~30–60 px. Use a `click_text` step (it locates the label at click time) instead of stored coordinates for small controls.
- **Long-running keep-awake (`caffeinate`)**: Never launch `caffeinate` with `run_command(..., IsDaemon=true)` (it leaves a perpetually `RUNNING` step that stalls `agy --output-format stream-json` progress streaming and stacks duplicate processes). Use a single-shot detached command instead:
  ```bash
  pgrep -x caffeinate >/dev/null || nohup caffeinate -di -t 3600 >/dev/null 2>&1 &
  ```

---

## Step 5: Stuck Modifier Keys (Automatic for MCP, Shell-Only for Raw CLI)

Raw `peekaboo paste` (`Cmd+V`), `hotkey`, and `type` can leave a virtual modifier key (`Command ⌘`, `Shift`, `Control`, `Option`) latched inside macOS Dock / WindowServer (symptom: clicking Dock icons reveals them in Finder instead of activating the app) — **even when `CGEventSourceFlagsState` reads `0x20000000` (`cmd: false`)**.

**Rules (do NOT waste turns on redundant resets)**:
- **MCP tool calls (`mac-control_native` and `mac-control_peekaboo`)**: Modifier cleanup is **already automatic** — `mac-control_native` tracks every modifier state cleanly, and both `peekaboo-mcp-proxy.py` (immediately after `paste`/`hotkey`/`type`) and the plugin's `Stop` hook (`stop-modifier-guard.py`) run `check_and_reset(force=True)` automatically. **Do NOT waste an extra LLM turn or `run_command` calling `reset-modifiers.py` or `sleep` after MCP calls.**
- **Raw `peekaboo` CLI shell scripts ONLY**: When invoking the raw `peekaboo` binary directly inside a shell command (`peekaboo paste` / `hotkey` / `type`), append `python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --force` at the end of that same shell command.
- **Manual recovery**: Run `reset-modifiers.py --force` directly only when the user reports a stuck modifier key (do not skip `--force` based on `--check` alone, because Dock/WindowServer can hold a phantom `Command` latch that only explicit `keyUp` events flush).

```bash
python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --force
```

Pass `--check` only when diagnosing without sending events. Confirm `"ok": true`.

---

## Step 6: Pairing with `feishu-remote` (Mobile-to-Mac Remote Control)

When the `feishu-remote` plugin is also installed (`"remoteReady": true` in `doctor.py`):

1. A user on mobile Feishu sends a desktop request to the local Antigravity bridge.
2. Antigravity carries out the task locally using CLI + `mac-control`.
3. Send visual confirmation back to the user's phone via `feishu-remote` MCP (`tools` server: lazy-loaded `feishu_send_file` for PNG screenshots captured by `capture.sh`, or eager `feishu_send_card` for structured summaries). Always crop or mask personal identifiers (account names, emails, session IDs, local home paths) before sending screenshots externally.

---

## Step 7: Live Desktop HUD Visualization

`mac-control` automatically renders a native, click-through macOS HUD overlay (`scripts/hud/MacControlHUD.swift`) whenever `mac-control_native`, `mac-control_peekaboo`, `capture.sh`, or desktop `open -a` / `peekaboo` / `obsidian-cli` commands run:
- **Visual elements**: Glowing screen border, top floating status pill, click/move ripples, drag arrows, bottom hotkey keycaps / scroll toast, and screenshot flash (no crosshair clutter).
- **Zero interference & zero screenshot pollution**: Uses `ignoresMouseEvents = true`, `.accessory` policy (never steals focus), `sharingType = .none`, and `capture_prepare` auto-hiding right before `/usr/sbin/screencapture` or `see`/`image`.
- **Strict privacy redaction**: `paste`, `type`, and `set_value` only display character counts (e.g. `📋 粘贴文本 · 18 字符`) — never plaintext contents.
- **User controls**:
  ```bash
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py demo     # Visual showcase
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py status   # Inspect HUD state & mode
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py quiet    # Pill-only quiet mode (no border/ripples)
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py full     # Full visual mode (border, ripples, toast)
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py disable  # Turn off HUD (or MAC_CONTROL_HUD=0)
  python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py enable   # Re-enable HUD
  ```

---

## Step 8: Safety & Privacy Boundaries

- Never click through, dismiss, compute, or bypass macOS TCC prompts, login/QR screens, 2FA challenges, or CAPTCHAs — stop and ask the user.
- Never display, type, paste, screenshot, or log secrets (`appSecret`, OAuth tokens, API keys, passwords).
- Never store credentials or machine-specific paths inside the `mac-control` plugin folder.

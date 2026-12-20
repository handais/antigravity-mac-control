---
name: mac-control
description: >-
  Safely inspect and automate macOS desktop applications using a CLI-first, GUI-fallback workflow
  with Peekaboo MCP, Retina-aware capture, CJK IME paste protection, CoreGraphics modifier cleanup,
  and optional Feishu remote handoff. Activate when operating native Mac apps, diagnosing stuck
  modifier keys, verifying desktop UI changes, or setting up the mac-control plugin.
---

# macOS Desktop Control (`mac-control`)

Operate macOS applications reliably and safely by preferring deterministic CLIs first and using Peekaboo GUI automation + Retina-aware visual verification where needed.

All bundled helper scripts live in `../../scripts/` relative to this skill file (i.e. `~/.gemini/config/plugins/mac-control/scripts/`).

---

## Step 0: 4-Tier Non-Disruptive Decision Tree

Before moving the physical mouse or interrupting the user's active window, follow this priority order:

1. **Tier 1 — Native CLI & `/browser`**:
   - **Web pages & consoles**: Use Antigravity's built-in `/browser` tool when available before touching desktop GUI.
   - **Apps with an official CLI**: Prefer the app's native CLI for actions, state reload, and error logs (see [references/app-cli-cheatsheet.md](./references/app-cli-cheatsheet.md)), e.g. Obsidian (`/Applications/Obsidian.app/Contents/MacOS/obsidian-cli` — never the outdated Homebrew `/opt/homebrew/bin/obsidian-cli`), `open -a "<App>" "<url-or-file>"`, `defaults read`.
2. **Tier 2 — Native Background MCP Engine (`mac-control_native`) [Preferred GUI Path]**:
   - Use `mac-control_native` tools first — they execute in-process in Swift without stealing window focus, hijacking the cursor, or writing temp files:
     - `windows`: `<15ms` `CGWindowList` lookup (`windowId`, `pid`, `bounds`, `frontmostApp`).
     - `ax_tree` → `ax_action`: Batch-IPC (`AXUIElementCopyMultipleAttributeValues`) sparse tree inspection + zero-focus background controls (`press`, `set_value`, `confirm`, `show_menu`) protected by an **un-bypassable local physical Confirm Gate** (`ConfirmGatePanel` requiring a physical human click for destructive buttons).
     - `bg_input`: Route `click`/`double_click`/`right_click`/`scroll`/`type`/`key` directly to a background `pid` (`CGEvent.postToPid`, chunked Unicode typing bypasses CJK IME), or pass `fallback_foreground: true` (in `drive` mode) for polite human-yield + focus/cursor restoration.
     - `capture`: Warm on-demand `SCStream` + `VideoToolbox` ring-buffer capture (30 fps cap, 0% static CPU), supporting `som: true` (**Set-of-Mark** numbered `[e1]`/`[e2]` AX boxes drawn in memory + cached refs for `ax_action`), `region` crop, `max_width` resize, 64-bit perceptual `frameHash` + `changed` detection, and `skip_if_unchanged: true` to save vision tokens.
     - `batch`: Chain `ax_action` / `bg_input` / `wait_for_change` / `annotate` / `sleep` + optional `capture_after` in **1 single LLM round-trip**, with **instant physical mouse takeover** (`pause_on_mouse_move`) halting remaining steps if the user moves the cursor.
     - `annotate`: Draw a non-intrusive HUD highlight (`box` / `circle` / `pulse` + label) on screen without clicking.
     - **4 Execution Safety Modes**: Switch anytime via `python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py exec-mode <guide|dry_run|background|drive>` (or `MAC_CONTROL_MODE`).
     - **Double-Esc emergency abort**: When the user double-taps `Esc` during active GUI control, all 8 modifier keys are immediately released and mutating `native` / `peekaboo` calls pause cleanly (`aborted: true`); reset via `status(clear_abort=true)` only with user confirmation.
   - See [references/model-routing.md](./references/model-routing.md) for optimal Antigravity (`Orchestrator`, `Neon`, `Helium`, `flash` subagents, and Gemini Live API) routing combinations.
3. **Tier 3 — `capture.sh --jpeg` (File-Based Capture)**:
   - Use `~/.gemini/config/plugins/mac-control/scripts/capture.sh --jpeg /path/to/out.jpg` whenever an on-disk image file is required (e.g. delivering screenshots via `feishu_send_file`).
4. **Tier 4 — Foreground `mac-control_peekaboo` Fallback**:
   - Reserve `mac-control_peekaboo` for apps/canvases that reject background `AX` and `postToPid` events. The proxy automatically waits briefly if the user is actively typing/mousing (`MAC_CONTROL_POLITE_YIELD=1`) and resets stuck modifiers via the `Stop` hook.
   - **Rule of thumb**: **CLI / `ax_action` / `bg_input` executes silently; `native:capture` / `batch` verifies in 1 turn.**

---

## Step 1: Environment & Permission Check

Before a multi-step GUI workflow (or when troubleshooting missing tools/permissions):

```bash
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json
```

- Confirm `"ok": true` (`peekaboo` installed, `Screen Recording: true`, `Accessibility: true`).
- Note `"display"` (`logicalWidth`, `logicalHeight`, `scale`), `"modifiersOk": true`, `"pythonAccessibilityTrusted"`, and `"captureScriptOk": true`.
- **MCP server selection**: Explicitly call `mac-control_peekaboo` rather than any duplicate global `peekaboo` MCP server (when `"duplicateGlobalPeekabooMcp": true`).
- If required permissions are missing, prompt the user or run `doctor.py --open-settings` so they can enable them in **System Settings > Privacy & Security**. Never click or bypass permission prompts yourself.

---

## Step 2: Retina-Safe Screenshots & Coordinate Mapping

- **Prefer `native:capture` (inline) or `capture.sh --jpeg` + `read_file` over `peekaboo see`**: `SCScreenshotManager.captureImage` inside `mac-control_native` returns a compact 1x JPEG + metadata in a single MCP response (~100ms, even for occluded background windows). When a saved file is needed, run:
  ```bash
  ~/.gemini/config/plugins/mac-control/scripts/capture.sh --jpeg /path/to/scratch/screen.jpg
  ```
  Pass `--png` for lossless PNG, `--quality <1-100>` (default `80`) for JPEG, `--display <n>` for secondary monitors, or `--raw` for native 2x Retina pixels.
- By default, primary full-screen captures automatically downsample Retina 2x captures to logical 1x (`scaleX == 1.0`, ~75% fewer pixels and direct 1:1 `peekaboo click` coordinates) using cached display geometry. Pass `--raw` if full native Retina pixels are explicitly needed.
- Inspect the returned JSON (`pixelWidth`, `pixelHeight`, `logicalWidth`, `logicalHeight`, `scaleX`, `scaleY`, `resampled`) and view the PNG with `read_file`:
  - **1x / scaled 1:1 display (`scaleX == 1.0`)**: pixel coordinates in the image equal `peekaboo click` coordinates directly.
  - **Retina 2x display (`scaleX == 2.0`)**: divide full-screen image pixel coordinates by `scaleX` / `scaleY`:
    ```text
    click_x = round(image_x / scaleX)
    click_y = round(image_y / scaleY)
    ```
- Also avoid `peekaboo image` with `app_target` when overlapping panels exist unless you verified window bounds; full-screen `capture.sh` shows exact modal/sheet positions without ambiguity.
- **Sandbox note**: Running `agy --sandbox` can restrict `/usr/sbin/screencapture` inside `capture.sh` and access to the HUD Unix socket (`hud.sock`); run desktop capture/control workflows outside `--sandbox` or allow desktop access.

---

## Step 3: Text Input Under Active CJK / Chinese Input Methods

- **Do NOT use `peekaboo type` for ASCII identifiers, code, URLs, or symbols** whenever an OS input method (Chinese Pinyin, Wubi, Japanese, Korean IME, etc.) may be active — the IME intercepts keystrokes and corrupts characters.
- Instead, follow this sequence:
  1. `peekaboo click` the target input box.
  2. Call `peekaboo paste` with `{ "text": "..." }` and **omit the `app` parameter** when targeting browsers or multi-window Electron apps (matching by `app` name can fail to focus auxiliary windows). Note that `peekaboo paste` atomically backs up and restores the user's previous clipboard after `restore_delay_ms` (default `150` ms; raise to `300` ms on slower Electron/web inputs if restore races with paste).
  3. Capture a fresh screenshot with `capture.sh` and inspect with `read_file` before clicking Submit.

---

## Step 4: Window Control & Delayed Layout Shifts

- **Launch URLs/files via `open`**:
  ```bash
  open -a "Google Chrome" "https://example.com"
  ```
  Avoid `osascript` scripting Google Chrome or System Events, which frequently triggers macOS TCC automation blocks or AppleEvent timeouts (`-1712`).
- **Un-minimize Dock windows with `open -a`**: Dock-minimized windows (especially Electron apps such as Obsidian) may still be reported as `ON-SCREEN` by `peekaboo list`, fail `peekaboo window focus`, and remain minimized in the Dock after `peekaboo app focus`. Run `open -a "<AppName>"` first to reliably un-minimize and bring the window to the foreground.
- **Move/focus windows by title substring**: Use `peekaboo window` matching a stable title substring rather than assuming a numeric `window_id`, and move the target window clear of overlays before clicking.
- **Re-capture before small targets**: Web pages and desktop apps often inject delayed top banners or toolbars that shift vertical (`y`) coordinates by ~30–60 px. Take a fresh `capture.sh` screenshot right after transitions settle before clicking small controls.
- **Long-running keep-awake (`caffeinate`)**: Never launch `caffeinate` with `run_command(..., IsDaemon=true)` (it leaves a perpetually `RUNNING` step that stalls `agy --output-format stream-json` progress streaming and stacks duplicate processes). Use a single-shot detached command instead:
  ```bash
  pgrep -x caffeinate >/dev/null || nohup caffeinate -di -t 3600 >/dev/null 2>&1 &
  ```

---

## Step 5: Release Stuck Modifier Keys

`peekaboo paste` (`Cmd+V`), `hotkey`, and `type` can occasionally leave a virtual modifier key (`Command ⌘`, `Shift`, `Control`, `Option`) stuck in macOS HID state (symptom: clicking Dock icons reveals them in Finder instead of launching).

The `mac-control` plugin bundles a `Stop` hook that automatically checks and releases any stuck modifier when a turn ends. After heavy GUI hotkey/paste sequences — or immediately if unexpected modifier behavior appears — you can also run it explicitly:

```bash
python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py
```

Pass `--check` to inspect without sending events, or `--force` to cycle all 8 modifier keycodes. Confirm `"ok": true`.

---

## Step 6: Pairing with `feishu-remote` (Mobile-to-Mac Remote Control)

When the `feishu-remote` plugin is also installed (`"remoteReady": true` in `doctor.py`):

1. A user on mobile Feishu sends a desktop request to the local Antigravity bridge.
2. Antigravity carries out the task locally using CLI + `mac-control`.
3. Send visual confirmation back to the user's phone via `feishu-remote` MCP (`tools` server: lazy-loaded `feishu_send_file` for PNG screenshots captured by `capture.sh`, or eager `feishu_send_card` for structured summaries). Always crop or mask personal identifiers (account names, emails, session IDs, local home paths) before sending screenshots externally.

---

## Step 7: Live Desktop HUD Visualization

`mac-control` automatically renders a native, click-through macOS HUD overlay (`scripts/hud/MacControlHUD.swift`) whenever `mac-control_peekaboo`, `capture.sh`, or desktop `open -a` / `peekaboo` / `obsidian-cli` commands run:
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

# Changelog / 更新日志

All notable changes to **Mac Desktop Control (`mac-control`)** are documented in this file.

---

## [Unreleased]

---

## [2.3.0] - 2026-12-24

### Added / 新增
- **Multi-Agent Single-Broker Concurrency (`MacControlEngine --broker`, `lease`)**: Concurrent agents automatically share one persistent broker daemon over a private Unix socket with L0 lock-free parallel reads (per-client isolated AX refs & `FrameHashCache`), L1 per-app FIFO locks, L2 serialized foreground micro-transactions with queue handoff & `0x4D434147` `CGEvent` tagging, and L3 short-TTL exclusive `lease` (`acquire`/`renew`/`release`/`list`).
- **Mini-DSL `batch` & Parameterized Self-Healing Recipes**: Added `smart_click` (AX → Vision OCR fallback), `scroll_until`, `if_element` / `if_text`, `click_template` (grayscale NCC), per-step `optional` / `fallback`, and `save_recipe` / `recipe` / `params` / `recipe_action` stored under `~/.config/antigravity-mac-control/recipes/`.
- **Remote Desktop Hardware Scancode Typing & Local Custom App Registry**: Added US-ANSI hardware scancode typing + temporary ASCII input-source guard for ≤160-char ASCII commands (`bg_input(action="type", key_mode="auto")`), extensible via `~/.config/antigravity-mac-control/remote-apps.json` or `MAC_CONTROL_REMOTE_APPS`.
- **Ultra-Compact AX & Incremental Diffs**: Added `ax_tree(format="lines")` (~65% fewer tokens) and default `observe_diff: true` incremental UI diffs (~70–90% fewer tokens vs full trees), plus Tier-0 GUI bypass cheatsheet (`references/tier0-bypass-cheatsheet.md`).
- **Fewer model turns**: `capture` lists visible text as `screenText` (`"label @x,y"`), so clients that save images to a file need no extra `read_file` turn (`text: false` or `MAC_CONTROL_CAPTURE_TEXT=0` turns it off). `ax_action` / `bg_input` / `batch` now return the resulting UI by default (`observe: false` to skip), with `screenText` for web, Electron, canvas and remote-desktop windows. The Peekaboo proxy appends the same text to actions and `image` (`MAC_CONTROL_OBSERVE=0` to disable).
- `batch` documents every step type and its arguments in the tool schema; English app names such as "Finder" find localized windows.
- **`observe: true`** on `ax_action` / `bg_input` / `batch`: returns the settled AX tree with fresh refs in the same reply, saving the follow-up `ax_tree` turn.
- `ax_tree(verbose: true)` restores the full node fields; the launcher warms Vision OCR in the background after a build (`--warm-ocr`).

### Improved / 优化
- **Capture & Window Pipeline Performance**: Added 50 ms `CGWindowList` micro-cache (`windows` sub-millisecond), 6-slot cross-`max_width` warm `SCStream` reuse, per-target stream cooldowns, parallel OCR + JPEG encoding, GPU-aligned `ocr_only` captures, and `Fast Desktop Operator` subagent reuse guidance.
- **Rules & Docs Consistency**: Removed redundant post-MCP `reset-modifiers.py` instructions (already handled automatically by `peekaboo-mcp-proxy.py` and the `Stop` hook), and added automated doc-consistency and expanded privacy-guard tests (`test_multi_agent.py`, `test_llm_turn_reduction.py`, `test_turn_savings.py`).
- `batch` samples the `wait_for_change` baseline before the preceding action, so fast UI updates no longer run into the 2.5 s timeout; small changes are reported as `changeScale: "minor"` after 0.8 s (pass `min_hamming` to require a large change).
- Cached ScreenCaptureKit filters: single captures ~75 ms → ~40 ms. `ax_tree` reads value and visible children in one IPC, and queries stop at the first match (~68 ms → ~2 ms).
- OCR results are reused for pixel-identical frames.
- Window captures reuse their filter for every window (~88 ms → ~40 ms for windows that macOS omits from its single-window query; those were also treated as unknown elsewhere).
- Merged four HUD config caches into one, shared the frame/bounds/timing helpers, and replaced six overlapping test files with `test_bug_properties.py` (one property per fixed bug), `test_invariants.py` (exhaustive checks and Z3 proofs, `pip install z3-solver`), `test_engine.py` and `test_plugin.py`.

### Changed / 变更
- `ax_tree` omits `frame` (when `cx`/`cy` exist), `enabled: true`, `focused: false` and menu/scroll actions by default (~40% smaller for typical apps).

### Fixed / 修复
- `click_text` no longer accepts a garbled substring from fast OCR over an exact match from accurate OCR.
- **Peekaboo gate bypasses**: escaped method names, JSON-RPC batches, lone surrogates and non-object arguments reached Peekaboo in `guide` / `dry_run` / `background` or after an abort. The gate now parses every candidate message, refuses what it cannot parse, and re-checks the abort flag after the polite wait.
- **Confirm Gate**: covers 清倒废纸篓 / 立即删除 / Delete Immediately / Empty Bin, and `bg_input` Return, Space, typed newlines and Finder's delete shortcuts, which previously pressed a destructive default button unchecked.
- `open_app` inside `batch` launched apps in `guide` / `dry_run`; it now previews, and opens without activation in `background`.
- The HUD PID file could name an unrelated process (or 0 / -1), which `stop` would then signal; the executable is now verified.
- Extreme coordinates, window ids and regions crashed the engine.
- `skip_if_unchanged` compared with the previous frame, hiding slow drift; it now compares with the last image the model received and reports small differences as `contentChanged`.
- Guide-mode highlights from Peekaboo calls never appeared; the Stop hook ignored persisted quiet mode; long cache paths gave the scripts and the engine different HUD sockets; numeric and string request ids collided; concurrent config writes lost updates.

---

## [2.2.0] - 2026-12-18

### Added / 新增
- **Set-of-Mark (`som: true`) Annotated Capture (`MacControlEngine.swift`)**:
  - Added optional `som: true` / `som_max_nodes` to `native:capture`: overlays numbered AX bounding boxes (`[e1]`, `[e2]`, ...) onto the in-memory JPEG/PNG (never polluting the live desktop) and populates `ax_action` refs in a single turn.
- **Un-bypassable Local Physical Confirm Gate (`MacControlHUD.swift`, `MacControlEngine.swift`)**:
  - Upgraded destructive `ax_action` (`press` / `confirm`) protection from an LLM-supplied flag to a native floating macOS confirmation panel (`ConfirmGatePanel`) requiring a physical human click (**Allow / Deny**) to write a one-time decision token (fail-closed if HUD is unavailable; resistant to indirect prompt injection).
- **4 Explicit Execution Safety Modes (`MacControlEngine.swift`, `hud.py`, `peekaboo-mcp-proxy.py`)**:
  - Added `guide` (visual `annotate` instructions only), `dry_run` (preview highlight + planned action with zero OS input), `background` (allows silent `AX` / `postToPid`, blocks foreground cursor/focus control), and `drive` (full 4-tier control). Configurable via `python3 scripts/hud.py exec-mode <mode>` or `MAC_CONTROL_MODE`.
- **Instant Physical Mouse Takeover & Double-Esc Modifier Release (`MacControlEngine.swift`, `MacControlHUD.swift`)**:
  - Added `pause_on_mouse_move` in `batch` (automatically active whenever foreground steps exist): if the user moves the physical mouse `> 25 pt`, remaining steps halt immediately (`pausedByHuman: true`).
  - Double-tapping `Esc` now also sends CoreGraphics `keyUp` events for all 8 modifier keycodes (`⌘` / `⇧` / `⌃` / `⌥`) so aborted shortcut sequences never leave keys stuck.
- **Universal MCP Config Exporter (`run-native-mcp.sh --print-config`, `doctor.py --print-config`)**:
  - One-command JSON config output ready to paste into Claude Code, Cursor, Codex, or Antigravity.

---

## [2.1.0] - 2026-12-17

### Added / 新增
- **On-Demand Warm `SCStream` + `VideoToolbox` Ring-Buffer (`MacControlEngine.swift`, `run-native-mcp.sh`)**:
  - Added `WarmStreamManager` (`10 fps` on-demand `SCStream` with 12s auto-idle teardown), slashing repeat `native:capture` latency to sub-20ms without idle CPU drain.
  - Added `region` logical cropping, `max_width` downscaling (preserving accurate `scaleX`/`scaleY`), 64-bit `dHash` (`frameHash` + `changed`), and `skip_if_unchanged` zero-token unchanged-frame skipping.
- **Skydive-Grade Human-AI Safety & Collaboration (`MacControlEngine.swift`, `MacControlHUD.swift`, `peekaboo-mcp-proxy.py`, `mcp_config.json`)**:
  - Added eager `annotate` tool (`box` / `circle` / `pulse` + callout pill) on the click-through Swift HUD for pointing out controls without clicking.
  - Added global **Double-Tap `Esc` Emergency Kill Switch** in `MacControlHUD.swift` (`abort.flag` with 15s TTL), enforced across `native` (`ax_action`, `bg_input`, `batch`) and `peekaboo-mcp-proxy.py`, plus `status(clear_abort=true)` reset.
  - Added destructive-button confirmation guard in `ax_action` (`永久删除` / `清空废纸篓` / `确认支付` / `delete permanently` / `empty trash`, etc.): auto-highlights target element and returns `needsConfirmation: true` unless `confirmed: true`.
- **Smart `wait_for_change` Step & Multi-Model Routing Guide (`MacControlEngine.swift`, `skills/mac-control/references/model-routing.md`, `SKILL.md`)**:
  - Added `wait_for_change` (`dHash` poll + settle detector) and `annotate` step support inside `batch`.
  - Documented optimal multi-model routing combinations for Google Antigravity (`Orchestrator`, `Gemini 4 Neon`, `Hydrogen`, `flash` subagents, and `Gemini Live API`).

### Improved / 优化
- **Batch Mach IPC `ax_tree`**: Upgraded accessibility traversal from per-attribute IPC reads to single-call `AXUIElementCopyMultipleAttributeValues` plus structural container pruning, cutting `ax_tree` lookup latency while keeping `AXSecureTextField` strictly `[REDACTED]`.

---

## [2.0.0] - 2026-12-14

### Added / 新增
- **Native Swift High-Speed & Background MCP Engine (`scripts/native/MacControlEngine.swift`, `scripts/run-native-mcp.sh`, `mcp_config.json`)**:
  - Added the `native` MCP server (`mac-control_native`) exposing 7 fast, non-disruptive tools: `windows` (<10ms `CGWindowList`), `capture` (in-memory `ScreenCaptureKit` JPEG/PNG returning base64 image + logical coordinates inline in 1 LLM turn, even for occluded background windows, with `/usr/sbin/screencapture` fallback), `ax_tree` (sparse `AXUIElement` tree with `AXSecureTextField` redaction), `ax_action` (zero-focus `AXPress`/`AXSetValue`/etc.), `bg_input` (`CGEvent.postToPid` clicks, scrolls, chunked IME-safe Unicode typing, and key chords without moving the physical cursor, plus optional `fallback_foreground` polite restore), `batch` (multi-step execution + `capture_after` in 1 round-trip), and `status`.
  - Auto-compiled and hash-cached in `~/.cache/antigravity-mac-control/` with atomic build locking.
- **Polite User-Yield & Quiet HUD Mode (`peekaboo-mcp-proxy.py`, `hud.py`, `MacControlHUD.swift`)**:
  - Added `CGEventSourceSecondsSinceLastEventType` human-activity yield guard (`MAC_CONTROL_POLITE_YIELD`, default on) before foreground `peekaboo` mutating actions so active typing/mouse input is never rudely interrupted.
  - Added `hud.py quiet` / `full` display mode (`MAC_CONTROL_HUD_MODE`) so quiet mode renders only the unobtrusive top status pill without full-screen borders, ripples, or capture flash.

### Fixed & Improved / 修复与优化
- **Hot-Path Latency (`capture.sh`, `hud-command-hook.sh`, `hooks.json`, `stop-modifier-guard.py`, `peekaboo-mcp-proxy.py`, `doctor.py`)**:
  - Added `--jpeg` / `--png` / `--quality` and auto-`.jpg`/`.jpeg` support to `capture.sh` (using `/usr/sbin/screencapture -x -t jpg` + `sips` JPEG resampling for ~6.5x smaller payloads) and skipped blocking `capture_prepare` sleep by default (`sharingType = .none` already shields the HUD).
  - Added `hud-command-hook.sh` shell pre-filter for `PreToolUse` (`run_command`) to short-circuit non-GUI commands in ~1-2ms without spawning Python; fast-pathed `stop-modifier-guard.py` before importing `hud.py`; cached `reset-modifiers.py` module in `peekaboo-mcp-proxy.py`; extended `doctor.py` with `nativeEngine` diagnostics.

---

## [1.2.0-unreleased-fixes]

### Fixed & Improved / 修复与优化
- **Retina Capture & Window Selection (`capture.sh`)**:
  - Added default 1x primary-display downsampling (`--raw` to retain native 2x pixels) and fixed `--window-app` window selection to filter out Peekaboo 3.1.2's dummy `window_id: 0`, minimized/off-screen windows, and zero-area bounds while preferring `isMainWindow`.
  - Keyed `display-size.cache` by `(display_id, pixel_w, pixel_h)` to eliminate stale 27% click drift on monitor switches, skipped display-1 cache lookups for `--window-app`, added `--display <n>` `originX`/`originY` geometry reporting, checked both `scaleX` and `scaleY` for 1:1 hints, and updated the window hint to reference `peekaboo list` (`application_windows`).
- **Non-Blocking HUD & Proxy Lifecycle (`hud.py`, `peekaboo-mcp-proxy.py`, `hud-command-hook.py`, `MacControlHUD.swift`)**:
  - Moved HUD compilation/launch (`block_on_start=False`) and event emission onto a bounded async worker queue so cold-start `swiftc -O` never breaches `PreToolUse` 3s timeouts or stalls MCP `tools/call` forwarding.
  - Added `SIGTERM`/`SIGINT` cleanup, pipe-break child termination, thread-safe `_DGRAM_SOCK` locking, `FrameReader` delimiter precedence fix (`\n\n` vs `\r\n\r\n`), and `app_target` reading for `see`/`image`.
  - Fixed HUD daemon restart socket unlink races, enforced `0700`/`0600` cache/socket permissions (`umask(0o077)` around `bind`), added `sun_path` 104-byte fallback, `animationGeneration` guards against cancelled `fadeOut` races, timer cleanup on `rebuildPanels`, and cross-monitor drag effects.
- **Stop Hook Gating, Doctor & Eager MCP Tools (`stop-modifier-guard.py`, `reset-modifiers.py`, `doctor.py`, `mcp_config.json`)**:
  - Gated `stop-modifier-guard.py` by actual GUI activity (`last-gui-activity`) and `continuationActive`/`fullyIdle` to stop waking the HUD or disturbing held keys on pure coding turns; combined HID + CombinedSession flags in `reset-modifiers.py`.
  - Enabled `"eager": true` for `click`, `paste`, `hotkey`, `window`, `app`, `list`, and `scroll` in `mcp_config.json`; hardened `hud-command-hook.py` token matching; expanded `doctor.py` (`captureScriptOk`, `mcpWrappersOk`, stale socket, `feishu-remote` config readiness) and `tests/test_privacy_guard.py` / `tests/test_review_optimizations.py`.

---

## [1.1.0] - 2026-11-29

### Added / 新增
- **Live Native Swift Desktop HUD (`MacControlHUD.swift`, `hud.py`, `peekaboo-mcp-proxy.py`, `hud-command-hook.py`)**
  - Built a 3-panel native AppKit overlay (`StatusPillPanel`, `BottomToastPanel`, `FxOverlayPanel`) with true `.behindWindow` frosted glass (`maskImage` continuous squircle + curved GPU drop shadows), specular top-lit rims, native macOS SF Symbols, Apple Intelligence gradient ambient rim (zero offscreen `shadowRadius`), soft click ripples (no crosshair/coordinate box clutter), and macOS glass keycap badges.
  - Optimized for ultra-low idle/active overhead: respects `accessibilityDisplayShouldReduceMotion`, caps concurrent FX layers (`<= 12`), reuses `JSONDecoder` and socket receive buffers, and automatically `orderOut(nil)`s all panels when faded out.
  - Added transparent stdio JSON-RPC proxy (`peekaboo-mcp-proxy.py`) supporting both `Content-Length` framed and newline-delimited MCP messages, plus a silent `PreToolUse` observer hook (`hud-command-hook.py`) for desktop CLI commands.
  - Added `hud.py` management subcommands (`demo`, `status`, `enable`, `disable`, `stop`, `capture-prepare`), stale-daemon auto-restart on rebuild, and `MAC_CONTROL_HUD=0` opt-out.
- **Multi-Monitor Capture & Window Restoration**
  - Added `--display <n>` support in `capture.sh` (`screencapture -D <n>`) and automatic HUD hide (`capture_prepare`) prior to screenshots so overlays never pollute AI captures.
  - Documented `open -a "<AppName>"` before GUI interaction to reliably un-minimize Dock-minimized Electron windows (such as Obsidian), and official `/Applications/Obsidian.app/Contents/MacOS/obsidian-cli` usage in `app-cli-cheatsheet.md`.
- **Standardization, Tests & CI**
  - Added `$schema`, `license`, and `keywords` to `plugin.json` following the official Antigravity plugin specification.
  - Added bilingual documentation (`README.md`, `README_EN.md`), animated SVG visuals (`assets/hero-banner.svg`, `assets/architecture-flow.svg`), `.gitignore`, `tests/test_mac_control.py` (`unittest`), and macOS GitHub Actions CI (`.github/workflows/ci.yml`).

### Changed / 优化
- Excluded `.github/`, `tests/`, `.DS_Store`, `__pycache__/`, `*.pyc`, `dist/`, and README banner SVGs in `scripts/package.sh` for leaner shareable `.zip` releases.
- Updated `README.md` validation expectations to reflect `2 Hooks` (`mac-control-modifier-guard` and `mac-control-hud-observer`).

---

## [1.0.0] - 2026-11-25

### Added / 新增
- Initial release of **Mac Desktop Control (`mac-control`)** for Antigravity on macOS:
  - Peekaboo MCP launcher (`run-peekaboo-mcp.sh`) supporting both Apple Silicon and Intel Homebrew prefixes.
  - Retina-aware `capture.sh` returning JSON (`pixelWidth`, `pixelHeight`, `logicalWidth`, `logicalHeight`, `scaleX`, `scaleY`) to prevent 2x click coordinate drift.
  - Environment & permission doctor (`doctor.py`) checking Peekaboo, Screen Recording, Accessibility, display scaling, modifier state, and `feishu-remote` pairing readiness.
  - CoreGraphics stuck-modifier checker/resetter (`reset-modifiers.py`) and `Stop` lifecycle guard (`stop-modifier-guard.py`).
  - CLI-first + GUI-fallback workflow guide (`skills/mac-control/SKILL.md`), `rules/AGENTS.md` safety guardrails, and `package.sh`.

# Changelog / 更新日志

All notable changes to **Mac Desktop Control (`mac-control`)** are documented in this file.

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

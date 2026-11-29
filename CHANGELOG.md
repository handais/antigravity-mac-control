# Changelog / 更新日志

All notable changes to **Mac Desktop Control (`mac-control`)** are documented in this file.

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

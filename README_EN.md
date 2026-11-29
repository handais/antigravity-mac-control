<div align="center">

<img src="./assets/hero-banner.svg" alt="Mac Desktop Control Banner" width="100%" />

<br />

[![CI](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml/badge.svg)](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/handais/antigravity-mac-control)](https://github.com/handais/antigravity-mac-control/releases)
[![macOS](https://img.shields.io/badge/platform-macOS-blue)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)

**English** · [简体中文 (README.md)](./README.md) · [Changelog](./CHANGELOG.md)

</div>

Give your local **Antigravity** eyes and hands on **macOS**—combining a deterministic **CLI-first, GUI-fallback** workflow, Retina 2x coordinate-safe capture, CJK IME paste protection, a native click-through **Swift HUD overlay**, a CoreGraphics stuck-modifier auto-reset `Stop` hook, and seamless pairing with [**`feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) for mobile-to-Mac remote control.

---

## Architecture & Security Model

<div align="center">
  <img src="./assets/architecture-flow.svg" alt="Mac Desktop Control Architecture" width="100%" />
</div>

### Security & Privacy Guardrails

- **Never Bypass Security Gates**: Strict plugin rules forbid clicking, dismissing, computing, or bypassing macOS TCC permission prompts, login/QR screens, 2FA challenges, or CAPTCHAs—the agent stops and asks you instead.
- **HUD Text Redaction**: `paste`, `type`, and `set_value` events rendered in the live HUD toast display **character counts only** (e.g., `📋 粘贴文本 · 18 字符`), never plaintext contents.
- **Zero Secrets in Plugin Directory**: Runtime HUD binaries and socket/config state live under `~/.cache/antigravity-mac-control/` and `~/.config/antigravity-mac-control/`. The repository and packaged `.zip` never store credentials or machine-specific paths.
- **Modifier Key Cleanup**: `Stop` lifecycle hook (`stop-modifier-guard.py`) checks and releases stuck virtual modifier keys (`Command`, `Shift`, `Control`, `Option`) after GUI automation runs.

---

## Installation

### Prerequisites

- **macOS (Darwin)** only (relies on `/usr/sbin/screencapture`, CoreGraphics, Swift/AppKit, and Peekaboo MCP)
- **Python 3** (standard library only; no `pip` dependencies required)
- **Peekaboo CLI/MCP**: `brew install steipete/tap/peekaboo`
- **2 macOS Privacy Permissions** under **System Settings > Privacy & Security**: **Screen Recording** and **Accessibility**

### Option A — Install via Antigravity CLI (Recommended)

```bash
agy plugin install https://github.com/handais/antigravity-mac-control
```

### Option B — Manual Git Clone

```bash
mkdir -p ~/.gemini/config/plugins
git clone https://github.com/handais/antigravity-mac-control.git ~/.gemini/config/plugins/mac-control
chmod +x ~/.gemini/config/plugins/mac-control/scripts/*.sh ~/.gemini/config/plugins/mac-control/scripts/*.py
```

### Option C — Agent Quickstart

Paste this prompt into Antigravity (or another terminal-capable coding agent):

```text
Please install and verify the mac-control plugin from:
https://github.com/handais/antigravity-mac-control
Install into ~/.gemini/config/plugins/mac-control, ensure Peekaboo is installed (`brew install steipete/tap/peekaboo` if missing), run `python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json`, and validate with `agy plugin validate ~/.gemini/config/plugins/mac-control --strict --json`. If Screen Recording or Accessibility permissions are missing, run `--open-settings` and ask me to enable them manually—never attempt to bypass system permission dialogs.
```

---

## Manual Verification & HUD Controls

```bash
# 1. Run environment, permissions, Retina scale, modifier, and HUD doctor
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json

# 2. Capture a Retina-aware screenshot with scaleX coordinate hint
~/.gemini/config/plugins/mac-control/scripts/capture.sh /tmp/mac-control-test.png

# 3. Check or reset stuck modifier keys
python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --check

# 4. Control the live desktop HUD (demo / status / disable / enable / stop, or MAC_CONTROL_HUD=0)
python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py demo

# 5. Run unit tests & strict Antigravity plugin validation
python3 -m unittest discover -s ~/.gemini/config/plugins/mac-control/tests -v
agy plugin validate ~/.gemini/config/plugins/mac-control --strict --json
```

---

## Bundled Plugin Components

- **MCP Server (`mcp_config.json` -> `peekaboo`)**: Launched via `scripts/run-peekaboo-mcp.sh` and `scripts/peekaboo-mcp-proxy.py` (supports both `/opt/homebrew/bin` and `/usr/local/bin`), proxying `peekaboo mcp serve` while driving real-time HUD visual feedback.
- **Live Swift HUD (`scripts/hud/MacControlHUD.swift` + `scripts/hud.py`)**: Click-through (`ignoresMouseEvents = true`), non-focus-stealing (`.accessory`), screenshot-safe (`sharingType = .none` + pre-capture hide) overlay showing action ripples, crosshairs, drag vectors, keycaps, and redacted paste pills.
- **Skill (`skills/mac-control/SKILL.md` + `references/app-cli-cheatsheet.md`)**: Enforces CLI-first execution (e.g., official `/Applications/Obsidian.app/Contents/MacOS/obsidian-cli`, `open -a` to un-minimize Dock Electron windows), Retina `scaleX` coordinate conversion, and CJK IME-safe `click + paste`.
- **Rules (`rules/AGENTS.md`)**: Guardrails against bypassing security gates, exposing secrets, or leaving modifier keys stuck.
- **Lifecycle Hooks (`hooks.json`)**:
  - `mac-control-hud-observer` (`PreToolUse` on `run_command`): updates the HUD status pill for desktop CLI invocations without emitting stdout.
  - `mac-control-modifier-guard` (`Stop`): verifies and clears stuck modifiers and fades out the HUD at turn end.

---

## Companion Plugin: `feishu-remote`

Pair `mac-control` with [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) to control your Mac desktop directly from Feishu / Lark on your phone:

1. Send a desktop instruction from mobile Feishu (e.g., *"Reload my Obsidian plugin, click the new button, and send me a screenshot"*);
2. Local Antigravity runs native app CLIs + `mac-control` GUI actions and captures a Retina-safe PNG via `scripts/capture.sh`;
3. `feishu-remote`'s `feishu_send_file` MCP tool delivers the screenshot back to your Feishu chat.

---

## Packaging & Sharing

```bash
~/.gemini/config/plugins/mac-control/scripts/package.sh
```

Builds a clean `dist/mac-control-<version>.zip` excluding `.git`, `.github`, `tests`, `__pycache__`, `.DS_Store`, and README banner SVGs.

## Acknowledgments

Thanks to the [LINUX DO](https://linux.do) community and [`Peekaboo`](https://github.com/steipete/Peekaboo).

## License

[MIT](./LICENSE)

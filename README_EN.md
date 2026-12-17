<div align="center">

<img src="./assets/hero-banner.svg" alt="Mac Desktop Control Banner" width="100%" />

<br />

[![CI](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml/badge.svg)](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/handais/antigravity-mac-control)](https://github.com/handais/antigravity-mac-control/releases)
[![macOS](https://img.shields.io/badge/platform-macOS-blue)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)

**English** · [简体中文 (README.md)](./README.md) · [Changelog](./CHANGELOG.md)

</div>

# Antigravity Mac Control — macOS Computer Use & Desktop Automation Plugin for Google Antigravity

Give your local **Google Antigravity (`agy`)** reliable eyes and hands for **macOS Computer Use** and desktop GUI automation—combining a deterministic **CLI-first, GUI-fallback** workflow (`obsidian-cli`, `open -a`, `/browser` + Peekaboo MCP), Retina 2x coordinate-safe capture (`scaleX`), CJK IME paste protection, a native click-through **Swift HUD overlay**, a CoreGraphics stuck-modifier auto-reset `Stop` hook, and seamless pairing with [**`feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) for mobile-to-Mac remote control.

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

- **MCP Servers (`mcp_config.json` -> `native` & `peekaboo`)**:
  - **`native` (`scripts/run-native-mcp.sh` + `scripts/native/MacControlEngine.swift`)**: High-speed, non-disruptive Swift MCP engine exposing `windows` (<10ms `CGWindowList`), `capture` (in-memory `ScreenCaptureKit` JPEG/PNG inline response in 1 turn, even for occluded background windows), `ax_tree` / `ax_action` (zero-focus `AXUIElement` interaction), `bg_input` (`CGEvent.postToPid` + chunked Unicode typing), and `batch` (multi-step execution + after-capture in 1 round-trip).
  - **`peekaboo` (`scripts/run-peekaboo-mcp.sh` + `scripts/peekaboo-mcp-proxy.py`)**: Transparent `peekaboo mcp serve` proxy with polite user-yield (`CGEventSourceSecondsSinceLastEventType`), cached modifier cleanup, and live HUD feedback.
- **Live Swift HUD (`scripts/hud/MacControlHUD.swift` + `scripts/hud.py`)**: Click-through (`ignoresMouseEvents = true`), non-focus-stealing (`.accessory`), screenshot-safe (`sharingType = .none`) overlay supporting both `full` mode and pill-only `quiet` mode (`hud.py quiet`).
- **Skill (`skills/mac-control/SKILL.md` + `references/app-cli-cheatsheet.md`)**: Enforces CLI-first execution (e.g., official `/Applications/Obsidian.app/Contents/MacOS/obsidian-cli`, `open -a` to un-minimize Dock Electron windows), Retina `scaleX` coordinate conversion, and CJK IME-safe `click + paste`.
- **Rules (`rules/AGENTS.md`)**: Guardrails against bypassing security gates, exposing secrets, or leaving modifier keys stuck.
- **Lifecycle Hooks (`hooks.json`)**:
  - `mac-control-hud-observer` (`PreToolUse` on `run_command` via `scripts/hud-command-hook.sh`): shell pre-filter short-circuits non-desktop commands in ~1-2ms with zero Python startup and zero stdout.
  - `mac-control-modifier-guard` (`Stop`): fast-paths when no GUI activity marker exists, otherwise clears stuck modifiers and fades out the HUD.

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

---

## Comparison: Why `antigravity-mac-control`?

| Dimension | Vision-Only GUI Agents | AppleScript / Shortcuts | **`antigravity-mac-control`** |
|---|---|---|---|
| **Execution Reliability** | Screenshots every step, slow and brittle | Limited to scriptable apps | **CLI-first + `/browser` + Peekaboo MCP fallback** |
| **Retina 2x Accuracy** | Mixes physical pixels and logical points | No visual coordinate loop | `capture.sh` outputs **`pixelWidth` / `logicalWidth` / `scaleX`** |
| **CJK IME Input Safety** | `type` corrupts code & URLs under Chinese/Japanese IME | Focus-sensitive | Enforces atomic **`click + paste`** & restores clipboard |
| **Visual Feedback & Privacy** | No overlay or popups steal focus / pollute screenshots | None | **Native Swift HUD** (`ignoresMouseEvents`, `.none` capture privacy, redacted length-only paste pills) |
| **Post-Run Safety** | Virtual `⌘`/`⇧` keys can stay stuck down | No system-gate guardrails | **`Stop` hook resets stuck modifiers** & forbids bypassing TCC / 2FA / CAPTCHAs |

---

## FAQ

### Why do macOS Computer Use agents often misclick on Retina displays?

On Retina Macs, `screencapture` natively produces images in physical pixels (e.g., `2880×1800`) whereas Accessibility click events expect logical points (e.g., `1440×900`). By default, `scripts/capture.sh` downsamples primary full-screen captures to logical 1x (`scaleX == 1.0`, ~75% fewer pixels for direct 1:1 `peekaboo click` coordinates); pass `--raw` when full native Retina pixels are needed, or `--display <n>` for secondary-display `originX`/`originY` and `scaleX`/`scaleY` hints.

### Why does typing fail when a Chinese / Japanese / Korean (CJK) IME is active?

Simulated keystrokes via `type` get intercepted by active CJK IME pre-edit buffers, garbling code or URLs. `mac-control` avoids key-by-key typing and uses **atomic `click + paste`** while preserving clipboard state.

### How does `mac-control` prevent stuck Command / Shift keys after GUI automation?

The `Stop` lifecycle hook runs `scripts/reset-modifiers.py` via CoreGraphics at the end of each turn to verify and release stuck `Command`, `Shift`, `Control`, and `Option` keys automatically.

### How can I control my Mac desktop from Feishu or Lark on my phone?

Pair `mac-control` with [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote). Send a desktop instruction from mobile Feishu, let Antigravity drive the Mac app via `mac-control`, and receive the captured Retina screenshot directly in Feishu via `feishu_send_file`.

---

## Acknowledgments

Thanks to the [LINUX DO](https://linux.do) community and [`Peekaboo`](https://github.com/steipete/Peekaboo).

## License

[MIT](./LICENSE)

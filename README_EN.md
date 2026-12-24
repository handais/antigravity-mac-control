<div align="center">

<img src="./assets/hero-banner.svg" alt="Mac Desktop Control Banner" width="100%" />

<br />

[![CI](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml/badge.svg)](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/handais/antigravity-mac-control)](https://github.com/handais/antigravity-mac-control/releases)
[![macOS](https://img.shields.io/badge/platform-macOS-blue)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)

**English** · [简体中文 (README.md)](./README.md) · [Changelog](./CHANGELOG.md)

</div>

# Antigravity Mac Control — Background macOS Computer Use & Desktop Automation MCP Plugin

**`antigravity-mac-control` v2.2** gives **Google Antigravity (`agy`)**, **Claude Code**, **Cursor**, and **Codex** an **ultra-lightweight (~335 KB Swift), non-disruptive macOS Computer Use** layer. Its native Swift background MCP engine delivers **4.6ms warm `SCStream` + `VideoToolbox` capture**, **Set-of-Mark (`som: true`) numbered AX overlays**, `region` cropping & `skip_if_unchanged` zero-token checks, **8.8ms batch-IPC `AXUIElement` trees**, `CGEvent.postToPid` background input (CJK IME safe), `batch + wait_for_change` with **instant physical mouse takeover**, **4 execution safety modes** (`guide` / `dry_run` / `background` / `drive`), an **un-bypassable local physical Confirm Gate**, a **Double-Esc kill switch + modifier release**, and `--print-config`—pairing natively with [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) for mobile-to-Mac remote control.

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
- **Skill (`skills/mac-control/SKILL.md` + `references/app-cli-cheatsheet.md` + `references/model-routing.md`)**: Enforces CLI-first execution, multi-model routing (`Orchestrator` / `Neon` / `Hydrogen` / Gemini Live API), Retina `scaleX` coordinate conversion, and CJK IME-safe input.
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

## v1.1 → v2.0 → v2.1 Measured Latency Benchmarks (Apple Silicon macOS)

| Operation | v1.1 | v2.0 | **v2.1** | Speedup / Savings |
|---|---|---|---|---|
| **Warm `SCStream` capture** | `413.1 ms` PNG + `read_file` | `93.9 ms` / `323 KB` | **`4–10 ms` engine (`~4.6 ms` buffered RPC)** | **~10–20x faster** vs v2.0 |
| **Compact capture (`max_width=1280`)** | `1,443 KB` PNG | `323.4 KB` | **`13 ms` engine / `161.4 KB`** | **50% smaller** vs v2.0 |
| **Static check (`skip_if_unchanged`)** | Full resend | Full resend | **`~3.6 ms` RPC / `0 B`** | **100% vision tokens saved** |
| **AX tree lookup** | Full screenshot | `59.6 ms` | **`5–60 ms`** (varies by app and node count; Finder, 80 nodes: `35–60 ms`) | **Batch Mach IPC, no screenshot** |
| **Window enumeration** | `156.0 ms` | `15.1 ms` | **`<15 ms`** (`native:windows`) | **10.3x faster** vs v1.1 |
| **`PreToolUse` / `Stop` hooks** | `16.9 ms` / `37.2 ms` | `5.2 ms` / `17.5 ms` | **`5.2 ms` / `17.5 ms`** | **3.2x / 2.1x faster** vs v1.1 |

### Recommended Multi-Model Routing (Antigravity / Gemini 4)

See [`skills/mac-control/references/model-routing.md`](./skills/mac-control/references/model-routing.md):
- **General Desktop Tasks**: Antigravity **`Orchestrator`** (`Gemini 4 Neon` planner + `Gemini 4 Hydrogen` fast executor).
- **Mechanical Control Loops (0 Vision Tokens)**: `Gemini 4 Hydrogen (Low)` / `flash` subagents + `ax_tree` + `batch(wait_for_change)`.
- **Complex Visual Grounding**: `capture(max_width=1280, skip_if_unchanged=true)` first → zoom only target `region` at `scale=2.0` if needed.
- **Voice + Live Screen Co-Driving**: Connect **Gemini Live API** (`BidiGenerateContent` + Async Function Calling) to `scripts/run-native-mcp.sh` for warm `SCStream` + `annotate` + Double-Esc kill switch.

### Using `mac-control_native` in Other MCP Clients (Claude Code, Cursor, Codex)

Print a ready-to-paste `mcpServers` JSON config in one command:

```bash
~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --print-config
# Or export both native + peekaboo:
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --print-config
```

---

## Comparison: Why `antigravity-mac-control` v2.1?

| Dimension | Foreground Vision Agents | Browser-Only Automation (`/browser`) | **`antigravity-mac-control` v2.1** |
|---|---|---|---|
| **Background Non-Interference** | Hijacks cursor, focus & active Space | Web tabs only | **`AXUIElement` + `CGEvent.postToPid`**, plus **polite user-yield** on fallback |
| **End-to-End Speed** | Separate screenshot + `read_file` every step | No native macOS UI | **`batch` + inline `ScreenCaptureKit` JPEG** in 1 MCP turn (~94ms capture) |
| **Native App Support** | Brittle across Retina 2x & CJK IME | Cannot touch Obsidian, Finder, Xcode, etc. | **CLI-first + `AX` + `ScreenCaptureKit` + `Peekaboo`** |
| **Client Portability** | Coupled to one proprietary app | Coupled to one IDE/App | **Standard stdio MCP** (Antigravity, `agy` CLI, Claude Code, Cursor) |
| **Safety & Privacy** | Can leave `⌘`/`⇧` stuck; leaks pasted text | No OS modifier guard | **`AXSecureTextField` & HUD length-only redaction** + `Stop` modifier reset |

---

## FAQ

### How does `antigravity-mac-control` v2.1 operate macOS apps in the background without hijacking my mouse or focus?

v2.1 uses a 4-tier routing strategy: **① Native CLI / `/browser`** → **② `AXUIElement` (`ax_tree` + `ax_action`)** to press buttons or set values without moving the cursor or touching the clipboard → **③ `SCStream` + `CGEvent.postToPid` (`bg_input`)** to capture even occluded background windows and deliver clicks, scrolls, hotkeys, and chunked Unicode text straight to the target PID without raising windows or stealing focus (plus `annotate`, destructive-button guards, and Double-Esc abort) → **④ `Peekaboo` foreground fallback** guarded by `CGEventSourceSecondsSinceLastEventType` polite user-yield and optional `hud.py quiet` pill-only mode.

### How is `antigravity-mac-control` different from Google Antigravity's built-in `/browser` or upstream Peekaboo?

`/browser` only automates web pages, whereas `mac-control` automates native macOS apps (`Obsidian`, `Finder`, `Xcode`, Electron clients, etc.). Compared to calling raw upstream `Peekaboo`, `mac-control` v2.1 adds a **native Swift background engine** (`SCStream`, `AXUIElement`, `postToPid`, `batch`, `annotate`), **1x Retina/JPEG auto-resampling**, **CJK IME protection**, **polite user-yield**, a **Double-Esc kill switch**, a **privacy-redacted Swift HUD**, and **`Stop` hook modifier cleanup**—all usable from `agy` CLI, Claude Code, Cursor, or remotely via `antigravity-feishu-remote`.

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

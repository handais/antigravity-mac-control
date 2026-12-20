# Multi-Model Routing & Composition Guide (`mac-control` v2.2.0)

Pairing the right model tier with the right `mac-control` tool path cuts end-to-end latency by 3–10x while saving 60–90% vision tokens and keeping accuracy high on small controls.

---

## 1. Recommended Model + Tool Combinations (Google Antigravity)

| Workload | Recommended Model / Mode | Primary `mac-control` Tools | Why This Combination Wins |
|---|---|---|---|
| **Daily General Desktop Tasks (Default)** | **Antigravity `Orchestrator`** (`Gemini 4 Neon Medium/High` planner + **`Gemini Helium Low/Medium`** executor) | Tier 1 CLI / `/browser` + `windows` + `ax_tree` + `batch(wait_for_change)` + `capture(max_width=1280)` | `Neon` plans the full workflow once (favoring CLI/AX over vision); `Helium` (direct successor to `Hydrogen`) executes fast tool loops with lower latency and cost per click. |
| **Repetitive / Form / UI Control Loops (0 Vision Tokens)** | **`Gemini Helium (Low / Medium)`** (`gemini-helium`) or `invoke_subagent(..., Model="flash" / "flash_lite")` | `windows` → `ax_tree(query=...)` → `batch([ax_action / bg_input / wait_for_change])` | Deterministic Accessibility refs (`e1`, `e2`) require **zero screenshots**, zero cursor movement, and sub-30ms local Swift execution — ideal for `Gemini Helium`. |
| **Canvas / WebGL / Electron / Tiny Buttons** | **`Gemini 4 Neon (Medium)`** or **`Claude Sonnet 5.5`** | Stage 1: `capture(max_width=1280, skip_if_unchanged=true)`<br>Stage 2: `capture(region={...}, scale=2.0)` → `batch` | Coarse full-frame inspection first (~1280px wide); only zoom into the exact target region at 2x Retina when reading dense/tiny labels. |
| **Human-AI Co-Driving & Risky Operations** | Any planner + user watching live HUD | `annotate` (`box`/`circle`/`pulse`) + `ax_action` destructive guard (`needsConfirmation`) + **Double-Esc abort** | Highlight ambiguous controls without clicking; destructive keywords auto-pause + pulse-highlight; user can double-tap `Esc` anytime to abort. |
| **Realtime Voice + Continuous Screen DIY ("Google Skydive" Style)** | **Gemini Live API** (`BidiGenerateContent` WebSocket + Async Function Calling) | `scripts/run-native-mcp.sh` (warm `SCStream` 10fps buffer + `annotate` + `capture(max_width=1280, skip_if_unchanged=true)`) | Streams compact frames only when visual `dHash` changes (`changed == true`) while user talks naturally; Async Function Calling avoids blocking audio/video playback. |

---

## 2. Token & Latency Optimization Playbook

1. **Zero-Screenshot First (`ax_tree` Batch IPC + `bg_input`)**:
   - Always check `ax_tree` before calling `capture` on native AppKit/macOS apps (Finder, System Settings, Xcode, Slack/Obsidian chrome).
   - If the exact ref is known (`e3`), chain `ax_action` + `wait_for_change` + follow-up step in a single `batch` call.

2. **Two-Stage Vision Zoom (`max_width` → `region`)**:
   - First look: `capture(max_width=1280, quality=0.72, skip_if_unchanged=true)`.
   - Never capture 5K/6K Retina full-screen PNGs into the LLM context window by default.
   - Only if tiny icons/text inside e.g. a modal or sidebar are blurry, issue a second localized capture:
     `capture(region={"x": 400, "y": 220, "width": 520, "height": 340}, scale=2.0)`.
   - Remember: when `region` is used, add `regionOrigin.x` / `regionOrigin.y` to your local normalized coordinate, or capture a window/screen without `region` if you want direct screen coords (`coords / scaleX`).

3. **Eliminate Blind `sleep` & Redundant Vision Turns**:
   - Inside `batch`, replace fixed `sleep(800)` with `wait_for_change(poll_ms=40, settle_ms=150, timeout_ms=2500)`. It returns as soon as the UI changes and stops repainting — faster AND avoids half-rendered captures.
   - Use `capture(skip_if_unchanged=true)` during polling/verification loops: when `dHash` Hamming distance `<= 2`, no image bytes are returned (`skippedImage: true`), cutting vision tokens by 100% on static frames.

4. **Parallelism & Safety**:
   - Keep foreground GUI operations strictly serialized, or use `mac-control_native` (`ax_action` / `bg_input` targeting specific `pid`s) for silent background tasks while the user stays active in another app.
   - Destructive AX actions (`永久删除`, `清空废纸篓`, `确认支付`, `delete permanently`, `empty trash`, etc.) automatically trigger an `annotate` highlight and return `needsConfirmation: true` unless `confirmed: true` is passed after explicit user approval.
   - If the user double-taps `Esc`, `MacControlHUD` writes `~/.cache/antigravity-mac-control/abort.flag` (15s TTL), immediately blocking mutating `native` and `peekaboo` calls until `status(clear_abort=true)` is called or TTL expires.

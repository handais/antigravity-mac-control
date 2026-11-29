# App CLI-First Cheatsheet (macOS)

Prefer native application CLIs and Antigravity tools before GUI clicks or screenshots.

---

## Obsidian (Official Built-in CLI)

> **Important**: `/opt/homebrew/bin/obsidian-cli` is an outdated third-party Homebrew wrapper. Always invoke the official CLI bundled inside Obsidian (`1.15.0+`):
> ```bash
> OBS="/Applications/Obsidian.app/Contents/MacOS/obsidian-cli"
> ```

Common commands:
- **Inspect vault & active note**:
  ```bash
  "$OBS" version
  "$OBS" vault
  "$OBS" file
  ```
- **Inspect, reload & execute plugins**:
  ```bash
  "$OBS" plugin id=<plugin-id>
  "$OBS" plugin:reload id=<plugin-id>
  "$OBS" commands filter=<prefix>
  "$OBS" command id=<command-id>
  ```
- **Attach debugger, inspect DOM, JS & console errors**:
  ```bash
  "$OBS" dev:debug on
  "$OBS" dev:errors clear && "$OBS" dev:console clear
  "$OBS" dev:dom selector=".modal" total
  "$OBS" eval code="document.querySelectorAll('.modal').length"
  "$OBS" dev:errors
  "$OBS" dev:console level=error limit=20
  "$OBS" dev:startup
  "$OBS" dev:debug off   # Always detach when finished
  ```

---

## Window Restoration & App Launch

- **Un-minimize and foreground an app** (reliable even for Dock-minimized Electron windows where `peekaboo window focus` / `app focus` leave the window minimized):
  ```bash
  open -a "Obsidian"
  ```
- **Open a URL or file in a specific app**:
  ```bash
  open -a "Google Chrome" "https://example.com"
  ```
- **Inspect frontmost application**:
  ```bash
  lsappinfo front
  ```

---

## Web Pages & Consoles

- Use Antigravity's built-in `/browser` tool when available instead of driving Google Chrome via GUI pixels or `osascript` (which often hits macOS TCC blocks or `-1712` AppleEvent timeouts).

---

## System Settings Privacy Deep Links

Use when `doctor.py` reports missing TCC permissions (prompt the user to toggle manually — never click system permission dialogs):
- **Screen Recording**: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"`
- **Accessibility**: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"`

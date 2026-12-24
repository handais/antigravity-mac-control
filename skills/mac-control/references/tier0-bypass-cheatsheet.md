# Tier-0 GUI Bypass Cheatsheet (Zero LLM GUI Turns)

The fastest GUI turn is **zero GUI turns**. Before opening a window or running OCR/AX loops, check whether a single shell command can accomplish the entire task deterministically in milliseconds.

## 1. Web Apps & Browser Tasks
- Prefer Antigravity's built-in `/browser` tool or Chrome DevTools / Playwright CLI instead of clicking browser pixels.
- Open a URL directly in the default browser: `open "https://example.com"` (or `open -a "Google Chrome" "https://example.com"`).

## 2. macOS Native Apps via AppleScript / JXA (`osascript`)
Use `osascript -e '...'` (AppleScript) or `osascript -l JavaScript -e '...'` (JXA) to read/write state directly without touching the mouse:

- **Notes**:
  ```bash
  osascript -e 'tell application "Notes" to make new note at folder "Notes" with properties {name:"Title", body:"Content"}'
  ```
- **Reminders**:
  ```bash
  osascript -e 'tell application "Reminders" to make new reminder with properties {name:"Follow up", body:"Details"}'
  ```
- **Finder** (selected paths / reveal file):
  ```bash
  osascript -e 'tell application "Finder" to get POSIX path of (selection as alias list)'
  open -R /path/to/file
  ```
- **Safari active tab URL & title** (for Google Chrome, prefer Antigravity's built-in `/browser` tool since `osascript` to Chrome often hits macOS TCC blocks or `-1712` AppleEvent timeouts):
  ```bash
  osascript -e 'tell application "Safari" to get {URL, name} of current tab of front window'
  ```
- **System volume / appearance / clipboard**:
  ```bash
  osascript -e 'set volume output muted true'
  pbcopy < /path/to/file.txt && pbpaste
  ```

## 3. macOS System Settings Deep Links (URL Schemes)
Jump straight to the exact pane instead of navigating System Settings menus (saves 3–5 GUI turns):
- Privacy & Security: `open "x-apple.systempreferences:com.apple.preference.security?Privacy"`
- Screen Recording: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"`
- Accessibility: `open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"`
- Wi-Fi / Network: `open "x-apple.systempreferences:com.apple.Network-Settings.extension"`
- Displays: `open "x-apple.systempreferences:com.apple.Displays-Settings.extension"`
- Notifications: `open "x-apple.systempreferences:com.apple.Notifications-Settings.extension"`

## 4. macOS Shortcuts CLI (`shortcuts`)
Run existing user-defined Apple Shortcuts in 1 shell command:
```bash
shortcuts list
shortcuts run "Shortcut Name" -i /path/to/input.txt
```

## 5. App Preferences & Native CLIs
- Inspect/toggle macOS app defaults: `defaults read <bundle-id>`, `defaults write <bundle-id> <key> -bool true`
- Obsidian: `/Applications/Obsidian.app/Contents/MacOS/obsidian-cli` (never legacy Homebrew `obsidian-cli`)
- Remote desktop / VNC / X11 Linux sessions: whenever the goal is running commands, editing files, or reading logs on a remote host, use `ssh <host> ...` directly — reserve GUI control exclusively for pure graphical tools (visual editors, canvas apps, etc.).

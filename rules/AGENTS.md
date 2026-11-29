# Mac Control Plugin Rules

- **CLI-First, GUI-Fallback**: Always check if a native app CLI (e.g., official `obsidian-cli`, `open -a`, `defaults`) or Antigravity's built-in `/browser` can perform the operation deterministically before resorting to GUI clicks. Combine CLI for state/log inspection with screenshots for visual verification.
- **Never Bypass Security Gates**: Never click, dismiss, compute, or bypass macOS TCC system permission dialogs, login/QR code prompts, 2FA challenges, or CAPTCHAs. Stop immediately and ask the user to complete them.
- **Never Expose Secrets**: Never type, paste, capture in screenshots, or log passwords, API keys, OAuth tokens, or personal credentials (`appSecret`, tokens, private keys).
- **Keep Modifier Keys Clean**: Release any stuck modifier keys (`Command`, `Shift`, `Control`, `Option`) after GUI automation (backed up automatically by the plugin's `Stop` hook).
- **Keep the Plugin Directory Clean**: Never write personal credentials, tokens, user paths, or machine-specific state inside the `mac-control` plugin directory.

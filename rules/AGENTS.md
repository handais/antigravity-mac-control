# Mac Control Plugin Rules

- **CLI & Non-Disruptive Background Routing First**: Prefer native app CLIs (e.g., official `obsidian-cli`, `open -a`, `defaults`) or Antigravity's `/browser` first; when GUI interaction is needed, prefer `mac-control_native` (`windows`, `ax_tree`, `ax_action`, `bg_input`, `batch`, `capture`) so the user's cursor, focus, and clipboard are left undisturbed, reserving foreground `mac-control_peekaboo` for fallback only.
- **Never Bypass Security Gates**: Never click, dismiss, compute, or bypass macOS TCC system permission dialogs, login/QR code prompts, 2FA challenges, or CAPTCHAs. Stop immediately and ask the user to complete them.
- **Never Expose Secrets**: Never type, paste, capture in screenshots, or log passwords, API keys, OAuth tokens, or personal credentials (`appSecret`, tokens, private keys).
- **Keep Modifier Keys Clean**: Release any stuck modifier keys (`Command`, `Shift`, `Control`, `Option`) after GUI automation (backed up automatically by the plugin's `Stop` hook).
- **Keep the Plugin Directory Clean**: Never write personal credentials, tokens, user paths, or machine-specific state inside the `mac-control` plugin directory.

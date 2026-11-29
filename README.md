<div align="center">

<img src="./assets/hero-banner.svg" alt="Mac Desktop Control Banner" width="100%" />

<br />

[![CI](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml/badge.svg)](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/handais/antigravity-mac-control)](https://github.com/handais/antigravity-mac-control/releases)
[![macOS](https://img.shields.io/badge/platform-macOS-blue)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)

**简体中文** · [English Documentation](./README_EN.md) · [更新日志](./CHANGELOG.md)

[✨ 核心亮点](#-核心亮点feature-bento-grid) · [🏗️ 架构与安全](#-架构与安全边界) · [🤖 AI 一键部署](#-交给-ai-一键自动部署agent-quickstart) · [🔧 运维与验证](#-手动快速验证与-hud-控制) · [🔗 联动飞书远程](#-黄金搭档搭配-feishu-remote-远程控桌面) · [📦 分享打包](#-打包分享给朋友)

</div>

> **CLI 优先 · Retina 自适应 · 原生透明 HUD · 零泄密安全边界**  
> 为本机 **Antigravity** 装上「眼和手」，安全操控 macOS 桌面应用；单独使用即可自动化操作与验证 Mac 软件，搭配 [**`feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) 更可直接升级为 **手机飞书远程控 Mac 桌面**。  
> 插件目录零凭证、零个人路径；HUD 粘贴提示严格脱敏，仅展示字符数。

---

## ✨ 核心亮点（Feature Bento Grid）

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>⚡ CLI 优先 + GUI 兜底决策树</h3>
      能用原生 CLI（如 Obsidian 官方 CLI、<code>open -a</code>、<code>defaults</code>）或内置 <code>/browser</code> 完成的状态变更与日志读取，绝不盲点界面；把 Peekaboo GUI 与截图留给无 CLI 操作和像素级验收。
    </td>
    <td width="50%" valign="top">
      <h3>📐 Retina 2x 截屏与坐标自动换算</h3>
      封装 <code>capture.sh</code>（直调 <code>/usr/sbin/screencapture -x</code>），自动返回 <code>pixelWidth</code>、<code>logicalWidth</code> 与 <code>scaleX</code>，避免 <code>peekaboo see</code> 超时与 2x 屏点击偏移。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🈯 中文输入法防乱码（IME Safe）</h3>
      明确规避在中文/日文/韩文输入法激活时用 <code>type</code> 逐字敲代码或 URL，改用 <code>click + paste</code> 原子写入并恢复原剪贴板，彻底告别输入法吞字与错字。
    </td>
    <td width="50%" valign="top">
      <h3>✨ 原生 Swift 无焦点透明 HUD</h3>
      内置 <code>MacControlHUD.swift</code>：发光屏幕边框、顶部状态胶囊、点击波纹准星、拖拽箭头、按键气泡与截屏闪光；鼠标穿透、不抢焦点、截屏前瞬时隐身，且粘贴内容严格脱敏只显示字符数。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🛡️ 修饰键防卡死 &amp; TCC 安全护栏</h3>
      <code>Stop</code> Hook 在每次任务收尾自动检测并复位卡住的 <code>⌘ / ⇧ / ⌃ / ⌥</code> 修饰键；内置规则严禁 AI 点击或绕过系统权限弹窗、登录扫码、2FA 或验证码。
    </td>
    <td width="50%" valign="top">
      <h3>📱 联动 <code>feishu-remote</code> 远程控电脑</h3>
      在手机飞书下达「操作电脑 / 截图发我」指令后，本机 Antigravity 通过 <code>mac-control</code> 完成交互与截屏，再用 <code>feishu_send_file</code> 将高清桌面截图直接回传手机。
    </td>
  </tr>
</table>

---

## 🏗️ 架构与安全边界

<div align="center">
  <img src="./assets/architecture-flow.svg" alt="Mac Desktop Control Architecture and Security Guardrails" width="100%" />
</div>

> [!NOTE]
> **平台支持范围**
> - 本插件仅支持 **macOS（Darwin）**，依赖 macOS 原生 `screencapture`、CoreGraphics、Swift/AppKit HUD 与 Peekaboo MCP；Windows / Linux 暂不适用。
> - 仅需在 **系统设置 → 隐私与安全性** 手动开启 2 项授权：**屏幕录制（Screen Recording）** 与 **辅助功能（Accessibility）**。遇到权限弹窗、登录/扫码、2FA 或验证码时，AI 会停下来交给你亲自处理，绝不尝试自动点击或绕过。

---

## 🤖 交给 AI 一键自动部署（Agent Quickstart）

如果你正在使用 **Antigravity**（或其它具备终端能力的 AI 助手），不需要手动排查路径与依赖，直接把下面这段话发给它即可完成安装与体检：

```text
请帮我安装并体检 Antigravity 的 mac-control 桌面操控插件：
https://github.com/handais/antigravity-mac-control
安装到 ~/.gemini/config/plugins/mac-control，检查是否已安装 Homebrew 与 Peekaboo（没有则执行 brew install steipete/tap/peekaboo），然后运行 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json 检查环境与权限。
如果缺少「屏幕录制」或「辅助功能」权限，运行 --open-settings 打开系统设置页面并提醒我手动勾选，绝对不要尝试绕过系统权限弹窗。
```

### 给 AI 助手的部署 SOP

> [!IMPORTANT]
> 请严格按顺序执行并校验每一步输出；遇到缺失的 macOS TCC 权限时立即停下来提示用户手动开启。

1. **安装插件目录**（支持 Antigravity CLI 或 Git 克隆）：
   ```bash
   # 方式 A：通过 Antigravity CLI 安装（推荐）
   agy plugin install https://github.com/handais/antigravity-mac-control

   # 方式 B：手动克隆到全局插件目录
   mkdir -p ~/.gemini/config/plugins
   git clone https://github.com/handais/antigravity-mac-control.git ~/.gemini/config/plugins/mac-control
   chmod +x ~/.gemini/config/plugins/mac-control/scripts/*.sh ~/.gemini/config/plugins/mac-control/scripts/*.py
   ```
2. **安装 Peekaboo CLI / MCP**：
   检查 `which peekaboo || ls /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo`；若未安装且本机有 Homebrew，执行：
   ```bash
   brew install steipete/tap/peekaboo
   ```
3. **运行环境体检**：
   ```bash
   python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --json
   ```
   - 若返回 `"ok": false` 且缺少 `Screen Recording` 或 `Accessibility`，运行 `python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --open-settings`，停下来请用户手动在 **系统设置 → 隐私与安全性** 中勾选授权，然后重跑 `doctor.py --json` 确认 `"ok": true`。
4. **校验插件结构**（如本机有 `agy` CLI）：
   ```bash
   agy plugin validate ~/.gemini/config/plugins/mac-control --strict --json
   ```
   - 期望 `"findings": []` 且加载 `1` Skill / `1` Rule / `1` MCP / `2` Hooks。
5. **全局 MCP 去重提醒**：
   若 `~/.gemini/config/mcp_config.json` 中以前手动配过全局 `peekaboo`，`doctor.py` 会提示 `"duplicateGlobalPeekabooMcp": true`，可按需删掉全局配置里的重复项，统一由本插件托管。

---

## ✨ 插件组件一览

| 组件 | 路径 | 作用 |
|---|---|---|
| **插件清单** | [`plugin.json`](./plugin.json) | 声明插件元数据（含官方 `$schema`、`license`、`keywords`、`logo` 与 3 条引导提示词） |
| **MCP 服务** | [`mcp_config.json`](./mcp_config.json) + `scripts/run-peekaboo-mcp.sh` + `scripts/peekaboo-mcp-proxy.py` | 自动兼容 Apple Silicon（`/opt/homebrew/bin`）与 Intel（`/usr/local/bin`），透明代理 `peekaboo mcp serve` 并实时驱动桌面 HUD |
| **桌面可视化 HUD** | `scripts/hud/MacControlHUD.swift` + `scripts/hud.py` | 原生无焦点透明覆盖层：微光边框、状态胶囊、点击波纹/准星、拖拽箭头、按键/脱敏粘贴气泡与截屏闪光；自动编译缓存到 `~/.cache/antigravity-mac-control/` |
| **自动化 Skill** | [`skills/mac-control/SKILL.md`](./skills/mac-control/SKILL.md) + [`references/app-cli-cheatsheet.md`](./skills/mac-control/references/app-cli-cheatsheet.md) | **CLI 优先 + GUI 兜底**、Retina 坐标换算、中文输入法防乱码（`click + paste`）、`open -a` 唤醒最小化窗口与安全规范 |
| **安全规则** | [`rules/AGENTS.md`](./rules/AGENTS.md) | 禁止绕过 TCC/登录/2FA/验证码、禁止暴露密钥、操作后保持修饰键干净 |
| **生命周期 Hooks** | [`hooks.json`](./hooks.json) + `scripts/hud-command-hook.py` + `scripts/stop-modifier-guard.py` | `PreToolUse` 仅在执行桌面指令时更新 HUD 状态；`Stop` 自动检查并复位卡住的修饰键，同时通知 HUD 收尾淡出 |
| **实用工具与测试** | `scripts/doctor.py` / `capture.sh` / `reset-modifiers.py` / `package.sh` / `tests/test_mac_control.py` | 环境体检、Retina 缩放计算、修饰键复位、干净打包 `.zip` 与自动化单元测试 |

---

## 🔧 手动快速验证与 HUD 控制

```bash
# 1. 一键体检（macOS 版本、Peekaboo、两项隐私权限、屏幕缩放比、修饰键、feishu-remote 联动状态）
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py

# 2. 测试 Retina 自适应截图（会输出 pixelWidth / logicalWidth 和 scaleX 换算提示）
~/.gemini/config/plugins/mac-control/scripts/capture.sh /tmp/mac-control-test.png

# 3. 检查 / 复位修饰键
python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --check

# 4. 控制桌面可视化 HUD（支持 demo / status / disable / enable / stop，或设置 MAC_CONTROL_HUD=0）
python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py demo

# 5. 运行本地单元测试
python3 -m unittest discover -s ~/.gemini/config/plugins/mac-control/tests -v
```

> 🔒 **隐私脱敏与防遮挡**：`paste` / `type` / `set_value` 在 HUD 气泡中**仅显示字符数**（如 `📋 粘贴文本 · 18 字符`），绝不展示明文；所有悬浮层均启用鼠标穿透（`ignoresMouseEvents`）与截屏屏蔽（`sharingType = .none` + 截屏前瞬时隐身），不会污染 AI 截图。

---

## 🔗 黄金搭档：搭配 `feishu-remote` 远程控桌面

推荐与同作者的飞书远程控制插件 [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) 配合使用：

1. 在手机飞书给机器人发送桌面任务（例如「帮我打开 Obsidian 重载插件测一下效果，截张图发我」）；
2. 本机 Antigravity 通过 `feishu-remote` 长连接接到指令后，自动按 `mac-control` 的 CLI 优先策略完成交互，并用 `capture.sh` 抓取 Retina 截图；
3. 再调用 `feishu-remote` 自带的 `feishu_send_file` MCP 工具，把桌面画面直接回传到手机飞书。

---

## 📦 打包分享给朋友

直接运行内置打包脚本（会自动排除 `.git`、`.github`、`tests`、`__pycache__`、`.DS_Store` 和展示大图，只保留轻量化插件运行文件）：

```bash
~/.gemini/config/plugins/mac-control/scripts/package.sh
```

默认输出到 `dist/mac-control-<version>.zip`（已在 `.gitignore` 中忽略，适合直接上传到 GitHub Releases）。

---

## 致谢

感谢 [LINUX DO](https://linux.do) 社区的支持与交流；底层桌面控制能力基于 [`Peekaboo`](https://github.com/steipete/Peekaboo) MCP 构建。

## License

[MIT](./LICENSE)

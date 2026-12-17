<div align="center">

<img src="./assets/hero-banner.svg" alt="Mac Desktop Control Banner" width="100%" />

<br />

[![CI](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml/badge.svg)](https://github.com/handais/antigravity-mac-control/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/handais/antigravity-mac-control)](https://github.com/handais/antigravity-mac-control/releases)
[![macOS](https://img.shields.io/badge/platform-macOS-blue)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)

**简体中文** · [English Documentation](./README_EN.md) · [更新日志](./CHANGELOG.md)

</div>

# Antigravity Mac Control — Google Antigravity（反重力）macOS 桌面操控与 Computer Use 插件

<div align="center">

[✨ 核心亮点](#-核心亮点feature-bento-grid) · [⚖️ 方案对比](#-方案对比为什么用-mac-control) · [🏗️ 架构与安全](#-架构与安全边界) · [🤖 AI 一键部署](#-交给-ai-一键自动部署agent-quickstart) · [❓ 常见问题](#-常见问题faq) · [🔗 联动飞书远程](#-黄金搭档搭配-feishu-remote-远程控桌面) · [📦 分享打包](#-打包分享给朋友)

</div>

> **CLI 优先 · Retina 自适应 · 原生透明 HUD · 零泄密安全边界**  
> **`antigravity-mac-control`** 是面向 **Google Antigravity（反重力、`agy`）** 的开源 **macOS Computer Use / GUI Agent** 桌面操控插件，集成了 **Peekaboo MCP**、CLI 优先决策流、Retina 2x 截屏坐标换算、中文输入法防乱码（`click + paste`）、原生无焦点 **Swift 透明 HUD** 与修饰键防卡死 Hook；搭配 [**`feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) 可直接实现 **手机飞书远程控 Mac 桌面**。  
> **TL;DR (English)**: *`antigravity-mac-control` is a **macOS Computer Use** and GUI automation plugin for **Google Antigravity (`agy`)**. It combines a **CLI-first + Peekaboo MCP** workflow, Retina 2x `scaleX` coordinate conversion, CJK IME paste protection, a click-through redacted **Swift HUD overlay**, and an automatic stuck-modifier `Stop` hook.*  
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
      <h3>📐 Retina 自适应截屏与坐标自动换算</h3>
      封装 <code>capture.sh</code>（直调 <code>/usr/sbin/screencapture -x</code>），主屏默认自动降采样至逻辑 1x（<code>scaleX == 1.0</code> 1:1 对齐点击坐标，可用 <code>--raw</code> 保留原生 2x 像素），支持 <code>--window-app</code> 与多屏 <code>--display</code> 坐标偏移提示，避免 <code>peekaboo see</code> 超时与点击偏移。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🈯 中文输入法防乱码（IME Safe）</h3>
      明确规避在中文/日文/韩文输入法激活时用 <code>type</code> 逐字敲代码或 URL，改用 <code>click + paste</code> 原子写入并恢复原剪贴板，彻底告别输入法吞字与错字。
    </td>
    <td width="50%" valign="top">
      <h3>✨ 原生 Swift 无焦点透明 HUD</h3>
      内置 <code>MacControlHUD.swift</code>：发光屏幕边框、顶部状态胶囊、点击/移动波纹、拖拽箭头、按键气泡与截屏闪光；鼠标穿透、不抢焦点、截屏前瞬时隐身，且粘贴内容严格脱敏只显示字符数。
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

## ⚖️ 方案对比：为什么用 `mac-control`？

| 对比维度 | 纯视觉截图 GUI Agent | 传统 AppleScript / 快捷指令 | **`antigravity-mac-control`** |
|---|---|---|---|
| **执行稳定性** | 任何状态读取都要截屏识别点击，慢且易点偏 | 仅限少数支持脚本词典的 App | **CLI 优先 + `/browser` + Peekaboo MCP 兜底**，稳定且快 |
| **Retina 2x 坐标精度** | 物理像素与逻辑点混淆，常在 2x 屏点偏一半 | 不涉及精确视觉坐标反馈 | `capture.sh` 自动返回 **`pixelWidth` / `logicalWidth` / `scaleX`** |
| **中文 / CJK 输入法** | `type` 敲字触发拼音候选框，URL/代码必乱码 | 常因聚焦窗口切换失效 | 强制使用 **`click + paste` 原子写入**并自动还原剪贴板 |
| **桌面实时可观测性** | 无反馈或弹窗抢焦点，经常被 AI 自己截进图里 | 无统一动作反馈 | **原生 Swift 透明 HUD**（鼠标穿透、不抢焦点、截屏前瞬时隐身、粘贴仅显字数） |
| **安全护栏与收尾** | 易把 `⌘`/`⇧` 留在按下状态，点 Dock 变打开 Finder | 缺少系统弹窗 / 2FA 红线约束 | **`Stop` Hook 自动复位修饰键** + 严禁绕过 TCC / 登录 / 2FA |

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
| **MCP 服务（双引擎）** | [`mcp_config.json`](./mcp_config.json) + `scripts/run-native-mcp.sh` + `scripts/native/MacControlEngine.swift` + `scripts/run-peekaboo-mcp.sh` + `scripts/peekaboo-mcp-proxy.py` | **`native` 原生 Swift 引擎**：<10ms 窗口枚举、`ScreenCaptureKit` 后台抓帧直返（1 轮闭环）、`AXUIElement` 无焦点树操作、`postToPid` 后台输入、`batch` 复合动作；**`peekaboo` 代理引擎**：自动支持人机礼让等待与实时驱动 HUD |
| **桌面可视化 HUD** | `scripts/hud/MacControlHUD.swift` + `scripts/hud.py` | 原生无焦点透明覆盖层：支持 `full`（边框/波纹/气泡）与 `quiet`（仅顶部轻量胶囊，零视觉打扰）双模式；自动后台编译缓存到 `~/.cache/antigravity-mac-control/` |
| **自动化 Skill** | [`skills/mac-control/SKILL.md`](./skills/mac-control/SKILL.md) + [`references/app-cli-cheatsheet.md`](./skills/mac-control/references/app-cli-cheatsheet.md) | **CLI 优先 + GUI 兜底**、Retina 坐标换算、中文输入法防乱码（`click + paste`）、`open -a` 唤醒最小化窗口与安全规范 |
| **安全规则** | [`rules/AGENTS.md`](./rules/AGENTS.md) | 禁止绕过 TCC/登录/2FA/验证码、禁止暴露密钥、操作后保持修饰键干净 |
| **生命周期 Hooks** | [`hooks.json`](./hooks.json) + `scripts/hud-command-hook.sh` + `scripts/hud-command-hook.py` + `scripts/stop-modifier-guard.py` | `PreToolUse` 通过 Shell 快筛在 ~1-2ms 内过滤非桌面命令；`Stop` 先无依赖检查活动标记再复位卡住的修饰键并淡出 HUD |
| **实用工具与测试** | `scripts/doctor.py` / `capture.sh` / `reset-modifiers.py` / `package.sh` / `tests/*.py` | 环境体检、Retina 1x/2x 自适应截屏、修饰键复位、干净打包 `.zip` 与全量单测（含 PBT 不变量与隐私守卫） |

---

## 🔧 手动快速验证与 HUD 控制

```bash
# 1. 一键体检（macOS 版本、Peekaboo、两项隐私权限、屏幕缩放比、修饰键、feishu-remote 联动状态）
python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py

# 2. 测试 Retina 自适应截图（默认支持 --jpeg / .jpg 提速瘦身，或 .png 无损）
~/.gemini/config/plugins/mac-control/scripts/capture.sh --jpeg /tmp/mac-control-test.jpg

# 3. 检查 / 复位修饰键
python3 ~/.gemini/config/plugins/mac-control/scripts/reset-modifiers.py --check

# 4. 控制桌面可视化 HUD（支持 demo / status / quiet / full / disable / enable / stop，或 MAC_CONTROL_HUD=0）
python3 ~/.gemini/config/plugins/mac-control/scripts/hud.py status

# 5. 编译并自检 v2.0 原生 Swift 引擎
~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --build-only && ~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --self-test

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

## ❓ 常见问题（FAQ）

### 为什么 macOS Computer Use / GUI Agent 经常点偏？`mac-control` 怎么解决 Retina 2x 坐标偏移？

macOS 内建 Retina 显示器上，`screencapture` 导出的 PNG 原始为 **物理像素（如 2880×1800）**，而窗口辅助功能点击坐标是 **逻辑点（如 1440×900）**。`mac-control` 的 `capture.sh` 默认在主屏自动降采样为逻辑 1x（`scaleX == 1.0` 直接 1:1 映射点击坐标，节省约 75% 体积），若需原生像素可传 `--raw` 并按返回的 `scaleX`/`scaleY` 换算，多显示器则直接附带 `originX`/`originY` 偏移提示。

### 中文输入法开启时 AI 自动输入为什么容易乱码或吞字？

在中文/日文/韩文输入法处于激活状态时，直接发送 `type` 逐字击键会被 IME 拦截进拼音候选框，导致代码、命令或 URL 残缺。`mac-control` 在技能规范里强制改为 **`click + paste`**：先聚焦目标输入框，再用系统剪贴板原子粘贴后恢复用户原剪贴板。

### 自动化操作完 Mac 后出现 `Command` / `Shift` 键卡死（点 Dock 变成打开 Finder）怎么办？

这是模拟组合键时 `KeyUp` 偶发丢失的典型问题。`mac-control` 自带两层保障：每次任务结束由 `Stop` 钩子自动执行 `reset-modifiers.py` 经 CoreGraphics 复位 `⌘ / ⇧ / ⌃ / ⌥`；平时也可以随时手动运行 `python3 scripts/reset-modifiers.py --check` 排查。

### 需要开启哪些 macOS 隐私权限？AI 会擅自点击权限弹窗或登录二维码吗？

仅需在 **系统设置 → 隐私与安全性** 为宿主终端 / Antigravity 开启 **屏幕录制** 与 **辅助功能** 两项权限。插件内的 `rules/AGENTS.md` 明确规定：遇到 macOS TCC 权限弹窗、登录/扫码、2FA 或验证码时 **必须立刻停下来交给你亲自完成**，绝不自动点击或绕过。

### 如何配合手机飞书远程操控 Mac 桌面？

将本插件与同作者的 [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) 一起安装即可：你在手机飞书发送「操作某个 Mac 应用并截图给我」，本机 Antigravity 通过 `mac-control` 完成操作与 Retina 截屏，再调用 `feishu-remote` 的 `feishu_send_file` 工具把高清截图回传到手机。

---

## 致谢

感谢 [LINUX DO](https://linux.do) 社区的支持与交流；底层桌面控制能力基于 [`Peekaboo`](https://github.com/steipete/Peekaboo) MCP 构建。

## License

[MIT](./LICENSE)

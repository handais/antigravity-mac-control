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

> **后台零打扰 · 4.6ms 热流抓帧 · Set-of-Mark 编号定位 · 不可绕过物理确认门**  
> **`antigravity-mac-control` v2.2** 是面向 **Google Antigravity（反重力、`agy` CLI）**、**Claude Code**、**Cursor** 等通用 MCP 客户端的开源 **macOS 后台 Computer Use / 桌面操控插件**。内置 ~335 KB 纯 Swift 原生后台引擎（`mac-control_native`：**`SCStream + VideoToolbox` 4.6ms 缓冲热抓帧**、**`som: true` Set-of-Mark 编号截屏**、`region`/`skip_if_unchanged` 0 Token 去重、`8.8ms` 批量 IPC 控件树、`CGEvent.postToPid` 后台输入 + 分片 Unicode 免疫中文输入法、`batch + wait_for_change` 智能等稳），并配备 **4 档执行安全模式（`guide` / `dry_run` / `background` / `drive`）**、**防提示词注入的本地物理 Confirm Gate 确认弹窗**、**物理鼠标一动即暂停接管**、**双击 `Esc` 急停+修饰键复位**与 `--print-config` 一键导出配置；联合 [**`antigravity-feishu-remote`**](https://github.com/handais/antigravity-feishu-remote) 可在手机飞书后台控 Mac。  
> **TL;DR (English)**: *`antigravity-mac-control` v2.2 is an ultra-lightweight (~335 KB Swift binary), non-disruptive **macOS Computer Use** MCP plugin for **Google Antigravity (`agy`)**, **Claude Code**, **Cursor**, and **Codex**. It delivers **4.6ms warm `SCStream` capture**, **Set-of-Mark (`som: true`) numbered AX overlays**, `skip_if_unchanged` zero-token checks, **8.8ms batch-IPC `ax_tree`**, **4 safety modes** (`guide` / `dry_run` / `background` / `drive`), an **un-bypassable local physical Confirm Gate**, **instant physical mouse takeover**, **Double-Esc kill switch + modifier release**, and `--print-config`.*  
> 插件目录零凭证、零个人路径；`AXSecureTextField` 与 HUD 粘贴提示严格脱敏，仅展示字符数。

---

## ✨ 核心亮点（Feature Bento Grid）

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🫥 原生 Swift 后台引擎（0 抢鼠标 / 0 切焦点）</h3>
      <code>mac-control_native</code> 通过 <code>AXUIElement</code> 直接点按/填值，或用 <code>CGEvent.postToPid</code> 向后台进程投递点击、滚轮、快捷键与分片 Unicode 文本——不移动物理光标、不置顶窗口、不碰剪贴板，<code>AXSecureTextField</code> 自动脱敏为 <code>[REDACTED]</code>。
    </td>
    <td width="50%" valign="top">
      <h3>⚡ 10ms 热流抓帧 &amp; <code>wait_for_change</code></h3>
      <code>SCStream + VideoToolbox</code> 按需常驻内存环形帧缓存（12 秒闲置自动停流 0 CPU），热抓帧低至 <strong>10ms</strong>；支持 <code>max_width</code> 瘦身、<code>region</code> 局部 2x 精看、<code>skip_if_unchanged</code> 零图省 Token，以及 <code>batch + wait_for_change</code> 视觉变化停稳即返。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🧭 4 级决策路由 &amp; 中文输入法免疫</h3>
      <strong>CLI / <code>/browser</code> → <code>native</code> 后台直控 → <code>capture.sh --jpeg</code> → <code>Peekaboo</code> 前台兜底</strong>。分片 Unicode 输入与 <code>click + paste</code> 原子写入彻底告别中文/日文/韩文输入法吞字乱码；<code>capture.sh --jpeg</code> 比 PNG 小 4.1 倍、快 2.25 倍。
    </td>
    <td width="50%" valign="top">
      <h3>✨ 原生无焦点 HUD（支持 <code>quiet</code> 安静模式）</h3>
      内置 <code>MacControlHUD.swift</code>：<code>ignoresMouseEvents</code> 鼠标穿透、<code>.accessory</code> 不抢焦点、<code>sharingType = .none</code> 截屏隐身，并支持 <code>hud.py quiet</code> 仅显示顶部轻量胶囊，去除全屏边框与闪光。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🤝 4 档安全模式 · 物理 Confirm Gate · 鼠标接管</h3>
      支持 <code>guide / dry_run / background / drive</code> 4 档执行安全模式（<code>hud.py exec-mode</code>）；高危删除/付款动作弹出<strong>不可被提示词注入绕过的本地物理确认浮窗</strong>；物理鼠标一动即暂停 <code>batch</code> 让权，连按两下 <code>Esc</code> 同步急停并复位全部 8 个修饰键。
    </td>
    <td width="50%" valign="top">
      <h3>📱 联动 <code>feishu-remote</code> 手机飞书后台控 Mac</h3>
      配合同作者的 <a href="https://github.com/handais/antigravity-feishu-remote"><code>antigravity-feishu-remote</code></a>，人在外用手机飞书下达指令，本机通过 <code>mac-control</code> 在后台操控应用，并用 <code>feishu_send_file</code> 把高清截图回传手机。
    </td>
  </tr>
</table>

---

## 📊 v1.1 → v2.0 → v2.1 实测性能基准（Apple Silicon macOS）

| 能力项 | v1.1 实测 | v2.0 实测 | **v2.1 实测** | 提升效果（对比 v2.0 / v1.1） |
|---|---|---|---|---|
| **后台热流抓帧（1920×1080 JPEG）** | `413.1 ms` 存盘 + `read_file` | `93.9 ms` / `323 KB`（冷抓） | **`4–10 ms` 引擎（`~4.6 ms` 缓冲 RPC）** | **快 ~10–20x**（`41x` vs v1.1） |
| **瘦身看图（`max_width=1280`）** | `1,443 KB` PNG | `323.4 KB` | **`13 ms` 引擎 / `161.4 KB`** | **体积再减半 / 节省视觉 Token** |
| **静帧零传（`skip_if_unchanged`）** | 全量重传 | 全量重传 | **`~3.6 ms` RPC / `0 B`（0 Token）** | **视觉 Token 100% 省去** |
| **控件树读取** | 必须先截屏再看图 | `59.6 ms` | **`5–60 ms`（随应用与节点数变化；Finder 80 节点 `35–60 ms`）** | **批量 Mach IPC，无需截图** |
| **窗口列表枚举** | `156.0 ms` | `15.1 ms` | **`<15 ms`**（`native:windows`） | **快 10.3x vs v1.1** |
| **`PreToolUse` / `Stop` Hook** | `16.9 ms` / `37.2 ms` | `5.2 ms` / `17.5 ms` | **`5.2 ms` / `17.5 ms`** | **快 3.2x / 2.1x vs v1.1** |

### 🧠 多模型最佳调用组合（Antigravity / Gemini 4）

详见 [`skills/mac-control/references/model-routing.md`](./skills/mac-control/references/model-routing.md)：
- **日常最优（推荐）**：Antigravity **`Orchestrator`**（`Gemini 4 Neon Medium/High` 规划 + `Gemini 4 Hydrogen Low/Medium` 执行）——复杂逻辑规划一次，重复键鼠/AX 回路走高速模型。
- **纯机械极速（0 视觉 Token）**：`Gemini 4 Hydrogen (Low)` / `flash` 子代理 + `ax_tree` + `batch(wait_for_change)`，完全不看截图。
- **精细界面定位**：先 `capture(max_width=1280, skip_if_unchanged=true)`，需要时再用 `capture(region={...}, scale=2.0)` 局部 2x 放大，交给 `Neon` / `Sonnet` 看图落点。
- **语音 + 实时看屏 DIY（Google Skydive 范式）**：用 **Gemini Live API**（WebSocket 双向音视频流 + Async Function Calling）直连 `scripts/run-native-mcp.sh` 驱动 `SCStream` + `annotate` + 双击 `Esc` 急停。

---

## ⚖️ 方案对比：为什么用 `mac-control` v2.1？

| 对比维度 | 纯视觉前台 GUI Agent | 仅限网页的 `/browser` | **`antigravity-mac-control` v2.1** |
|---|---|---|---|
| **是否打扰桌面工作** | 全局 `CGEventPost` 抢鼠标、切前台窗口 | 不碰原生桌面软件 | **`AX` + `postToPid` 后台直控**，前台兜底带 **人机礼让** |
| **多步执行效率** | 每步“截屏→看图→点一下”，轮次多且慢 | 仅限浏览器 DOM | **`batch` 复合动作 + `capture` 直返 JPEG**，1 轮顶多轮 |
| **原生 Mac 软件覆盖** | 支持但易受 Retina 2x / 中文输入法影响 | 不支持 Obsidian / 微信 / Finder 等客户端 | **CLI 优先 + `AXUIElement` + `ScreenCaptureKit` + `Peekaboo`** |
| **客户端通用性** | 多绑定单一桌面 App | 绑定特定 IDE/App | **标准 stdio MCP**（Antigravity / `agy` CLI / Claude Code / Cursor 通用） |
| **安全与防误操作** | 易卡死 `⌘`/`⇧`；明文日志风险 | 无系统级修饰键复位 | **`AXSecureTextField` 与 HUD 脱敏** + `Stop` 复位修饰键 + TCC 红线 |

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
   - 期望 `"findings": []` 且加载 `1` Skill / `1` Rule / `2` MCP（`native` & `peekaboo`）/ `2` Hooks。
5. **通用 MCP 客户端一键接入（Claude Code / Cursor / Codex 等）**：
   一行命令直接打印可直接粘贴的 MCP JSON 配置：
   ```bash
   ~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --print-config
   # 或同时导出 native + peekaboo：
   python3 ~/.gemini/config/plugins/mac-control/scripts/doctor.py --print-config
   ```
6. **全局 MCP 去重提醒**：
   若 `~/.gemini/config/mcp_config.json` 中以前手动配过全局 `peekaboo`，`doctor.py` 会提示 `"duplicateGlobalPeekabooMcp": true`，可按需删掉全局配置里的重复项，统一由本插件托管。

---

## ✨ 插件组件一览

| 组件 | 路径 | 作用 |
|---|---|---|
| **插件清单** | [`plugin.json`](./plugin.json) | 声明插件元数据（含官方 `$schema`、`license`、`keywords`、`logo` 与 3 条引导提示词） |
| **MCP 服务（双引擎）** | [`mcp_config.json`](./mcp_config.json) + `scripts/run-native-mcp.sh` + `scripts/native/MacControlEngine.swift` + `scripts/run-peekaboo-mcp.sh` + `scripts/peekaboo-mcp-proxy.py` | **`native` 原生 Swift 引擎**：<10ms 窗口枚举、`ScreenCaptureKit` 后台抓帧直返（1 轮闭环）、`AXUIElement` 无焦点树操作、`postToPid` 后台输入、`batch` 复合动作；**`peekaboo` 代理引擎**：自动支持人机礼让等待与实时驱动 HUD |
| **桌面可视化 HUD** | `scripts/hud/MacControlHUD.swift` + `scripts/hud.py` | 原生无焦点透明覆盖层：支持 `full`（边框/波纹/气泡）与 `quiet`（仅顶部轻量胶囊，零视觉打扰）双模式；自动后台编译缓存到 `~/.cache/antigravity-mac-control/` |
| **自动化 Skill** | [`skills/mac-control/SKILL.md`](./skills/mac-control/SKILL.md) + [`references/app-cli-cheatsheet.md`](./skills/mac-control/references/app-cli-cheatsheet.md) + [`references/model-routing.md`](./skills/mac-control/references/model-routing.md) | **CLI 优先 + GUI 兜底**、多模型组合路由（Orchestrator / Neon / Hydrogen / Gemini Live API）、Retina 坐标换算、中文输入法防乱码与安全规范 |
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

# 5. 编译并自检 v2.1 原生 Swift 引擎
~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --build-only && ~/.gemini/config/plugins/mac-control/scripts/run-native-mcp.sh --self-test

# 6. 运行本地单元测试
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

### `mac-control` v2.1 怎么做到后台操控 Mac 不打扰我正常使用电脑？

v2.1 采用四级分层路线：**① 原生 CLI / `/browser`**（完全无界面操作）→ **② `AXUIElement` 控件树**（直接调用 `AXPress` / `AXSetValue` 操作后台控件，不动鼠标、不改剪贴板）→ **③ `SCStream + VideoToolbox` + `CGEvent.postToPid`**（对被遮挡的后台窗口热流抓帧，并将点击、滚轮、快捷键和分片 Unicode 文本直接投递到目标进程 PID，不移动物理光标也不置顶窗口，搭配 `annotate` / 高危拦截 / 双击 `Esc` 急停）→ **④ `Peekaboo` 前台兜底**（执行前检测 `CGEventSourceSecondsSinceLastEventType` 礼让正在键鼠输入的用户，配合 `hud.py quiet` 去除全屏视觉干扰）。

### Google Antigravity 已有 `/browser` 和预览版桌面能力，为什么还需要 `antigravity-mac-control`？

官方 `/browser` 仅覆盖网页而不控制本地原生 Mac 客户端；官方桌面端 Computer Use 仍在逐步演进且绑定特定客户端。`antigravity-mac-control` 是**纯开源、本地可审计、零外部黑盒服务的标准 MCP 插件**：不仅能在 `agy` CLI、Antigravity App、Claude Code、Cursor 等任意 MCP 客户端即插即用，还专门针对中文开发者的 **Retina 2x 坐标精度、CJK 输入法防乱码、隐私脱敏与飞书远程联动** 做了深度工程打磨。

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

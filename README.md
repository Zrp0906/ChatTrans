# ChatTrans

[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Windows%20%7C%20Linux-blue.svg)](#从源码构建与安装)
[![macOS](https://img.shields.io/badge/macOS-Swift%206%20Native-orange.svg)](Sources/)
[![Win/Linux](https://img.shields.io/badge/Windows%20%26%20Linux-Rust%20%2B%20Tauri%20v2-teal.svg)](desktop/)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-green.svg)](LICENSE)

一个极简的跨平台实时聊天翻译助手（**macOS 原生 Swift 版 + Windows / Linux Rust + Tauri v2 版**），集**打字暂存区翻译、划词浮窗翻译、独立主翻译窗口**于一体。**不替代你的系统输入法**，100% 保留你原本的中文输入法手感，通过「弹出暂存区 → 确认翻译预览 → 再次确认填入聊天栏」两步完成跨语言聊天。

<p align="center">
  <img src="docs/assets/overview.png" alt="ChatTrans 功能全景" width="840" />
</p>

## 效果演示

### 1. 发消息 · 打字即弹暂存区（两步确认防误发）

开启翻译模式后平时完全隐身；开始打字瞬间自动弹出暂存区，按 `Enter` 预览译文，可按 `⌘1~6` 秒切目标语种或 `⌘E` 切换 DeepL / 有道引擎，再按 `Enter` 无痕填入聊天栏并自动隐藏：

<p align="center">
  <img src="docs/assets/demo-staging.gif" alt="打字暂存区两步确认演示" width="760" />
</p>

### 2. 看消息 · 划词翻译浮窗（可编辑 + 双引擎对比）

在微信聊天记录、网页、PDF 等只读区域划选文字后直接按 `Enter`（任意位置可用 `⌥D`）弹出译文卡片；支持编辑原文重新翻译、多语种切换、`⌘E` 切换有道查看音标词典及 `⌘C` 一键复制：

<p align="center">
  <img src="docs/assets/demo-selection.gif" alt="划词翻译与双引擎切换演示" width="760" />
</p>

### 3. 主翻译窗口 · 独立双栏手动翻译

打开应用即显示左右分栏翻译窗口，支持 11 种常用语种互译与 `⇄` 互换、顶部一键切换翻译引擎与模式开关；关闭窗口后程序仍在菜单栏后台持续工作：

<p align="center">
  <img src="docs/assets/main-window.png" alt="ChatTrans 主翻译窗口" width="760" />
</p>

## 核心功能

- **主翻译窗口（一键弹出最前 · Esc 快速关闭）**：
  - 打开 App 自动弹出左右分栏翻译窗口，支持手动输入/粘贴文本、自由切换多语种与 `⇄` 互换、按 `Enter` / `⌘Enter` 翻译、一键复制译文；
  - 顶部带打字暂存与划词翻译快捷开关，关闭主窗口后程序仍在菜单栏/系统托盘后台持续工作；随时**左键点击菜单栏/托盘图标**或按 **`⌥T`（Win/Linux 为 `Alt+T`）** 可将主窗口立刻弹至最前（右键点击图标打开快捷菜单），按 **`Esc`** 即可一键关闭窗口（中文输入法组词时不误关）。
- **翻译模式开关 · 打字即弹，不打字自动隐藏（多语种切换）**：
  - **开关开启**（热键 `⌥Space` 或菜单栏一键开启，菜单栏实时显示当前目标语种如 `EN` / `JA` / `KO`）：平时完全隐藏不挡视线；当你在聊天输入框**开始打字**时自动弹出暂存区，发完消息、删空内容、按 `Esc` 或点击别处即自动隐藏；想发下一句直接开打即可，无需重复呼出。
  - **暂存区多语种秒切**：暂存区顶部可直接下拉切换源语言与目标语言（支持英/日/韩/法/德/西/俄/意/葡/简中/繁中），也支持在暂存区内按 **`⌘1~6`** 快捷键秒切常用目标语种（切换后若已出译文会立刻重译）。
  - **开关关闭**：彻底静默，100% 正常使用你原本的系统输入法。
- **看消息 · 划词翻译（多语种可选 + 浮窗可编辑）**：
  - 鼠标划选微信聊天记录、网页、PDF 等只读文本后直接按 **`Enter`** 即可弹出译文卡片（绝不干扰输入框正常按 `Enter`）；
  - 任意位置（含输入框内）选中文字后按 **`⌥D`**（可自定义）随时翻译；
  - 浮窗顶部支持自由切换**源语言 / 目标语言**（中/繁/英/日/韩/法/德/西/俄/意/葡）及一键互换 `⇄`；原文区可直接编辑修改，按 **`Enter` / `⌘Enter` / `⌘R`** 重新翻译（`⇧Enter` 换行），并支持 `⌘C` 复制译文与 `📌 钉住` 浮窗。
- **两步确认防误发**：
  - 用你自己的中文输入法正常打字（完整兼容拼音/双拼/五笔/微信/搜狗/Rime，绝不与选词空格冲突）；
  - **第 1 次按确认键**（默认 `Enter`，可改为 `Tab` / `Space` / `⌘Enter`）→ 调用翻译引擎实时翻译并预览；
  - 不满意译文？直接按退格或继续打字修改原文；按 `Esc` 临时收起当前输入框暂存区；
  - **第 2 次按确认键** → 无痕把译文填入聊天栏并自动恢复你原本的剪贴板内容。
- **发送方式自选**：支持「仅填入聊天栏，等我手动发送」与「填入并自动发送」（可在菜单栏、暂存区右上角或偏好设置里一键切换；手动模式下按 `⌘Enter` 也可单次直接发送）。
- **双专业翻译引擎（DeepL / 有道智云）+ 轻量内存短语缓存**：
  - 支持 **DeepL API**（自动识别 `:fx` Free / Pro 端点）与 **有道智云翻译 API v3**（SHA-256 签名，国内直连快，查单词附带音标与词典释义）；
  - 可在菜单栏、偏好设置、主窗口、划词浮窗及暂存区一键切换引擎并对比译文；高频短句走本地分引擎内存缓存，0ms 秒出并省额度。

## 从源码构建与安装

本项目采用纯源码开源分发，不提供预编译 Release 安装包，请按以下对应平台步骤在本地克隆并构建使用：

```bash
git clone https://github.com/Zrp0906/ChatTrans.git
cd ChatTrans
```

### macOS 14+（原生 Swift 版，无需安装 Xcode）

系统要求：**macOS 14.0+** 与 macOS Command Line Tools（`xcode-select --install`）：

```bash
# 构建 .app（输出至 dist/ChatTrans.app）
./scripts/build_app.sh

# 直接运行，或复制到 Applications 目录长期使用
cp -R dist/ChatTrans.app /Applications/
open /Applications/ChatTrans.app

# 如需打包本地 .dmg 安装镜像
./scripts/package_dmg.sh
```

> 提示：首次运行后请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 `ChatTrans`，以启用打字即弹、光标跟随、自动填入与划词翻译。

### Windows 10/11（`desktop/` Rust + Tauri v2 版）

系统要求：**Rust stable**、**Node.js 20+** 与 **Microsoft Visual Studio C++ Build Tools**（含 WebView2，Win10/11 通常已预装）：

```bash
cd desktop
npm ci
npm run build
npx tauri build
```

构建完成后，安装包会输出到：
- `desktop/src-tauri/target/release/bundle/nsis/ChatTrans_*_x64-setup.exe`
- `desktop/src-tauri/target/release/bundle/msi/ChatTrans_*_x64_en-US.msi`

直接运行安装即可，无需额外系统权限；完整支持系统托盘常驻、打字即弹暂存区（Win32 低级键盘钩子 + UI Automation 密码框防护）、划词翻译（`Alt+D`）与独立主窗口。

### Linux（`desktop/` Rust + Tauri v2 版）

系统要求：**Rust stable**、**Node.js 20+** 与 GTK / WebKit 编译依赖（以 Ubuntu / Debian 为例）：

```bash
sudo apt-get update
sudo apt-get install -y \
  libwebkit2gtk-4.1-dev libayatana-appindicator3-dev librsvg2-dev \
  patchelf libgtk-3-dev libssl-dev

cd desktop
npm ci
npm run build
npx tauri build --bundles deb,appimage
```

构建完成后，安装包会输出到 `desktop/src-tauri/target/release/bundle/deb/` 与 `appimage/`：
- **X11 桌面**：推荐安装 `xdotool` 与 `xclip`（`sudo apt install xdotool xclip`），即可享受 `PRIMARY` 零剪贴板划词与无痕自动粘贴；
- **Wayland 桌面**：支持 `wl-paste` 划词与系统托盘左键呼出主窗口；因 Wayland 安全模型限制 X11 全局快捷键，建议在桌面环境绑定快捷键或切换 X11 会话使用，自动粘贴可选安装 `wtype`，未安装时确认后会自动复制到剪贴板。

## 首次使用配置

1. **填写翻译引擎密钥**：
   首次启动会自动打开偏好设置（或点击顶部菜单栏图标 → `偏好设置...`），任选其一（或同时配置）并点击 **测试连接**：
   - **DeepL**：粘贴 DeepL API Key（以 `:fx` 结尾自动使用 Free 端点，其余使用 Pro 端点）；
   - **有道智云**：填写有道智云控制台创建的「文本翻译」应用 ID（AppKey）与应用密钥（AppSecret）。
2. **开启辅助功能权限**：
   在偏好设置底部点击 **前往授权**，在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 `ChatTrans`。该纯本地权限用于：
   - 感知聊天输入框焦点与光标位置，实现打字即弹与准确跟随；
   - 将确认后的译文自动填入聊天栏（及可选自动发送）与支持划词翻译。

> **为什么没有上架 Mac App Store？**
> Mac App Store 强制要求应用运行在 App Sandbox 沙盒中，禁止跨应用辅助功能探测、全局按键拦截与自动填入。为了完整保留「打字即弹、不替换原输入法、无痕填入」的核心体验，ChatTrans 采用与 Easydict 类似的 **GitHub 开源独立分发**路线。

## 隐私与安全

- **无中转服务器**：所有翻译请求由本机直连你配置的官方 DeepL / 有道智云 API，不经过任何第三方中转，不收集统计或上报聊天内容；
- **密码框保护**：系统级密码输入框（`AXSecureTextField`）自动跳过，绝不拦截输入；
- **本地权限存储**：配置文件仅保存在本机 `~/Library/Application Support/ChatTrans/config.json`（文件权限 `0600`，仅当前用户可读）；
- **剪贴板无痕恢复**：上屏粘贴后自动还原你原本的剪贴板内容。

## 默认快捷键

| 操作 | 按键 | 说明 |
| :--- | :--- | :--- |
| 呼出主翻译窗口至最前 | `⌥T`（Win/Linux: `Alt+T`） / 左键点菜单栏图标 | 随时把主翻译窗口弹到当前桌面最前（右键点菜单栏图标打开快捷菜单，热键可自定义） |
| 开关翻译模式 | `⌥Space` | 开启后打字即弹暂存区、不打字自动隐藏，关闭恢复正常输入法（可自定义） |
| 划词翻译（全局） | `⌥D` | 任意位置选中文字按此键翻译（可自定义） |
| 划词翻译（只读快捷） | 划选 + `Enter` | 在微信聊天记录、网页、PDF 划选后直接按 `Enter` 翻译（可在设置关闭） |
| 第 1 步：触发翻译 | `Enter` | 暂存区确认翻译并预览（可改为 `Tab` / `Space` / `⌘Enter`） |
| 第 2 步：填入聊天栏 | `Enter` | 译文预览态下再按一次，无痕填入聊天栏并自动隐藏 |
| 暂存区秒切目标语种 | `⌘1` ~ `⌘6` | 在暂存区内快速切换常用目标语种（已出译文会自动重译） |
| 一键切换翻译引擎 | `⌘E` | 暂存区、划词浮窗、主窗口通用，在 DeepL 与有道智云之间切换 |
| 重新翻译 / 强制翻译 | `⌘R` / `⌘Enter` | 划词浮窗与主窗口中重译；暂存区预览态按 `⌘Enter` 可单次直接发送 |
| 一键复制译文 | `⌘C` | 划词浮窗与主窗口未选中文本时直接复制译文（有选区时走正常复制） |
| 清空主窗口内容 | `⌘K` | 主翻译窗口一键清空原文与译文 |
| 换行 | `⇧Enter` | 暂存区、划词浮窗、主窗口输入换行 |
| 关闭主窗口 / 收起浮窗 | `Esc` | 关闭主翻译窗口、收起当前暂存区（不关总开关）或关闭未钉住的划词浮窗（输入法组词时不触发） |

## 本地开发与测试

```bash
# macOS Swift 单元测试（Swift Testing）
./scripts/test.sh

# macOS 本地构建 .app
./scripts/build_app.sh

# macOS 本地构建通用二进制（Apple Silicon + Intel）并打包 .dmg
BUILD_UNIVERSAL=1 ./scripts/package_dmg.sh

# Windows / Linux 前端类型检查与 Rust 核心层单元测试
cd desktop && npm ci && npm run build
cd src-tauri && cargo test
```

## 路线图（Roadmap）

- [ ] 接入 Apple Developer ID 签名与苹果官方公证（Notarization），消除首次打开安全拦截
- [ ] 将 API 密钥迁入 macOS Keychain 钥匙串存储
- [ ] 集成 Sparkle 实现应用内自动检查更新
- [ ] 提供 Homebrew Cask 安装支持（`brew install --cask chattrans`）
- [ ] 开机自启与按应用黑白名单设置

## 开源协议

本项目基于 **[GNU General Public License v3.0](LICENSE)** 开源。

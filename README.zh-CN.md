<div align="center">

<img src="apps/macos/Resources/Assets/Patter.png" alt="Patter 应用图标" width="120" height="120" />

# Patter

**在 Mac、iPhone 和 iPad 上本地翻译。**

[![Platform](https://img.shields.io/badge/macOS-14.2%2B%20%7C%20Apple%20Silicon-066E57?style=flat-square&logo=apple&logoColor=white)](#环境要求)
[![iOS](https://img.shields.io/badge/iOS%20%26%20iPadOS-18.4%2B-066E57?style=flat-square&logo=apple&logoColor=white)](apps/ios)
[![Stack](https://img.shields.io/badge/Swift%206.3%20%2B%20Rust%20%2B%20MLX-1F2937?style=flat-square)](#架构概览)
[![License: MPL-2.0](https://img.shields.io/badge/License-MPL--2.0-2563EB?style=flat-square)](LICENSE)

[English](README.md) · **简体中文** · [下载 Mac 版](https://github.com/backrunner/patter/releases/latest) · [构建 iOS 版](apps/ios/README.zh-CN.md)

<br />

<img src="docs/assets/caption-overlay.png" alt="Patter 多来源悬浮双语字幕效果" width="840" />

</div>

---

## 简介

Patter 在 Mac、iPhone 和 iPad 上共用 **Swift**、**Rust** 与 **MLX** 翻译架构。Mac 版常驻菜单栏。无论是输入的、选中的、在 Chrome 中阅读的、屏幕上看到的还是听到的内容，它都能翻译。所有功能共用同一套模型，网页翻译和视频字幕共享内存，无需各自再运行一个翻译模型。

**Mac 版默认在本机推理。** 听写、OCR 与翻译均在本地运行。在「设置 → 连接」中配对局域网推理主机或配置自定义 API 端点后，相应阶段的音频或文字才会发往该设备。启用第三方服务前，Patter 会写明接收文字的主机并请你确认。之后每个翻译界面都会显示文字发往哪里。

---

## iPhone 和 iPad

[iOS 原生应用](apps/ios/README.zh-CN.md)使用 SwiftUI，支持文字、实时对话、拍照、相册图片和 PDF 翻译。可逐行校对识别结果、重译和分享译图。导入音视频可生成双语字幕。YouTube 支持导入转录稿，也可用自己的 Gemini 密钥转写公开视频。可以逐句循环、录音跟读、保存练习进度，再把生词连同双语例句存入单词本。可选用 Apple 内置能力、下载本地模型、配对 Patter Mac 或接入自定义服务。

在 Apple Silicon Mac 上装好[构建工具](apps/ios/README.zh-CN.md#开始使用)后，运行 `make ios-run` 即可在模拟器中打开。最低系统为 iOS 18.4。上方的 Mac 下载包仅包含桌面应用。参阅 [iPhone 和 iPad 使用说明](apps/ios/README.zh-CN.md)了解配对、图片翻译和跟读。

## Mac 核心特性

- **快速翻译** — 按 `⌃⌥D` 打开小窗，点击图钉可在切换应用时保持打开。输入与目标语言相同时，Patter 会为这段文字自动切换到另一种常用语言，保留你的目标语言偏好。需要简繁转换时仍按所选字形转换。
- **语音输入** — 听写模型就绪后，点击「翻译」页面或快速翻译小窗的麦克风，即可用系统默认麦克风录音，单次最长 30 秒。点击停止，听写文字会追加到输入框并自动翻译。向其他设备或在线服务发送录音前，Patter 会先请你确认。
- **划词与一键替换** — 按 `⌃⌥T` 预览选中文字的译文，未选中文字时可翻译剪贴板中的文字或图片。可编辑的原选区仍在时，点「替换选区」写回。只有光标时，点「输入」将译文插入光标处。两种操作都可以按 `⌘↩`。无法确认可写位置时只显示「复制译文」。按 `⌃⌥E` 可直接替换选中的文字。
- **沉浸式网页翻译** — 根据正文识别网页语言，跳过你已能读懂的段落，优先翻译屏幕附近的内容；也可以翻译选中的文字和输入框中的内容。
- **用量** — 按模型或提供方查看任意日、周、月、年的 Token 用量。只在本机保存计数。
- **多来源实时字幕** — 通过按进程隔离的 Core Audio tap 同时听写多个播放中的应用，或启用「系统声音」自动跟随可确认归属的应用（在采集前即执行隐私排除规则）；也支持按原速打开本机音频文件（无需系统音频录制权限）以及按 Chrome 标签页独立采集。
- **自动字幕** — 打开一个开关，播放视频或通话时字幕自动开始，结束后自动停止。无需维护应用列表：播放中的视频会让屏幕保持唤醒，通话会使用麦克风，Patter 据此判断。
- **声道与说话人区分** — 支持为立体声进程开启「左右声道各一位说话人」，支持将 2–8 声道采访录音按独立说话人声道分别转写并共享时间轴，亦可选装 **Sortformer** 4 人说话人分段模型并标记多人重叠发言。
- **双语与混语智能处理** — 对每路音源分别识别语种，保留同句混语原文；中文支持指定简体或繁体输出；支持「仅原文」模式；在「设置 → 语言」勾选已能听懂的语言后自动跳过多余翻译。
- **可定制浮窗与完整长稿** — 在设置中实时预览原译文排列、字体、字号、行数、底色与透明度；支持位置锁定、鼠标穿透、静音自动隐藏与右键关注单路来源；转写长稿支持跟随滚动、全文搜索、按来源筛选并导出 **TXT**、**SRT**、**WebVTT**。
- **屏幕翻译** — 基于 macOS 原生 Vision OCR，支持框选翻译（`⌃⌥R`）、全屏快译（`⌃⌥F`）以及「持续翻译画面变化」（静止画面自动复用上次结果）。
- **截图、图片与 PDF 翻译** — 在「翻译」、快速翻译小窗或「文档翻译」中按 `⌘V` 粘贴截图，也可直接拖入图片。访达中可用「打开方式 → Patter」一次打开多张图片和 PDF。文档翻译会优先处理当前页，直接读取 PDF 内嵌文字，用本机 Vision 或可选的 PaddleOCR-VL 识别扫描件和照片。
- **Chrome 扩展（MV3）** — 通过 Native Messaging 与本机共用同一套模型，支持同站多标签页分别开启字幕，以及网页翻译和选中文字翻译。
- **局域网推理主机与自定义模型** — 可通过一次性配对链接将听写或翻译卸载到另一台性能更强的 Apple Silicon Mac，也可连接兼容的 `/v1/audio/transcriptions` 与 `/v1/chat/completions` 接口，或直接从 Hugging Face 导入固定版本的 MLX 快照（`owner/model@revision`），导入前自动核对摘要并在独立进程中试加载。
- **隐私与能效优先** — 会话默认仅驻留内存，开启「在本机保存新定稿」后才写入本机 SQLite 历史并支持按来源导出或整场删除；低电量模式下自动降低草稿刷新频率，严重热压力时切换为逐句显示。

---

## 界面预览

<table>
  <tr>
    <td align="center" width="34%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/quick-panel-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/quick-panel-light.png" />
        <img src="docs/assets/quick-panel-light.png" alt="菜单栏快捷面板" width="260" />
      </picture>
      <br />
      <sub><b>菜单栏快捷面板</b></sub>
    </td>
    <td align="center" width="66%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/settings-appearance-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/settings-appearance-light.png" />
        <img src="docs/assets/settings-appearance-light.png" alt="字幕外观设置与实时预览" width="560" />
      </picture>
      <br />
      <sub><b>字幕外观设置与实时预览</b>（自动适配浅色 / 深色模式）</sub>
    </td>
  </tr>
</table>

<details>
<summary><b>查看更多界面截图</b>（模型管理、连接与推理主机、屏幕翻译）</summary>
<br />

| 模型库管理 | 连接与局域网推理主机 | 屏幕翻译 |
| :---: | :---: | :---: |
| <img src="docs/assets/settings-models.png" alt="模型库管理" width="280" /> | <img src="docs/assets/settings-connections.png" alt="连接与局域网推理主机" width="280" /> | <img src="docs/assets/screen-translation.png" alt="屏幕翻译设置" width="280" /> |

</details>

---

## 快速开始

### 环境要求

桌面版需要搭载 **Apple Silicon** 的 Mac，系统版本为 **macOS 14.2 及以上**。

### 安装 Patter

1. 在[最新正式版](https://github.com/backrunner/patter/releases/latest)页面下载文件名以 `arm64.dmg` 结尾的安装包。
2. 打开磁盘映像，将 **Patter** 拖入「应用程序」文件夹。从该目录启动即可启用[自动更新](docs/auto-updates.md)。
3. 打开「设置 → 模型」下载翻译模型。使用语音输入或实时字幕还需要下载听写模型。

### 从源码构建与运行

从源码构建还需要以下工具。

- **Rust** 工具链（`cargo`、`rustc`）
- 支持 **Swift 6.3 及以上** 的 **Xcode**，并安装 **Metal Toolchain** 组件

首次构建会自动下载已锁定版本的 Rust 与 SwiftPM 依赖，并打包生成包含 MLX worker、Rust 推理主机、Chrome 扩展与矢量图标的 macOS 应用包：

```sh
# 构建正式包至 dist/Patter.app
./scripts/build-app release
open dist/Patter.app

# 构建开发版并安装至 /Applications/Patter (Dev).app
./scripts/build-dev

# 构建并验证本地 ad-hoc 签名的 arm64 DMG 安装包至 dist/
SIGN_IDENTITY=- make package-dmg

# 清理工作区全部 Rust / Swift / Xcode / dist 构建产物
./scripts/clean
```

> 开发包默认采用 ad hoc 签名（可通过环境变量 `PATTER_SIGN_ID` 指定签名身份）。关于签名公证发布、Homebrew Tap 同步与应用内自动更新，参见 [macOS DMG 发布管线](docs/macos-release.md) 与 [自动更新说明](docs/auto-updates.md)。

### 使用流程

1. **下载模型** — 打开「设置 → 模型」，在「翻译」和「听写」中各选一个模型，再选格式，点击「下载并使用」。准备就绪后会自动切换到该模型。
2. **翻译文字** — 按 `⌃⌥D` 后输入，或在任意位置选中文字后按 `⌃⌥T`。
3. **选择音频来源** — 打开「自动字幕」，为接下来播放的视频或通话自动显示字幕；也可以勾选一个或多个正在播放的应用进程，或启用「系统声音」（遵循「设置 → 隐私」中的排除列表），也可以直接打开本机音频文件。
4. **开始字幕** — 选择目标语言（或「仅原文」），点击「开始字幕」即可。自动字幕无需点击。
   - **左键单击**菜单栏图标：打开快捷面板，可使用快速翻译、划词与屏幕翻译，控制自动字幕、启停、系统声音、目标语言、原译文排列、字号、浮窗显示、鼠标穿透、锁定位置，或发起屏幕/选中文字翻译，底部可进入转写记录与设置（`⌘,`）。
   - **右键或 Control 单击**菜单栏图标：显示传统菜单，可开关自动字幕、打开长稿、屏幕翻译、恢复浮窗鼠标操作或停止全部采集。

### 自动字幕

在快捷面板、「实时字幕」或菜单栏图标的右键菜单中打开「自动字幕」。Patter 运行期间，字幕会跟随正在播放的内容：

- **浏览器、播放器和会议应用中的视频与通话都会触发。** 让屏幕保持唤醒的播放视为视频；应用同时使用麦克风时视为通话。识别出文字之前，屏幕上不会出现浮窗。FaceTime 通话的声音由 macOS 系统服务播放，因此无法识别。
- **暂停不超过 30 秒，字幕会保留。** 超过后自动结束。
- **「停止」只针对正在播放的内容。** 下次播放视频或通话时，字幕会再次自动开始。如需为正在播放的其他声音显示字幕，不选择任何来源，直接点击「开始字幕」。
- **音乐、游戏和没有视频的声音不会触发。** 系统分类为音乐及内置常见桌面音乐应用会自动忽略，视频播放器播放纯音频也不会误触发。默认开启「跳过音乐播放」时，Patter 还会用 macOS 原生 SoundAnalysis 在自动字幕阶段过滤纯音乐与歌曲（例如浏览器里的 MV/网页音乐），同时保留带背景音乐的人声讲解。
- **进程/应用规则与黑名单。** 在「实时字幕 → 自动字幕」中，可通过「添加黑名单…」按正在运行的应用、已安装应用、Bundle ID 或进程名配置永不自动出字幕的黑名单（仍可手动勾选），或通过「总是开始…」为播客等应用开启播放即出字幕；也可在快捷面板或浮窗右键菜单中一键拉黑当前自动来源。「设置 → 隐私」中排除的进程与应用则在任何模式下都不会被采集。

### 安装 Chrome 扩展

1. 在「设置 → 连接」中启用 **Chrome 扩展**。
2. 点击「在访达中显示」打开随应用打包的 MV3 扩展目录。
3. 在 Chrome 地址栏打开 `chrome://extensions`，启用右上角「开发者模式」，点击「加载未打包的扩展程序」并选择该目录。
4. 在任意网页上使用工具栏弹窗、右键菜单或快捷键。

| 快捷键 | 功能 |
| :--- | :--- |
| `⌥A` | 翻译此网页，或显示原文 |
| `⌥S` | 在气泡中翻译选中的文字 |
| `⌥D` | 将输入框、文本区或编辑器中选中的文字替换为译文 |

可在 `chrome://extensions/shortcuts` 修改。

「双语」会把译文放在原段下方，随滚动翻译正文、标题、列表和表格，也会处理新加载的段落；网站不重新载入而切换页面时，翻译会继续。译文样式可选普通、淡化、下划线或侧边线。行内代码和按键名原样保留。已经是目标语言的文字、数字、网址、表单、编辑器、代码块、导航、免译及隐藏内容会跳过。网页翻译只读取当前标签页的顶层文档。

开启「始终翻译…网页」后，该语言的网页打开时会自动翻译。Patter 需要读取网页才能识别语言，因此 Chrome 会先请求访问所有网站；可在同一弹窗中排除个别网站。未开启时，扩展只有在你点击或使用快捷键后才能读取当前网页。

视频播放器开启标准 CC 字幕时，Patter 会收起自己的页内或全屏字幕，听写和翻译继续。关闭播放器 CC 后，Patter 字幕会自动恢复。对于自行绘制字幕、跨域嵌入或视频自带硬字幕的播放器，可在扩展里取消「在本页显示 Patter 字幕」。桌面端的整个 Chrome 进程采集与扩展的标签页音频采集互斥。在标签页中开启字幕时，自动开始的 Chrome 采集会让位。

### 找不到右键翻译时

选中文字后，查看右键菜单或应用菜单下的「服务 → 用 Patter 翻译」。访达中的图片可用「用 Patter 翻译图片」。服务可在「系统设置 → 键盘 → 键盘快捷键 → 服务」里启用。

有些应用使用自己的右键菜单。可在 Patter 的「翻译」页开启「鼠标划词后显示翻译按钮」（默认关闭）。应用提供选区位置时，拖选或双击后会出现按钮，点击后才读取文字。也可直接按 `⌃⌥T`。遇到无法选中的文字，按 `⌃⌥R` 框选区域。

Chrome 扩展支持右键翻译选区和图片。在不允许注入的页面上，Chrome 若提供选中文字，译文会在独立小窗显示。若网站限制图片读取，可点「翻译可见部分」。扩展会截取当前标签页，在本机裁出图片范围后交给 OCR。图片被遮挡时，可复制图片后粘贴到 Patter，或用框选翻译。

### 快捷键

所有全局快捷键与窗口内功能快捷键均可在「设置 → 快捷键」中逐个修改或移除；Chrome 扩展快捷键会在连接后自动同步当前按键，并可在 `chrome://extensions/shortcuts` 修改。全局快捷键默认开启。

如果某个快捷键已被 Patter 的其他功能、macOS、「复制」等通用命令或正在运行的应用占用，Patter 会提醒你，并提供未占用的按键。macOS 不会公开所有应用的快捷键，因此仍可能有未发现的冲突。下列全局默认按键与窗口管理工具 Rectangle 和 Magnet 的默认按键相同。

| 快捷键 | 范围 | 功能 |
| :--- | :--- | :--- |
| `⌃⌥D` | 全局 | 打开快速翻译 |
| `⌃⌥T` | 全局 | 翻译选中文字，或剪贴板中的文字和图片 |
| `⌃⌥E` | 全局 | 将选中文字替换为译文 |
| `⌃⌥R` | 全局 | 框选屏幕区域并翻译 |
| `⌃⌥F` | 全局 | 翻译指针所在的整个显示器 |
| `⇧⌘C` | 翻译 / 快速翻译 | 复制译文 |
| `⌘↩` | 翻译 / 快速翻译 / 实时字幕 / 屏幕翻译 | 替换选区或插入译文、开始或停止字幕、发起框选翻译 |
| `⌘←` / `⌘→` | 文档翻译 | 多页 PDF 上一页 / 下一页 |

### 系统权限

在 Patter 的「设置 → 隐私」中按需申请权限。开发版在系统设置里显示为 **Patter (Dev)**。

- **屏幕翻译**需要录屏权限。如果「录屏与系统录音」列表中没有 Patter，点列表下方的「＋」添加。可用「在访达中显示」定位当前版本。
- **应用声音字幕**在首次收听应用时单独申请系统录音权限。只做字幕时，允许「仅系统录音」即可。
- **读取和替换选中文字**需要允许 Patter 访问来源应用。在 macOS 27.3 及以上版本，点「允许…」后，在「系统与 App 保护覆盖」中点「＋」，从「最近请求」中选取 Patter，再选择需要翻译的应用。较早版本的设置项为「设备控制和数据访问」或「辅助功能」。

Patter 不会读取密码框。部分应用不提供选区信息，此时 Patter 会短暂使用复制或粘贴，然后恢复剪贴板。

### 第三方模型

在「设置 → 模型」中打开「翻译」或「听写」，切换到「在线」，即可添加 OpenAI、Google Gemini、DeepSeek、OpenRouter、阿里云通义千问、Ollama、LM Studio 或任意 OpenAI 兼容服务：填入密钥，再从服务返回的列表中选择模型。Patter 会先试用一次再切换，你也可以随时改回此 Mac 上的模型。Patter 会合并短段落、并行发送请求、在服务允许时关闭思考、遇到限流时自动放慢，并以流式显示较长的结果。API 密钥保存在钥匙串中。

「用量」页面显示各服务返回的 Token 数。本地模型和不返回用量的服务会根据文字估算，并以 ≈ 标明。

---

## 模型说明

内置模型按需下载至 `~/Library/Application Support/Patter/Models`，所有文件均锁定 commit 并执行 SHA-256 校验。推荐的默认 4-bit 组合（`Qwen3-ASR-0.6B-4bit` + `Hy-MT3-1.8B-MLX-4bit`）共约 **1.76 GB**。

| 用途 | 模型系列 | 可选量化与大小 | 说明 | 上游模型协议 |
| :--- | :--- | :--- | :--- | :--- |
| **听写** *（轻量极速）* | `Qwen3-ASR-0.6B` | `4-bit` (~713 MB) · `8-bit` (~1.01 GB) | 轻量高速本地多语种语音识别（30 种语言） | Apache-2.0 |
| **听写** *（高精度）* | `Qwen3-ASR-1.7B` | `4-bit` (~1.61 GB) · `8-bit` (~2.47 GB) | 更大参数量语音识别，对口音与混说更稳健 | Apache-2.0 |
| **听写** *（原生流式）* | `Voxtral-Mini-4B-Realtime` | `4-bit` (~3.15 GB) · `FP16` (~8.89 GB) | 原生流式编码与滑窗解码（13 种语言） | Apache-2.0 |
| **听写** *（多语种旗舰）* | `VibeVoice-ASR` / `Streaming-7B` | `4-bit` (~5.72 GB) · `8-bit` (~9.53 GB) · `BF16` (~16.67 GB) | 大容量流式（10 语种）与长音频多语种（50+ 语种）识别 | MIT |
| **听写** | `Cohere Transcribe 2 Nano` | `8-bit` (~567 MB) | 本地 MLX，支持 14 种语言、逐字和精简听写 | Apache-2.0 |
| **听写** | `Cohere Transcribe 2` | `6-bit` (~2.10 GB) | 更大容量的本地 MLX 模型，支持逐词时间戳 | Apache-2.0 |
| **翻译** *（首选推荐）* | `Hy-MT3-1.8B` | `4-bit` (~1.04 GB) · `8-bit` (~1.91 GB) | 专为翻译优化的 102 语种模型，内置融合 MLX 算子与批量解码加速 | Apache-2.0 |
| **翻译** *（高精度推荐）* | `Hy-MT3-7B` | `4-bit` (~4.36 GB) · `8-bit` (~7.99 GB) | 旗舰 102 语种专用翻译（≥24 GB Mac 自动搭配 1.8B 实时草稿） | Apache-2.0 |
| **翻译** *（专用翻译）* | `TranslateGemma-4B-IT` | `4-bit` (~2.22 GB) · `8-bit` (~4.16 GB) | Google Gemma 3 专用 55+ 语种翻译模型（原生区分简繁中文） | Gemma 使用条款 |
| **翻译** *（Qwen3 通用）* | `Qwen3-1.7B` | `4-bit` (~984 MB) · `8-bit` (~1.84 GB) | 轻量 Qwen3 通用模型备选（自动关闭思考模式） | Apache-2.0 |
| **翻译** *（Qwen3 通用）* | `Qwen3-4B-Instruct-2507` | `4-bit` (~2.28 GB) · `8-bit` (~4.29 GB) | 更高容量 Qwen3 通用模型备选 | Apache-2.0 |
| **说话人区分** *（可选）* | `diar_streaming_sortformer_4spk-v2.1-fp16` | `FP16` (~236 MB) | 最多区分 4 位说话人并标记重叠 | NVIDIA Open Model |
| **重叠语音分离** *（可选）* | `MossFormer2-SS-16K` / `MossFormer2-SS-3SPK-8K` | `FP32` (~223 / 224 MB) | 2–4 人同时叠声语音分离 | Apache-2.0 |
| **声纹精分** *（可选）* | `WeSpeaker-ResNet34-LM` / `CAM++-ZH-EN-16K` | `FP16` (~26.5 MB / ~14 MB) | 多语种 / 中英声纹拆分与长会话稳定说话人编号 | MIT / Apache-2.0 |
| **语音检测** *（可选）* | `Silero VAD` | ~2.2 MB | 在听写前过滤非语音片段 | MIT |
| **图片识别** *（可选）* | `PaddleOCR-VL-1.8` | `8-bit` (~1.1 GB) | 识别扫描版 PDF、照片和图片文件 | Apache-2.0 |

选用任一 Cohere 模型后，可以在「设置 → 语言」中选择自动识别或指定语音语言，开启精简听写，或为 WebVTT 保存逐词时间戳。本地 MLX 根据已收到的音频持续更新草稿，定稿时才执行逐词对齐。分说话人的字幕保留分段时间。

### 导入 Hugging Face 自定义模型

在「设置 → 模型」的「翻译」或「听写」中点击「从 Hugging Face 添加…」，输入仓库名、模型页链接、带版本的 `owner/model@revision` 或 `/tree/` 链接。应用会自动核对架构、权重分片、分词器与文件摘要，并在独立 MLX 进程中试加载通过后纳入模型库；未量化的 BF16/FP16 模型还支持直接在本机一键转为 4-bit MLX 量化版。受限或私有仓库可填写读取令牌，令牌仅保留在当次内存操作中。翻译任务优先推荐 **Hy-MT3** 与 **Google TranslateGemma**（`4B` / `12B` / `27B`）等专用翻译模型；若使用通用模型，建议最低选用 **Qwen3** 系列（应用会自动关闭思考输出）。

---

## 架构概览

```mermaid
flowchart LR
    subgraph Capture["输入采集"]
        CA["Core Audio Taps<br/>（按进程 / 系统声音 / 音频文件）"]
        CR["Chrome MV3 扩展<br/>（标签页音频与网页正文）"]
        SC["ScreenCaptureKit +<br/>Vision OCR / 辅助功能选区"]
        IMG["PDF 与图片文件<br/>Vision 版面、PDF 文字 + PaddleOCR-VL"]
    end

    subgraph Core["Rust 核心 (patter-core)"]
        SCHED["分路环形缓冲、时钟、<br/>隐私策略、VAD 与调度"]
    end

    subgraph Infer["推理执行（本机 MLX 或局域网主机）"]
        MLX["MLX Swift Worker<br/>（ASR · 说话人区分 · VAD · 翻译 · OCR）"]
        HOST["patter-host (Rust TLS/HTTP)<br/>或 OpenAI 兼容端点"]
    end

    subgraph UI["macOS 原生界面 (SwiftUI / AppKit)"]
        OUT["悬浮字幕 · 转写长稿 ·<br/>屏幕译层 · 网页译文"]
    end

    CA --> SCHED
    CR --> SCHED
    SCHED --> MLX
    SCHED -. 可选远端 .-> HOST
    SC --> MLX
    IMG --> MLX
    SC -. 可选远端 .-> HOST
    MLX --> OUT
    HOST --> OUT
```

### 目录结构

| 路径 | 技术栈 | 职责 |
| :--- | :--- | :--- |
| [`apps/ios`](apps/ios) | SwiftUI、Swift、Objective-C++ | iPhone 与 iPad 版翻译、对话、视频跟读与单词本 |
| [`apps/macos`](apps/macos) | Swift (AppKit / SwiftUI) | 按职责分模块组织（`App`、`Captions`、`Inference`、`Models`、`Screen`、`Documents`、`Translate`、`Usage`、`Browser`、`Transcript`、`Settings`、`Updates`、`Benchmarks`） |
| [`packages/CaptureKit`](packages/CaptureKit) | Swift + Core Audio | 音频进程枚举、硬件/虚拟音频输入、私有 Core Audio tap 与有界环形缓冲 |
| [`packages/LanguageKit`](packages/LanguageKit) | Swift | 目标语种规范化、简繁字形转换、已懂语种跳译决策 |
| [`packages/MLXRuntime`](packages/MLXRuntime) | Swift + MLX | 独立 `patter-mlx-worker`（`Core`、`ASR`、`Translation`、`Audio`、`OCR`）、`models.json` 与构建/安装脚本 |
| [`crates/patter-core`](crates/patter-core) | Rust | C ABI 核心引擎：会话状态机、来源策略、分段与调度 |
| [`crates/patter-host`](crates/patter-host) | Rust | 基于 TLS/HTTP 的局域网推理主机、一次性配对与 OpenAI 兼容接口 |
| [`extensions/chrome`](extensions/chrome) | JavaScript (MV3) | 网页语种识别与双语翻译、划词气泡、标签页音频捕获与 Native Messaging 桥接 |
| [`scripts`](scripts) | Shell / Swift / Python | 应用打包脚本（`build-app`）、开发版安装脚本（`build-dev`）、发布/公证/DMG 管线（`release/`）、产物清理（`clean`）与图标渲染器（`render-icon`） |
| [`bench`](bench) | Python / Swift | 分类基准与测试套件（`audio/`、`translation/`、`session/`、`ui/`、`lib/`） |

---

## 验证与基准测试

请先构建 Release 应用包，再运行 Swift 应用测试与端到端基准（模型回放测试需先安装对应的本地模型）：

```sh
# Rust 单元测试与 Lint
cargo test --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings

# Swift 包与 macOS 应用测试
swift test -c release --package-path packages/CaptureKit
swift test -c release -Xlinker "-L$PWD/target/release"

# Chrome 扩展测试（浏览器端到端测试需安装 Playwright Core 与 Chrome for Testing）
node --test extensions/tests/language.test.cjs
node extensions/tests/chrome-translation.cjs
node extensions/tests/chrome-smoke.cjs

# 端到端基准测试
./bench/audio/replay-smoke
./bench/audio/live-files
# 用本地 Cohere 模型和音频片段对比优化前后的文本与耗时
./bench/audio/cohere-mlx --worker dist/Patter.app/Contents/Helpers/patter-mlx-worker --asr "$COHERE_MODEL" --repeat 10 "$AUDIO_FILE"
./bench/ui/screen-image
./bench/session/long-session --smoke
./bench/translation/hy-mt3-bench
```

进阶基准与探针：

- **两小时长会话压测**：`./bench/session/long-session --hours 2 --output /tmp/patter-two-hour` 按真实 1× 播放时长验证双路隔离、静音卸载、内存趋势与单路独立停止。
- **屏幕静帧缓存测量**：`./bench/ui/screen-image dist/Patter.app --test-window 61`（macOS 14.4+）读取合成测试窗口以测量静止画面的重复翻译次数。
- **系统音频受控探针**：参见 [`bench/audio/CaptureProbe/README.md`](bench/audio/CaptureProbe/README.md)。

---

## 开源协议

Patter 源代码采用 **[Mozilla Public License 2.0 (MPL-2.0)](LICENSE)** 协议开源。

> **关于第三方模型权重：** 本仓库及应用安装包不包含任何模型权重。内置列表及自定义模型均由用户在运行时从 Hugging Face 单独下载，并继续受各自上游协议约束（例如 Qwen3-ASR、Voxtral Realtime、Cohere Transcribe 2、Hy-MT3、Qwen3、MossFormer2、CAM++ 与 PaddleOCR-VL 为 Apache-2.0，VibeVoice-ASR、WeSpeaker 与 Silero VAD 为 MIT，TranslateGemma 为 Google Gemma Terms of Use，Sortformer 为 NVIDIA Open Model License）。

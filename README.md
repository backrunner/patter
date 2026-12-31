<div align="center">

<img src="apps/macos/Resources/Assets/Patter.png" alt="Patter App Icon" width="120" height="120" />

# Patter

**Local translation on Mac, iPhone, and iPad.**

[![Platform](https://img.shields.io/badge/macOS-14.2%2B%20%7C%20Apple%20Silicon-066E57?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![iOS](https://img.shields.io/badge/iOS%20%26%20iPadOS-18.4%2B-066E57?style=flat-square&logo=apple&logoColor=white)](apps/ios)
[![Stack](https://img.shields.io/badge/Swift%206.3%20%2B%20Rust%20%2B%20MLX-1F2937?style=flat-square)](#architecture)
[![License: MPL-2.0](https://img.shields.io/badge/License-MPL--2.0-2563EB?style=flat-square)](LICENSE)

**English** · [简体中文](README.zh-CN.md) · [Download for Mac](https://github.com/backrunner/patter/releases/latest) · [Build for iOS](apps/ios)

<br />

<img src="docs/assets/caption-overlay.png" alt="Patter dual-source floating bilingual caption overlay" width="840" />

</div>

---

## Overview

Patter shares its **Swift**, **Rust**, and **MLX** translation architecture across Mac, iPhone, and iPad. The Mac app runs in the menu bar. It translates what you type, select, read in Chrome, see on screen, or hear. One set of models serves all of it, so a webpage and a video's captions share the same memory instead of each needing a translator of its own.

**The Mac app works locally by default.** Speech recognition, OCR, and translation run on your Mac. Audio or text is only sent to another machine if you explicitly configure a paired LAN inference host or custom API endpoint under **Settings → Connections**. Before a third-party service is used, Patter names the host that will receive your text and asks you to confirm. Every translation surface then shows where its text goes.

---

## iPhone and iPad

The [native SwiftUI app](apps/ios) translates typed text, live conversations, photos, and PDFs. Correct individual lines and share a translated image. Import audio or video to generate bilingual subtitles, or open a YouTube link and add a transcript. A personal Gemini API key enables optional transcription of public videos. Practice one line at a time, save your place, and collect words with their original examples. Use Apple's built-in engines, install local models, pair a Patter Mac, or connect your own provider.

Run `make ios-run` on an Apple Silicon Mac with the [iOS build tools](apps/ios#build). iOS 18.4 and later are supported. The Mac download above only contains the desktop app.

## Mac Features

- **Quick Translate** — `⌃⌥D` opens a small window for a word or phrase. Click the pin to keep it open while you work elsewhere. If the input matches your chosen target, Patter switches to the other language for that text without changing your preference. Simplified and Traditional Chinese conversion still works.
- **Voice input** — With a transcription model ready, click the microphone in Translate or Quick Translate. Speak for up to 30 seconds, then click stop to append the words and translate. Patter uses the default microphone and asks before sending audio to another device or online service.
- **Selection & Rewrite** — Press `⌃⌥T` to translate selected text or, with no selection, text or an image on the clipboard. Click **Replace selection** if the original editable selection is still there, or **Insert** to type the translation at an empty caret. Press `⌘↩` for either action. Only **Copy translation** appears when Patter cannot confirm where to write. Press `⌃⌥E` to replace selected text directly.
- **Immersive Webpage Translation** — Recognizes the page's language from its text, skips passages you can already read, and translates what is near the viewport first. Works on selected text and inside input fields as well.
- **Usage** — Tokens by model or provider for any day, week, month or year. Only counts are stored, on this Mac.
- **Multi-Source Live Captions** — Capture one or more audio-producing apps independently via per-process Core Audio taps, follow system audio with pre-capture privacy exclusion rules, transcribe local audio files at 1× speed (no audio capture permission needed), or isolate individual Chrome tabs.
- **Automatic Captions** — One switch starts captions when a video or call plays and stops them after it ends. There is no app list to maintain: a playing video keeps the display awake, and a call opens the microphone.
- **Channel & Speaker Awareness** — Split stereo app audio into independent Left/Right speakers, open 2–8 channel interview recordings as per-channel speaker tracks, or enable optional **Sortformer** 4-speaker diarization with overlap markers.
- **Smart Bilingual & Code-Switching Support** — Per-source language detection keeps mixed-language utterances intact, lets you choose Simplified or Traditional Chinese output, supports **Original Only** mode, and skips translating languages you mark as already understood.
- **Customizable Floating Overlay & Transcripts** — Preview layout, font, size, line count, tint, and opacity live. Supports position locking, click-through mode, auto-hide on silence, right-click source focus, full searchable transcripts, and export to **TXT**, **SRT**, and **WebVTT**.
- **Screen Translation** — Native Vision OCR with region selection (`⌃⌥R`), full-display capture (`⌃⌥F`), and continuous change-aware screen translation that caches static frames.
- **Screenshots, Images & PDFs** — Paste a screenshot with `⌘V` or drop a picture in **Translate**, **Quick Translate** or **Documents**. In Finder, use **Open With → Patter** to open several images and PDFs together. Documents translates the current page first, using embedded PDF text and local Vision OCR or optional PaddleOCR-VL for scans and photos.
- **Chrome Extension (MV3)** — Share Patter's local models with Google Chrome via native messaging for per-tab live captions (even across same-origin tabs), webpage translation, and selected text.
- **LAN Inference Host & Custom Models** — Offload ASR and/or translation to another Apple Silicon Mac over LAN via one-time pairing links, connect OpenAI-compatible `/v1/audio/transcriptions` and `/v1/chat/completions` endpoints, or import pinned MLX Hugging Face snapshots (`owner/model@revision`) with integrity checks and isolated trial loading.
- **Privacy & Power Conscious** — Sessions remain memory-only unless you opt into local SQLite history. Adapts draft refresh under Low Power Mode and switches to sentence-by-sentence display under serious thermal pressure.

---

## Interface

<table>
  <tr>
    <td align="center" width="34%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/quick-panel-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/quick-panel-light.png" />
        <img src="docs/assets/quick-panel-light.png" alt="Menu bar quick panel" width="260" />
      </picture>
      <br />
      <sub><b>Menu Bar Quick Panel</b></sub>
    </td>
    <td align="center" width="66%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/assets/settings-appearance-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/assets/settings-appearance-light.png" />
        <img src="docs/assets/settings-appearance-light.png" alt="Caption appearance settings and live preview" width="560" />
      </picture>
      <br />
      <sub><b>Caption Appearance &amp; Live Preview</b> (adapts to Light &amp; Dark Mode)</sub>
    </td>
  </tr>
</table>

<details>
<summary><b>More screenshots</b> (Models, Connections &amp; LAN Host, Screen Translation)</summary>
<br />

| Model Library | Connections &amp; LAN Host | Screen Translation |
| :---: | :---: | :---: |
| <img src="docs/assets/settings-models.png" alt="Model management" width="280" /> | <img src="docs/assets/settings-connections.png" alt="Connections and LAN host" width="280" /> | <img src="docs/assets/screen-translation.png" alt="Screen translation settings" width="280" /> |

</details>

---

## Getting Started

### Requirements

The desktop app requires a **Mac with Apple Silicon** running **macOS 14.2 or later**.

### Install Patter

1. Download the `arm64.dmg` file from the [latest stable release](https://github.com/backrunner/patter/releases/latest).
2. Open the disk image and drag **Patter** into **Applications**. Launch it from there to enable [automatic updates](docs/auto-updates.md).
3. Open **Settings → Models** to download a translation model. For voice input or live captions, download a transcription model too.

### Build & Run

Building from source also requires the following tools.

- **Rust** toolchain (`cargo`, `rustc`)
- **Xcode** with **Swift 6.3+** and the **Metal Toolchain** component installed

The first build downloads pinned Rust and SwiftPM dependencies and packages the macOS app bundle together with the MLX worker, Rust inference host, Chrome extension, and vector-rendered app icons:

```sh
# Build release bundle into dist/Patter.app
./scripts/build-app release
open dist/Patter.app

# Build & install development bundle into /Applications/Patter (Dev).app
./scripts/build-dev

# Build & verify an ad-hoc arm64 DMG installer into dist/
SIGN_IDENTITY=- make package-dmg

# Clean all Rust, Swift, Xcode, and dist build artifacts
./scripts/clean
```

> Development bundles use ad hoc signing by default (override with `PATTER_SIGN_ID`). For signed/notarized GitHub Releases, Homebrew Tap syncing, and in-app automatic updates, see [macOS DMG Release Pipeline](docs/macos-release.md) and [Automatic Updates](docs/auto-updates.md).

### Quick Workflow

1. **Download Models** — Open **Settings → Models**. For **Translation** and **Transcription**, choose a model, then a format, and click **Download and Use**. Patter switches to it when it is ready.
2. **Translate Text** — Press `⌃⌥D` and type, or select text anywhere and press `⌃⌥T`.
3. **Choose Audio Sources** — Turn on **Automatic Captions** to caption whichever video or call plays next, or select one or more playing apps, toggle **System Audio** (respecting your exclusion list in **Settings → Privacy**), or open a local audio file.
4. **Start Captions** — Pick a target language (or **Original Only**) and click **Start Captions**. Automatic captions need no click.
   - **Left-click** the menu bar icon for the quick panel (quick translate, selection and screen translation, automatic captions, start/stop, system audio, language, layout, font size, click-through, lock position, screen translation, transcripts, settings `⌘,`).
   - **Right-click / Control-click** the menu bar icon for the classic menu (automatic captions, transcript window, screen translation, restore overlay pointer interaction, stop all capture).

### Automatic Captions

Turn on **Automatic captions** in the quick panel, in **Live Captions**, or in the menu bar icon's right-click menu. While Patter is running, captions follow what plays:

- **Videos and calls start them, in browsers, players and meeting apps.** A video counts when it keeps the display awake. A call counts when the app also uses the microphone. Nothing covers the screen until there are words to show. FaceTime calls are not recognized, because a macOS service plays their sound.
- **A pause of up to 30 seconds keeps them.** After that, they end by themselves.
- **Stop applies to what is playing now.** The next video or call starts captions again. To caption other sound that is already playing, click **Start Captions** with no source selected.
- **Music, games and sound without a video do not start them.** Dedicated music players (by macOS app category and built-in list) and audio-only playback in video players are ignored automatically. When **Skip music** is on (the default), Patter also uses macOS SoundAnalysis on automatic captures to skip songs and instrumental music (such as music videos in a browser) while keeping narration over background music.
- **Process & app rules and blacklists.** Under **Live Captions → Automatic captions**, add apps or process names to **Blacklist…** (`Never`) to skip automatic captions while keeping manual capture available, or to **Always…** (such as a podcast player) to start whenever they play sound. You can also blacklist the active automatic app in one click from the quick panel or overlay context menu. Apps and processes excluded under **Settings → Privacy** are never captured in any mode.

### Chrome Extension

1. Open **Settings → Connections** and enable the **Chrome Extension** bridge.
2. Click **Reveal in Finder** to locate the bundled MV3 extension folder.
3. Open `chrome://extensions`, enable **Developer mode**, click **Load unpacked**, and select that folder.
4. Use the toolbar popup, the right-click menu or a shortcut on any page.

| Shortcut | Action |
| :--- | :--- |
| `⌥A` | Translate this page, or show the original |
| `⌥S` | Translate the selected text in a bubble |
| `⌥D` | Replace the selected text in an input, text area or editor |

Change these at `chrome://extensions/shortcuts`.

Bilingual mode adds the translation below each original passage as you scroll, including headings, lists, tables and newly loaded paragraphs, and continues when a site changes pages without reloading. The translation can be plain, muted, underlined or marked with a side line. Inline code and key names appear verbatim. It reads the tab’s top-level document and leaves alone text already in your language, numbers, addresses, forms, editors, code blocks, navigation, hidden content and translation opt-outs.

**Always translate…** opens pages in that language translated. Chrome asks for access to all sites first, because Patter has to read a page to recognize its language. Exclude individual sites in the same popup. Without this option, the extension can read a page only after you click it or use a shortcut.

When a player enables its standard captions or subtitles, Patter hides its own inline or fullscreen captions and continues transcribing and translating. Turn off the player’s CC to resume Patter captions. For custom players, cross-origin embeds or burned-in subtitles, turn off **Show captions on page** in the popup. Capturing the entire Chrome process from the desktop app and capturing tab audio from the extension are mutually exclusive. Starting captions in a tab takes over from an automatic capture of Chrome.

### Finding translation in the context menu

Select text and look under **Services → Translate with Patter** in the context menu or the app's menu. For pictures in Finder, use **Translate Image with Patter**. Enable the services under **System Settings → Keyboard → Keyboard Shortcuts → Services**.

Some apps use their own menus. In **Translate**, turn on **Show a Translate button after selecting text** (off by default). In apps that expose the selection range, a button appears after a drag or double-click. Patter reads the words when you click it. You can also press `⌃⌥T`. For text you can't select, press `⌃⌥R` and draw a rectangle around it.

The Chrome extension adds context menu actions for selected text and pictures. If a page restricts extensions but Chrome provides the selected text, the result opens in a separate window. If the site limits image access, click **Translate visible part** to capture the current tab and crop it locally to the image before OCR. For obscured images, paste a copy into Patter or use region translation.

### Shortcuts

Every global and in-window shortcut can be changed or removed under **Settings → Shortcuts**; Chrome extension shortcuts are synced from Chrome once it connects and edited at `chrome://extensions/shortcuts`. Global shortcuts are on by default.

Patter warns you when a shortcut is already used by another Patter action, by macOS, by a common command such as Copy, or by a running app, and offers free keys instead. macOS does not reveal every app's shortcuts, so a clash can still go unnoticed. The global defaults below match those of the window managers Rectangle and Magnet.

| Shortcut | Scope | Action |
| :--- | :--- | :--- |
| `⌃⌥D` | Global | Open quick translate |
| `⌃⌥T` | Global | Translate a selection, or text or an image on the clipboard |
| `⌃⌥E` | Global | Replace selected text with its translation |
| `⌃⌥R` | Global | Region capture &amp; translate |
| `⌃⌥F` | Global | Translate display under cursor |
| `⇧⌘C` | Translate / Quick Translate | Copy translation |
| `⌘↩` | Translate / Quick Translate / Captions / Screen | Replace a selection or insert the translation, start or stop captions, or select a region |
| `⌘←` / `⌘→` | Documents | Previous / next PDF page |

### System Permissions

Request access as needed under **Settings → Privacy** in Patter. The development build appears as **Patter (Dev)** in System Settings.

- **Screen translation** requires screen recording. If Patter is missing from Screen & System Audio Recording, click **+** below the list to add it. Use **Show in Finder** to locate the running copy.
- **Live captions for apps** request system audio access the first time you listen to an app. System Audio Recording Only is enough for captions.
- **Reading and replacing selected text** requires access to the source app. On macOS 27.3 or later, click **Allow…**, then click **+** in **System & App Protection Override**. Choose Patter under **Recently Requested** and select the apps to translate from. Earlier versions call this pane **Device Control and Data Access** or **Accessibility**.

Patter never reads password fields. Some apps do not expose their selection. For those Patter uses Copy or Paste for a moment and then restores your clipboard.

### Third-Party Models

Add OpenAI, Google Gemini, DeepSeek, OpenRouter, Alibaba Qwen, Ollama, LM Studio or any OpenAI-compatible service under **Settings → Models**: open Translation or Transcription, switch to **Online**, pick the service, enter its key and choose a model from the list it returns. Patter tries the model once before switching to it, and you can go back to a model on this Mac at any time. Patter sends short passages together, runs several requests at once, turns off reasoning where the service allows it, slows down when it is rate limited, and streams longer results. The API key is stored in the Keychain.

**Usage** shows the tokens each service reports. Local models and services that report none are estimated from the text and marked with ≈.

---

## Models

Built-in models are downloaded on demand to `~/Library/Application Support/Patter/Models` with pinned commits and SHA-256 verification. The recommended default 4-bit pair (`Qwen3-ASR-0.6B-4bit` + `Hy-MT3-1.8B-MLX-4bit`) totals **~1.76 GB**.

| Role | Model Family | Quantizations &amp; Size | Notes | Upstream License |
| :--- | :--- | :--- | :--- | :--- |
| **ASR** *(lightweight)* | `Qwen3-ASR-0.6B` | `4-bit` (~713 MB) · `8-bit` (~1.01 GB) | Fast local multilingual transcription (30 languages) | Apache-2.0 |
| **ASR** *(high accuracy)* | `Qwen3-ASR-1.7B` | `4-bit` (~1.61 GB) · `8-bit` (~2.47 GB) | Higher capacity ASR for accents &amp; code-switching | Apache-2.0 |
| **ASR** *(native streaming)* | `Voxtral-Mini-4B-Realtime` | `4-bit` (~3.15 GB) · `FP16` (~8.89 GB) | Native streaming encoder + sliding-window decoder (13 languages) | Apache-2.0 |
| **ASR** *(flagship multilingual)* | `VibeVoice-ASR` / `Streaming-7B` | `4-bit` (~5.72 GB) · `8-bit` (~9.53 GB) · `BF16` (~16.67 GB) | Large-capacity streaming (10 langs) &amp; long-form (50+ langs) ASR | MIT |
| **ASR** | `Cohere Transcribe 2 Nano` | `8-bit` (~567 MB) | Local MLX, 14 languages, verbatim or clean transcription | Apache-2.0 |
| **ASR** | `Cohere Transcribe 2` | `6-bit` (~2.10 GB) | Higher-capacity MLX transcription with optional word timing | Apache-2.0 |
| **Translation** *(recommended)* | `Hy-MT3-1.8B` | `4-bit` (~1.04 GB) · `8-bit` (~1.91 GB) | Dedicated 102-language translator with fused MLX kernels &amp; batched decode | Apache-2.0 |
| **Translation** *(high accuracy)* | `Hy-MT3-7B` | `4-bit` (~4.36 GB) · `8-bit` (~7.99 GB) | Flagship 102-language translator (auto-pairs with 1.8B live draft on ≥24 GB Macs) | Apache-2.0 |
| **Translation** *(dedicated MT)* | `TranslateGemma-4B-IT` | `4-bit` (~2.22 GB) · `8-bit` (~4.16 GB) | Google's dedicated 55+ language Gemma 3 translator (`zh-Hans` / `zh-Hant` native) | Gemma Terms of Use |
| **Translation** *(general LLM)* | `Qwen3-1.7B` | `4-bit` (~984 MB) · `8-bit` (~1.84 GB) | Lightweight Qwen3 general alternative (non-thinking mode) | Apache-2.0 |
| **Translation** *(general LLM)* | `Qwen3-4B-Instruct-2507` | `4-bit` (~2.28 GB) · `8-bit` (~4.29 GB) | Higher-capacity Qwen3 general alternative | Apache-2.0 |
| **Diarization** *(optional)* | `diar_streaming_sortformer_4spk-v2.1-fp16` | `FP16` (~236 MB) | Up to 4 speakers + overlap markers | NVIDIA Open Model |
| **Separation** *(optional)* | `MossFormer2-SS-16K` / `MossFormer2-SS-3SPK-8K` | `FP32` (~223 / 224 MB) | Overlapping speech separation (2–4 speakers) | Apache-2.0 |
| **Voiceprint** *(optional)* | `WeSpeaker-ResNet34-LM` / `CAM++-ZH-EN-16K` | `FP16` (~26.5 MB / ~14 MB) | Multilingual / bilingual speaker refinement &amp; persistent IDs | MIT / Apache-2.0 |
| **Speech Gate** *(optional)* | `Silero VAD` | ~2.2 MB | Filters non-speech audio before ASR | MIT |
| **Image OCR** *(optional)* | `PaddleOCR-VL-1.8` | `8-bit` (~1.1 GB) | Reads scanned PDFs, photos and image files | Apache-2.0 |

After selecting either Cohere model, open **Settings → Languages** to choose automatic detection or a spoken language, enable clean transcription, or save word timestamps for WebVTT. Local MLX generates successive drafts from the available audio. Word alignment runs on final captions only. Speaker turns retain segment timing.

### Importing Custom Hugging Face Models

In **Settings → Models → Translation** or **Transcription**, choose **Add from Hugging Face…** and enter a Hugging Face repo ID, model URL, pinned `owner/model@revision`, or `/tree/` URL. Patter inspects the model architecture, weight shards, tokenizer, and digests, downloads and verifies files, and trial-loads the snapshot in an isolated MLX worker before adding it to your library. Unquantized BF16/FP16 checkpoints can also be quantized to 4-bit MLX locally on your Mac. Read tokens for gated repositories stay in memory only. Dedicated translation models such as **Hy-MT3** and **Google TranslateGemma** (`4B` / `12B` / `27B`) are recommended first; general models starting from **Qwen3** are supported with non-thinking mode enabled automatically.

---

## Architecture

```mermaid
flowchart LR
    subgraph Capture["Input Sources"]
        CA["Core Audio Taps<br/>(Per-App / System / Files)"]
        CR["Chrome MV3 Extension<br/>(Tab Audio & Page Text)"]
        SC["ScreenCaptureKit +<br/>Vision OCR / AX Selection"]
        IMG["PDF & image files<br/>Vision layout, PDF text + PaddleOCR-VL"]
    end

    subgraph Core["Rust Core (patter-core)"]
        SCHED["Per-Source Rings, Clocks,<br/>Policy, VAD & Scheduling"]
    end

    subgraph Infer["Inference (Local MLX or Paired LAN Host)"]
        MLX["MLX Swift Worker<br/>(ASR · Diarization · VAD · MT · OCR)"]
        HOST["patter-host (Rust TLS/HTTP)<br/>or OpenAI-Compatible API"]
    end

    subgraph UI["macOS App (SwiftUI / AppKit)"]
        OUT["Floating Overlay · Transcripts ·<br/>Screen Layer · Page Injection"]
    end

    CA --> SCHED
    CR --> SCHED
    SCHED --> MLX
    SCHED -. Optional Remote .-> HOST
    SC --> MLX
    IMG --> MLX
    SC -. Optional Remote .-> HOST
    MLX --> OUT
    HOST --> OUT
```

### Repository Layout

| Path | Language | Responsibility |
| :--- | :--- | :--- |
| [`apps/ios`](apps/ios) | SwiftUI, Swift, Objective-C++ | iPhone and iPad translation, conversation, video practice, and vocabulary |
| [`apps/macos`](apps/macos) | Swift (AppKit / SwiftUI) | Organized by domain (`App`, `Captions`, `Inference`, `Models`, `Screen`, `Documents`, `Translate`, `Usage`, `Browser`, `Transcript`, `Settings`, `Updates`, `Benchmarks`) |
| [`packages/CaptureKit`](packages/CaptureKit) | Swift + Core Audio | Process audio enumeration, hardware/virtual audio inputs, private Core Audio taps, bounded ring buffers |
| [`packages/LanguageKit`](packages/LanguageKit) | Swift | Target language normalization, Simplified/Traditional Chinese conversion, skip-translation logic |
| [`packages/MLXRuntime`](packages/MLXRuntime) | Swift + MLX | Isolated `patter-mlx-worker` (`Core`, `ASR`, `Translation`, `Audio`, `OCR`), `models.json`, and worker scripts |
| [`crates/patter-core`](crates/patter-core) | Rust | C-ABI core engine: session state machine, source policy, segmentation, scheduling |
| [`crates/patter-host`](crates/patter-host) | Rust | TLS/HTTP LAN inference host with one-time pairing and OpenAI-compatible routes |
| [`extensions/chrome`](extensions/chrome) | JavaScript (MV3) | Page language detection and translation, selection bubble, tab audio capture, and native messaging bridge |
| [`scripts`](scripts) | Shell / Swift / Python | App bundler (`build-app`), Dev installer (`build-dev`), release/notarization/DMG pipeline (`release/`), artifact cleaner (`clean`), and icon renderer (`render-icon`) |
| [`bench`](bench) | Python / Swift | Categorized benchmarks (`audio/`, `translation/`, `session/`, `ui/`, `lib/`) |

---

## Verification & Benchmarks

Build the release app bundle before running the Swift application tests and end-to-end benchmarks (model replay benchmarks require the corresponding local models to be installed):

```sh
# Rust unit tests & lints
cargo test --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings

# Swift packages & macOS app tests
swift test -c release --package-path packages/CaptureKit
swift test -c release -Xlinker "-L$PWD/target/release"

# Chrome extension (the browser tests need Playwright Core and Chrome for Testing)
node --test extensions/tests/language.test.cjs
node extensions/tests/chrome-translation.cjs
node extensions/tests/chrome-smoke.cjs

# End-to-end benchmarks
./bench/audio/replay-smoke
./bench/audio/live-files
# Compare the optimized and reference paths with a local Cohere checkpoint and audio clip.
./bench/audio/cohere-mlx --worker dist/Patter.app/Contents/Helpers/patter-mlx-worker --asr "$COHERE_MODEL" --repeat 10 "$AUDIO_FILE"
./bench/ui/screen-image
./bench/session/long-session --smoke
./bench/translation/hy-mt3-bench
```

Additional probes:

- **2-hour stability soak**: `./bench/session/long-session --hours 2 --output /tmp/patter-two-hour` validates dual-source isolation, idle worker unloading, memory trends, and independent track cancellation in real time.
- **Screen static-frame caching**: `./bench/ui/screen-image dist/Patter.app --test-window 61` (macOS 14.4+) measures repeated translation counts on static frames using a synthetic test window.
- **Controlled system audio probe**: see [`bench/audio/CaptureProbe/README.md`](bench/audio/CaptureProbe/README.md).

---

## License

Patter's source code is licensed under the **[Mozilla Public License 2.0 (MPL-2.0)](LICENSE)**.

> **Note on ML Models:** Patter does not bundle model weights in this repository or its app bundle. Pre-configured and custom models are downloaded separately from Hugging Face at runtime and remain subject to their respective upstream licenses (for example, Apache-2.0 for Qwen3-ASR, Voxtral Realtime, Cohere Transcribe 2, Hy-MT3, Qwen3, MossFormer2, CAM++, and PaddleOCR-VL, MIT for VibeVoice-ASR, WeSpeaker, and Silero VAD, Google Gemma Terms of Use for TranslateGemma, and NVIDIA Open Model License for Sortformer).

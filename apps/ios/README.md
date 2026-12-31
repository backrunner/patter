# Patter for iPhone and iPad

[简体中文](README.zh-CN.md) · [Patter](../../README.md)

Patter has four workspaces. **Translate** handles text, dictation, camera, Photos, images from the clipboard and PDF pages. **Conversation** follows both sides of a conversation. **Video** turns speech or timed text into bilingual subtitles for shadowing. **Words** keeps vocabulary, examples, notes and the next review date on the device.

The app targets iOS and iPadOS 18.4 or later. It uses SwiftUI and system controls, with Liquid Glass on 26 and later. English and Simplified Chinese are available for the interface.

<p align="center">
  <img src="../../docs/assets/ios-translate.png" width="23%" alt="Text translation using a paired Mac" />
  <img src="../../docs/assets/ios-photo.png" width="23%" alt="Japanese menu with translated rows and prices" />
  <img src="../../docs/assets/ios-shadowing.png" width="23%" alt="Shadowing a line from a local video" />
  <img src="../../docs/assets/ios-words.png" width="23%" alt="Picking a word and keeping the example sentence" />
</p>

These simulator captures use a synthetic menu, synthesized speech and a local Mac running Qwen3-ASR and Hy-MT3. Results can vary by model.

## Build

Run the following from the repository root on an Apple Silicon Mac. Use a full Xcode installation with an iOS simulator and the Metal toolchain. The project was tested with Xcode 27.2. Install Rust with rustup and have Python 3 available.

```sh
brew install xcodegen
rustup target add aarch64-apple-ios-sim aarch64-apple-ios
# If the Metal compiler is missing
xcodebuild -downloadComponent MetalToolchain

make ios-prepare
open apps/ios/Patter.xcodeproj
```

`project.yml` is the source for XcodeGen. Regenerate the project after adding files. The preparation script also verifies the pinned sherpa-onnx and ONNX Runtime archive and installs the same Swift package pins as the Mac worker. The first build needs network access to fetch dependencies. No model weights or API keys are needed to build.

```sh
make ios-build                      # Native simulator architecture
make ios-run                        # Install and launch on a booted or available iPhone
make ios-preview                    # Package the simulator build and sample media, requires FFmpeg
PATTER_SIMULATOR="UDID" scripts/ios run
CONFIGURATION=Release scripts/ios device CODE_SIGNING_ALLOWED=NO
```

To share a local preview, use `make ios-preview` on Apple Silicon. It creates `dist/Patter-iOS/Patter-Simulator-arm64.zip` and a SHA-256 checksum. Unzip and drag `Patter.app` into a running iOS simulator. The archive includes a synthetic menu, speech, video and subtitles. Configure translation as described below. Installing on an iPhone requires a separately signed device build.

Replace `UDID` with the identifier from `xcrun simctl list devices available`. Products go under `.build/patter-ios/Xcode/Build/Products`. An unsigned device build verifies compilation and linking. To install on your iPhone, choose a development team and an available bundle identifier in Xcode, select the phone and run the Patter scheme. For a persistent override, set the values in `project.yml` before regenerating.

**Optional iCloud settings sync.** The default build requires no CloudKit capability. To enable it, provision `iCloud.app.patter.ios` or update the container in `Patter-iCloud.entitlements` to your own, set `PATTER_ICLOUD=YES` on the app target and use a matching provisioning profile. Before distribution, deploy the `PatterConnections` schema with the encrypted `settings` field. Sync is opt-in inside Settings. It covers shared provider settings and their API keys, excluding the YouTube transcription key. Mac pairing tokens, media, translations, history and vocabulary stay out of the record. Conflicting changes require a choice on the device.

## Choosing engines

| Task | Default | Other options |
| --- | --- | --- |
| Translation | Apple Translate | Hy-MT3 on MLX, a paired Mac, a shared or dedicated model endpoint |
| Speech | On-device Apple Speech | Whisper Base or SenseVoice Small on ONNX, Qwen3-ASR on MLX, a paired Mac, a transcription endpoint |
| Text in images | Apple Vision | PP-OCR v6 Small, Qwen-OCR, Jina OCR or a vision model |
| Full image translation | Explicit action | Shared or dedicated vision model |

On a **physical device**, prepare Apple translation language packs as prompted. On-device speech availability depends on the locale and installed resources. For offline models, open Settings → Offline models, download a model and select its engine. Downloads are verified against the file manifest. Large MLX models require sufficient free memory and a supported GPU. A desktop model that fits on a Mac may be too large for a phone.

In the **simulator**, use a paired Mac or a configured model endpoint for translation between languages. Apple translation and embedded MLX inference are unavailable there. Vision, PP-OCR and the ONNX speech models can run in the simulator. The camera button offers Photos when the camera is unavailable.

For an offline example with no setup, drag `Samples/library.png` from the preview into the simulator. Choose Simplified Chinese → Traditional Chinese on Translate and enter `图书馆公告` to see the script conversion. Open the same notice from Photos. The image view reverses the language pair once, so the Traditional Chinese notice gets Simplified Chinese labels.

To pair, start Patter sharing on the Mac with text and/or audio allowed. Open a fresh `patter-pair` invitation on iOS or scan the code in Settings → Pair a Mac. Review the address, connect and save. The Mac must remain reachable. A Mac that only accepts text can translate OCR output from Vision without receiving the photo.

For images with positioned text, double-tap to zoom, tap a line for details or open Lines to read names alongside prices. Share the text or the entire translated image. Patter renders a PNG with the visible translation labels, up to 3,072 pixels on the long edge, without copying the source location metadata. The photo itself can still contain sensitive information.

Tap a line in Overlay or Lines and choose **Edit** to correct the recognized text, change its translation or translate just that line again. Editing a label preserves the geometry of the image and any separately detected price. To edit the price, tap its box in Overlay. Share your changes before leaving the page, switching PDF pages or recognizing the image again.

In Conversation, tap the speaker’s language to begin listening. When the other person takes a turn, stop recording and tap their language. Face-to-face mode rotates the upper half of the display so the person opposite you can read it.

<p align="center">
  <img src="../../docs/assets/ios-conversation.png" width="25%" alt="Two speaking directions on a small iPhone in dark mode" />
  <img src="../../docs/assets/ios-ipad.png" width="68%" alt="Video and shadowing controls side by side on iPad in dark mode" />
</p>

## From a video to a word

1. In Video, set the spoken and reading languages. Choose a video from Photos or a local audio/video file. Patter reads speech segments from the audio track. You can stop, retain completed lines and resume in the same session.
2. For YouTube, open a video link. Paste a timestamped transcript, import SRT or WebVTT, or attach your own matching media file for speech recognition. You can paste lines such as `0:07 Which train is this?`. The [official iframe](https://developers.google.com/youtube/iframe_api_reference) provides playback and timing. A public URL alone does not provide [permission to download captions](https://developers.google.com/youtube/v3/docs/captions/download). Patter does not extract audio from the player. If playback fails, reload the player or open the selected line in YouTube. Your subtitles remain available for practice.

   **Optional link transcription.** Configure your own Gemini API key in Settings → YouTube transcription. Open a public video without a transcript and tap Transcribe with Gemini. After consent, Patter sends the canonical video URL and source language to the [Gemini video API](https://ai.google.dev/gemini-api/docs/video-understanding#youtube) with [interaction storage disabled](https://ai.google.dev/gemini-api/docs/interactions). The selected translation engine then translates the returned cues. Google’s availability, quotas, data policies and pricing apply. Unlisted and private videos need a transcript or your own media file. Long videos may exceed the model’s output or timeout limits. Check the estimated times and text before relying on them. This key is excluded from configuration transfer and cloud sync.

3. Tap a subtitle to replay it. With only a transcript, Patter reads the sentence aloud. Use playback speed, repeat or pause at the end of a sentence. YouTube supplies the available speeds and may require you to tap Play inside the player first. In Practice, record a take, listen back and compare the recognized words. The comparison flags missed words and does not grade pronunciation. Changing lines discards the take.
4. Choose **More → Save practice** to keep the subtitles and current line on this device. Save again to update that practice. Open it under **Video → Saved practice** to resume without sending the text or audio to a model again. For YouTube, opening a saved link loads the player. For local media, use **More → Attach media** to pick the original file without transcribing it again.
5. Tap the bookmark in a translation or subtitle. Choose the source or target language, select a word, or edit the phrase. Save its translation, example and notes. Remembered words return after 1, 3, 7, 14, 30, 60 and 120 days. Missed words return after 10 minutes. Search or filter Words before exporting a CSV.

**Correct a subtitle** by pressing and holding it or choosing **More → Edit current line**. Edit the original, change the translation or request a fresh translation. Applying the change keeps the timing intact and updates shadowing, word selection and subtitle exports. Save the practice again to keep your edits for later.

Unsaved practice ends when the app exits. Saved practice includes the title, language pair, text, timestamps, selected line and optional YouTube ID. It contains no media, local file paths or voice recordings. Delete a practice in Video or clear them all under Privacy. Files selected in Photos use a temporary, protected copy. Local files from Files are opened in place.

## Privacy and shared code

The app starts with local providers and history recording off. Save individual favorites, words or practice explicitly. Connection settings are stored in Keychain. Before sending text, whole photos, microphone input or audio from files to a provider, Patter asks for each payload type and server origin. Grants end on backgrounding and can be revoked in Settings. Opening YouTube loads a network player. Model downloads contact their respective hosts.

Transfer & sync accepts encrypted Tabitomo v1 `.ttconfig` files and configuration QR codes. Review the destinations before importing. Keep exported files, codes and their passwords private. Local engine choices are mapped to the supported iOS engines. App data, local file paths, private Mac credentials and travel features are outside this transfer.

The iOS target links [patter-core](../../crates/patter-core) for speech segmentation, [LanguageKit](../../packages/LanguageKit) and the [MLX runtime](../../packages/MLXRuntime). It shares the Mac endpoint client, model definitions and transfers, screen text geometry, PDF renderer, caption resampler, transcript export and brand assets. SwiftUI owns the iOS screens and lifecycle. Only the embedded YouTube player uses WebKit. The Objective-C++ bridge wraps the mobile ONNX engines.

## Verification

```sh
make ios-test
# Optional synthetic speech, image, caption and video fixtures
brew install ffmpeg
scripts/ios-fixtures --models
scripts/ios test -parallel-testing-enabled NO
# Optional integration with actual Patter models installed on this Mac
scripts/ios-paired-test
scripts/ios-paired-test --download --youtube
# Full suite on a small screen with dark appearance
scripts/ios-paired-test --full --download --youtube --dark --device-type iPhone-SE-3rd-generation
# Check an earlier runtime if installed
scripts/ios-paired-test --runtime 26.5 --device-type iPhone-17
```

By default, `make ios-test` creates a clean simulator and removes it when the suite finishes. Setting `PATTER_SIMULATOR` explicitly runs the tests on that simulator, including interactions with its settings and vocabulary. Use a disposable device for tests. `make ios-run` keeps the installed app and its data.

`scripts/ios-fixtures` uses macOS speech synthesis, local fonts and FFmpeg. `--models` downloads and verifies Whisper, SenseVoice and PP-OCR test weights under `.build/patter-ios/models-check`. When a sibling Tabitomo checkout has its core dependencies installed, a synthetic configuration also tests import compatibility.

The paired suite expects `qwen3-asr-17b` and `hy-mt3-18b-4bit` under `~/Library/Application Support/Patter/Models` or `--models PATH`. It uses a disposable simulator, loopback server, temporary host identity and synthetic inputs. `--download` exercises resumable model transfer. `--youtube` checks real iframe readiness and translation of supplied captions without starting the video. Tests with missing prerequisites skip explicitly. XCTest screenshots are attached to the result bundle.

Before shipping, check camera permissions and orientation, actual microphone input and interruptions, shadow recording and playback, Apple language-pack prompts, on-device MLX memory pressure and signed pairing over the local network. For a CloudKit build, check sync and conflict handling with provisioned devices.

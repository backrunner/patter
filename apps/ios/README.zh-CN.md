# Patter · iPhone 与 iPad

[English](README.md) · [Patter 首页](../../README.zh-CN.md)

Patter 的四个入口是翻译、对话、视频和单词本。应用使用原生 SwiftUI，支持 iOS 和 iPadOS 18.4 及以上系统。iOS 26 起，导航、操作栏和按钮使用 Liquid Glass。

<p align="center">
  <img src="../../docs/assets/ios-translate.png" width="23%" alt="英译中" />
  <img src="../../docs/assets/ios-photo.png" width="23%" alt="日文菜单逐行对照" />
  <img src="../../docs/assets/ios-shadowing.png" width="23%" alt="录音跟读" />
  <img src="../../docs/assets/ios-words.png" width="23%" alt="选词并保留例句" />
</p>

截图使用合成菜单和合成语音，配对的 Mac 运行 Qwen3-ASR 和 Hy-MT3。不同模型的翻译结果会有差异。

## 开始使用

在 Apple Silicon Mac 上安装完整 Xcode、iOS 模拟器、Rust 和 XcodeGen。首次构建需要联网下载依赖。在仓库根目录运行以下命令。

```sh
brew install xcodegen
rustup target add aarch64-apple-ios-sim aarch64-apple-ios
make ios-run
```

如果缺少 Metal 编译器，运行 `xcodebuild -downloadComponent MetalToolchain`。要安装到自己的 iPhone，运行 `make ios-prepare` 后打开 `apps/ios/Patter.xcodeproj`，选择开发团队、可用的 Bundle ID 和设备。工程由 `project.yml` 生成。更多构建选项见[开发说明](README.md#build)。

安装 FFmpeg 后，可以运行 `make ios-preview` 生成模拟器预览包 `dist/Patter-iOS/Patter-Simulator-arm64.zip` 和 SHA-256 校验文件。解压后把 `Patter.app` 拖进正在运行的模拟器。包内的 `Samples` 提供合成菜单、语音、视频和字幕，试用步骤见 `README.zh-CN.txt`。

- **真机**默认使用 Apple 翻译、本地听写和 Vision 识图。按系统提示准备语言包。可在「设置 → 离线模型」安装语音识别、文字翻译和 OCR 模型。MLX 模型需要足够的可用内存。
- **模拟器**可以用 Vision、PP-OCR、Whisper 和 SenseVoice。跨语言翻译请配对 Mac 或配置翻译服务。模拟器无法验证相机、Apple 翻译或端侧 MLX 推理。
- **配对 Mac** 时，在 Mac 版 Patter 开启共享，选择允许的能力并生成邀请。在 iOS「设置 → 配对 Mac」扫码、选择二维码截图或打开配对链接。核对主机与指纹后点「配对」，验证成功后点「完成」。

**无需配置的试用方式**是把预览包内的 `Samples/library.png` 拖进模拟器相册。在「翻译」选择中文 → 繁體中文，输入「图书馆公告」查看本机转换。点相册选择刚才的图片，图片页会自动反转语言，识别公告并在原图上显示简体字。

## 翻译和对话

在「翻译」选择原文和译文语言。输入或粘贴后稍停即可翻译。点麦克风可听写。结果支持复制、朗读、收藏、放大和选词。

拍照、从相册选择图片，或从「更多」打开图片和 PDF。图片翻译会临时对调两种语言。例如文字设置为中文译日语时，拍下日文菜单会译成中文。切换原图和译文可检查位置，双击放大，点按一行查看详情。逐行模式方便阅读菜单和价格。选用整图翻译需要配置视觉模型。

在原图对照或逐行模式中，点一行再选「校对」，可以修改识别文字和译文，也可选择「重新翻译本句」。修改会更新当前页面和分享内容。菜名和价格被识别为两个框时，校对菜名会保留价格，点原图中的价格可单独修改。翻页、重新识别或离开前请先分享需要保留的内容。

识别到文字位置时，点分享可选「译文图片」或「译文文字」。图片导出为完整的 PNG，长边最多 3072 像素，不复制源文件中的地理位置。分享前请检查照片画面是否含有隐私信息。

在「对话」点说话一方的语言，停顿时会生成译文。换人时停止当前录音，再点另一方的语言。面对面模式会旋转其中一侧的文字。

<p align="center">
  <img src="../../docs/assets/ios-conversation.png" width="25%" alt="小屏 iPhone 上的双向对话和两个语言按钮" />
  <img src="../../docs/assets/ios-ipad.png" width="68%" alt="iPad 横屏深色模式下，原视频与跟读区并排显示" />
</p>

## 从视频练到单词

1. 在「视频」选择语音和译文语言。导入自己的音视频可转写并翻译。只想看现有字幕时，可以导入 SRT、WebVTT 或粘贴带时间戳的文本，例如 `0:07 Which train is this?`。
2. 打开 YouTube 链接后，可添加字幕、关联自己的原文件进行转写，或用自己的 Gemini API 密钥处理公开视频。播放使用[官方播放器](https://developers.google.com/youtube/iframe_api_reference)。Patter 不会从播放器提取音频。内嵌播放中断时，可以重新载入，或从当前句跳到 YouTube。已有字幕仍可用于跟读。
3. 点字幕跳到该句。可变速、单句循环、句末暂停或隐藏译文。YouTube 的可选倍速由播放器提供，部分视频需要先在画面里点播放。「跟读」支持录音、回听和对照，标出可能漏读的词。切换句子会清除录音。识别结果不能作为发音评分。
4. 在「更多 → 保存练习」保存双语字幕和当前位置。再次保存会更新进度。在视频页打开已保存的练习即可继续。YouTube 会重新加载播放器。本地媒体可以从「更多 → 关联音视频」重新选择，无需再次转写。也可以直接导出字幕。
5. 点译文或字幕旁的书签，选取原文或译文中的词，保留双语例句和笔记。单词本支持朗读、搜索、按语言筛选、间隔复习和 CSV 导出。

**校对字幕**时，长按字幕选择「校对字幕」，或在跟读时选择「更多 → 校对当前句」。可以修改原文、译文，或单独重译这一句。时间轴不会变化。点「应用」后，跟读、选词和导出都使用新内容。要在下次打开时继续使用，请再次保存练习。

**公开链接转写**默认关闭。在「设置 → YouTube 转写」配置密钥，打开公开视频后主动选择「用 Gemini 转写」。确认后，Patter 将视频链接和原文语言发给 [Gemini 视频接口](https://ai.google.dev/gemini-api/docs/video-understanding#youtube)，再用当前文字引擎翻译字幕。服务可能收费，长视频可能超时，时间戳需要核对。私密或不公开列出的视频请使用自己的字幕或媒体文件。

## 数据与验证

翻译历史默认关闭。单词、收藏和主动保存的练习保存在本机，可分别清空。练习只保留标题、语言、字幕、时间、进度和可选的 YouTube 视频 ID。切到后台后，发送文字、图片、录音、导入的音频和视频链接的临时授权会失效。

迁移支持 Tabitomo v1 加密配置文件和配置二维码。导入前请核对将接收内容的服务。可选的 iCloud 配置同步需要额外签名权限。Gemini 专用密钥和 Mac 配对凭据不参与迁移或同步。

`make ios-test` 默认创建一次性模拟器，测试结束后自动删除。显式指定 `PATTER_SIMULATOR` 时，测试会在指定模拟器上操作设置和单词本，请选用测试设备。日常试用可运行 `make ios-run`，保留应用数据。

另有[合成素材、真实模型和配对测试](README.md#verification)。发布前仍需在真机验收相机、麦克风、系统语言包、设备内存与实际网络环境。

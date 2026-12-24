import SwiftUI

// What the model settings say about each task, model and format.

enum ModelText {
    static func title(_ kind: String) -> String {
        switch kind {
        case "asr": l("Transcription", "听写")
        case "mt": l("Translation", "翻译")
        case "vad": l("Ignore music and noise", "忽略音乐和噪声")
        case "separation": l("Two people talking at once", "两人同时说话")
        case "separation3": l("Three or four people at once", "三到四人同时说话")
        case "voiceprint": l("Remember voices", "记住声音")
        case "ocr": l("Read images more accurately", "更准确地识别图片")
        default: l("Tell speakers apart", "区分说话人")
        }
    }

    static func purpose(_ kind: String) -> String {
        switch kind {
        case "asr": l("Turns speech into text for captions.", "把语音转成文字，用于生成字幕。")
        case "mt": l("Translates what you type, web pages, the screen and captions.", "翻译输入的文字、网页、屏幕内容和字幕。")
        case "vad": l("Keeps them from being captioned as speech.", "避免把它们误写成字幕。")
        case "separation": l("Captions both voices when they overlap.", "声音重叠时，为两个人分别生成字幕。")
        case "separation3": l("Used only while three or more voices overlap.", "仅在三人以上同时说话时使用。")
        case "voiceprint": l("Recognizes the same person through long sessions, and beyond four speakers.", "在长时间会话中认出同一个人，并支持四人以上。")
        case "ocr": l("Helps most with photographed and scanned pages.", "对拍照和扫描的页面帮助最大。")
        default: l("Labels up to four speakers in captions.", "在字幕中最多标记四位说话人。")
        }
    }

    static func summary(_ group: ModelGroup) -> String {
        switch group.id {
        case "hy-mt3-18b": l("Fast, 102 languages. Right for most Macs.", "速度快，支持 102 种语言，适合多数 Mac。")
        case "hy-mt3-7b": l("Most accurate, 102 languages. Best for long sentences and technical terms.", "最准确，支持 102 种语言，擅长长难句和专业术语。")
        case "translategemma-4b-it": l("From Google, 55 languages. Natural long sentences.", "来自 Google，支持 55 种语言，长句自然。")
        case "qwen3-17b": l("Small general model that can also translate.", "轻量通用模型，也可用于翻译。")
        case "qwen3-4b-instruct-2507": l("Medium general model that can also translate.", "中等通用模型，也可用于翻译。")
        case "qwen3-asr-06b": l("Light and fast, 30 languages. For Macs with 8–16 GB.", "轻量快速，支持 30 种语言，适合 8–16 GB 内存的 Mac。")
        case "qwen3-asr-17b": l("More accurate, 30 languages. Copes with accents, mixed languages and noise.", "更准确，支持 30 种语言，更能应对口音、混说和噪声。")
        case "voxtral-mini-4b-realtime": l("From Mistral, 13 languages. Text appears while people speak.", "来自 Mistral，支持 13 种语言，边说边出字。")
        case "vibevoice-asr-streaming-7b": l("From Microsoft, 10 languages. Text appears while people speak.", "来自微软，支持 10 种语言，边说边出字。")
        case "vibevoice-asr": l("From Microsoft, more than 50 languages. Made for long recordings.", "来自微软，支持 50 多种语言，适合长录音。")
        case "cohere-transcribe-2-nano": l("Smallest, 14 languages. Verbatim or clean text, word timing.", "体积最小，支持 14 种语言，可逐字或精简听写，带逐词时间戳。")
        case "cohere-transcribe-2": l("From Cohere, 14 languages. Verbatim or clean text, word timing.", "来自 Cohere，支持 14 种语言，可逐字或精简听写，带逐词时间戳。")
        case "wespeaker-resnet34-lm": l("Most languages", "适合多数语言")
        case "campplus-zh-en": l("Chinese and English", "中文与英文")
        default: group.variants.first?.repository ?? group.variants.first?.hubRepository ?? ""
        }
    }

    static func format(_ model: ModelPreset) -> String {
        model.quantizationBits == 16 ? l("16-bit", "16-bit") : model.quantizationLabel ?? l("Standard", "标准")
    }
    static func tradeoff(_ model: ModelPreset) -> String {
        switch model.quantizationBits {
        case 4: l("Smaller and faster", "更小更快")
        case 6: l("Balanced", "均衡")
        case 8: l("Closer to the original", "更接近原始精度")
        case 16: l("Original quality", "原始精度")
        default: l("Standard quality", "标准精度")
        }
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// “1.2 of 4.4 GB · 38 MB/s · 2 min left”, with only what is known so far.
    static func progress(_ download: ModelDownload) -> String {
        switch download.phase {
        case .preparing: return l("Starting…", "正在开始…")
        case .verifying: return l("Checking the files…", "正在校验文件…")
        case .testing: return l("Testing on this Mac…", "正在本机测试…")
        case .converting: return l("Converting to 4-bit…", "正在转换为 4-bit…")
        case .downloading:
            var parts = [l("\(size(download.received)) of \(size(download.total))", "\(size(download.received)) / \(size(download.total))")]
            if download.speed > 1 { parts.append(size(Int64(download.speed)) + l("/s", "/秒")) }
            if let seconds = download.secondsLeft { parts.append(timeLeft(seconds)) }
            return parts.joined(separator: " · ")
        }
    }
    static func timeLeft(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        if seconds < 60 { return l("less than a minute left", "剩余不到 1 分钟") }
        if minutes < 60 { return l("\(minutes) min left", "剩余 \(minutes) 分钟") }
        return l("\(minutes / 60) h \(minutes % 60) min left", "剩余 \(minutes / 60) 小时 \(minutes % 60) 分钟")
    }

    /// Terms that differ from the usual open-source licenses.
    static func terms(_ model: ModelPreset) -> (title: String, url: URL)? {
        if model.license?.lowercased().contains("gemma") == true || HubModels.isTranslateGemma(model) {
            return (l("Google Gemma terms", "Google Gemma 使用条款"), HubModels.gemmaTermsURL)
        }
        return HubModels.isHYMT(model) ? (l("Model license", "模型许可"), HubModels.hyMTLicense) : nil
    }
}

/// A small ring that fills as a model downloads, and spins while the amount isn't known.
struct ModelProgressRing: View {
    let download: ModelDownload?
    var size: CGFloat = 14
    var body: some View {
        if let download, download.phase == .downloading || download.received > 0 && download.phase == .preparing {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2.5)
                Circle().trim(from: 0, to: max(0.03, download.fraction))
                    .stroke(Color.patter, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: size, height: size).animation(.smooth, value: download.fraction)
        } else {
            ProgressView().controlSize(.mini).frame(width: size, height: size)
        }
    }
}

import SwiftUI

struct YouTubeSettings: View {
    @Binding var draft: Preferences
    private var connection: Binding<YouTubeConnection> {
        Binding(get: { draft.youTube ?? YouTubeConnection() }, set: { draft.youTube = $0 })
    }

    var body: some View {
        Form {
            Section {
                SecureField(l("Gemini API key", "Gemini API 密钥"), text: connection.key)
                    .accessibilityIdentifier("youtube.key")
                TextField(l("Model", "模型"), text: connection.model)
                    .accessibilityIdentifier("youtube.model")
            } header: {
                Text("Google Gemini")
            } footer: {
                Text(l("Only used when you tap Transcribe with Gemini. Google receives the public video link and spoken language. Charges may apply. Timestamps are estimated.",
                       "仅在点按「用 Gemini 转写」后使用。Google 会收到公开视频链接和原文语言，可能产生费用。时间戳由模型估算。"))
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            Section {
                Link(l("Video input and limits", "视频输入与限制"),
                     destination: URL(string: "https://ai.google.dev/gemini-api/docs/video-understanding#youtube")!)
                if draft.youTube != nil {
                    Button(l("Remove Gemini settings", "清除 Gemini 配置"), role: .destructive) { draft.youTube = nil }
                }
            } footer: {
                Text(l("This key stays in this device’s Keychain. You can import captions or your own video without a Gemini key.",
                       "该密钥只保存在本机钥匙串。导入字幕或自己的视频无需配置 Gemini。"))
            }
        }
    }
}

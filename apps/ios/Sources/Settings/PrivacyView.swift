import SwiftUI

struct PrivacyView: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Preferences
    @State private var revoked = false
    @State private var deletingHistory = false
    @State private var deletingWords = false
    @State private var deletingLessons = false
    @State private var hasLessons = false
    var body: some View {
        Form {
            Section {
                Toggle(l("Save history", "保存历史记录"), isOn: $draft.saveHistory)
                Button(l("Delete translation history", "清除翻译历史"), role: .destructive) { deletingHistory = true }
                    .disabled(app.history.entries.isEmpty)
                Button(l("Delete vocabulary", "清空单词本"), role: .destructive) { deletingWords = true }
                    .disabled(app.vocabulary.words.isEmpty)
                Button(l("Delete saved practice", "清空已保存的练习"), role: .destructive) { deletingLessons = true }
                    .disabled(!hasLessons)
            } footer: {
                Text(l("Words, favorites and saved practice stay on this device. Optional history saves text and conversation translations. Photos, audio and video aren’t added to history.",
                       "收藏、单词本和已保存的练习留在本机。可选的历史记录保存文字和对话翻译，不保存原始照片、音频或视频。"))
            }
            Section(l("Processing", "处理位置")) {
                LabeledContent(l("Text", "文字"), value: draft.label)
                LabeledContent(l("Speech", "语音"), value: draft.speech.title)
                LabeledContent(l("Text recognition", "图片识别"), value: draft.ocr.title)
                LabeledContent(l("Full image", "整图翻译"), value: draft.vlmConnection.host.isEmpty
                               ? l("Not connected", "未连接") : draft.vlmConnection.host)
            }
            Section {
                Button(revoked ? l("Permissions revoked", "已撤销授权") : l("Revoke sharing permissions", "撤销发送授权")) {
                    app.revokeSharing()
                    revoked = true
                }.disabled(revoked)
                Button(l("App permissions", "系统权限"), systemImage: "arrow.up.forward.app") {
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                }
            } footer: {
                Text(l("Text, images, microphone audio, audio from files and video links require separate consent. Permission ends in the background. Opening YouTube loads its player. Only explicit Gemini transcription sends the public link to Google’s model.",
                       "文字、图片、麦克风、导入的音频和视频链接分别授权。进入后台后授权失效。打开 YouTube 时会载入官方播放器，只有主动选择 Gemini 转写才会向 Google 的模型发送公开链接。"))
            }
        }
        .task { hasLessons = (try? await app.lessons.list().isEmpty) == false }
        .confirmationDialog(l("Delete all saved practice?", "删除全部已保存的练习？"),
                            isPresented: $deletingLessons, titleVisibility: .visible) {
            Button(l("Delete", "删除"), role: .destructive) {
                Task {
                    do { try await app.lessons.clear(); hasLessons = false }
                    catch { app.issue = error.localizedDescription }
                }
            }
        }
        .confirmationDialog(l("Delete history?", "清除历史记录？"), isPresented: $deletingHistory, titleVisibility: .visible) {
            Button(l("Keep favorites", "保留收藏，清除其他记录"), role: .destructive) { app.history.clear(keepStars: true) }
            Button(l("Include favorites", "同时删除收藏"), role: .destructive) { app.history.clear(keepStars: false) }
        }
        .confirmationDialog(l("Delete all words and notes?", "删除所有词条和笔记？"), isPresented: $deletingWords, titleVisibility: .visible) {
            Button(l("Delete", "删除"), role: .destructive) {
                do { try app.vocabulary.clear() } catch { app.vocabulary.error = error.localizedDescription }
            }
        }
    }
}

struct AboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    BrandMark(size: 74)
                    Text("Patter").font(.system(.title, design: .rounded, weight: .bold))
                    Text((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "")
                        .foregroundStyle(.secondary)
                }.padding().frame(maxWidth: .infinity)
            }
            Section(l("Acknowledgments", "致谢")) {
                ForEach(licenses, id: \.self) { url in
                    NavigationLink(licenseTitle(url)) {
                        ScrollView {
                            Text((try? String(contentsOf: url, encoding: .utf8)) ?? "").font(.footnote)
                                .textSelection(.enabled).padding()
                        }.navigationTitle(licenseTitle(url)).navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
        }.navigationTitle(l("About Patter", "关于 Patter")).navigationBarTitleDisplayMode(.inline)
    }

    private func licenseTitle(_ url: URL) -> String {
        switch url.lastPathComponent {
        case "LICENSE": "Tabitomo"
        case "NOTICE": "Tabitomo · " + l("Notice", "声明")
        case "Swift-Packages.txt": l("Swift packages", "Swift 依赖")
        case "LICENSE.txt", "LICENSE-MIT.txt": url.deletingLastPathComponent().lastPathComponent
        default: url.deletingPathExtension().lastPathComponent
        }
    }

    private var licenses: [URL] {
        guard let root = Bundle.main.resourceURL else { return [] }
        var urls = (try? FileManager.default.contentsOfDirectory(at: root.appending(path: "Licenses"),
                                                                 includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        urls.append(root.appending(path: "Swift-Packages.txt"))
        let paths = ["whisper-base/LICENSE.txt", "ppocr-v6-small/LICENSE.txt", "sensevoice-small/LICENSE-MIT.txt"]
        urls += paths.map { root.appending(path: "ModelFiles/" + $0) }
        return urls.sorted { licenseTitle($0).localizedStandardCompare(licenseTitle($1)) == .orderedAscending }
    }
}

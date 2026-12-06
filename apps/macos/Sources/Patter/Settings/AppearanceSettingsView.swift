import AppKit
import SwiftUI

/// Caption look and floating window behavior. The preview stays pinned above the
/// form so every change can be judged without scrolling back up.
struct AppearanceSettingsView: View {
    private var style = CaptionStyle()
    @AppStorage("captionPositionLocked") private var positionLocked = false
    @AppStorage("captionClickThrough") private var clickThrough = false
    @AppStorage("captionIdleSeconds") private var hideAfter = 12
    @Environment(\.accessibilityReduceTransparency) private var solid

    var body: some View {
        GeometryReader { proxy in
            form.floatingBar(edge: .top) {
                // Shorter windows keep more room for the settings under the preview.
                CaptionPreview(height: proxy.size.height < 520 ? 112 : 150)
                    .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 8)
            }
        }
    }

    private var form: some View {
        Form {
            Section(l("Layout", "排列")) {
                Picker(l("Show", "显示内容"), selection: style.$layout) {
                    ForEach(CaptionLayout.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                Picker(l("Line limit", "最多行数"), selection: style.$lines) {
                    ForEach(2...4, id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }.pickerStyle(.segmented)
                Picker(l("Simultaneous sources", "同屏多路字幕"), selection: style.$maxSources) {
                    Text(verbatim: "2").tag(2)
                    Text(verbatim: "3").tag(3)
                    Text(verbatim: "4").tag(4)
                    Text(l("All", "全部")).tag(0)
                }.pickerStyle(.segmented)
                Toggle(isOn: style.$showPrevious) {
                    SettingsLabel(title: l("Keep previous line", "保留上一句"),
                                  detail: l("Shown above the current line when three or more lines fit.", "行数为 3 行以上且空间足够时显示在当前句上方。"))
                }
                Toggle(l("Show source names", "显示来源名称"), isOn: style.$labels)
                Toggle(l("Center text", "文字居中"), isOn: style.$centered)
            }
            Section(l("Text", "文字")) {
                Picker(l("Typeface", "字体"), selection: style.$typeface) {
                    ForEach(SubtitleTypeface.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                SettingsSlider(title: l("Size", "字号"), value: style.$size, range: 14...32,
                               low: "textformat.size.smaller", high: "textformat.size.larger") { "\(Int($0)) pt" }
                Toggle(l("Text shadow", "文字阴影"), isOn: style.$shadow)
            }
            Section {
                Picker(l("Color", "颜色"), selection: style.$light) {
                    Text(l("Dark", "深色")).tag(false)
                    Text(l("Light", "浅色")).tag(true)
                }.pickerStyle(.segmented)
                SettingsSlider(title: l("Opacity", "不透明度"), value: solid ? .constant(1) : style.$opacity, range: 0.2...1,
                               step: 0.05, low: "circle.dotted", high: "circle.fill") { "\(Int(($0 * 100).rounded()))%" }
                    .disabled(solid)
            } header: { Text(l("Background", "背景")) }
              footer: {
                if solid {
                    SettingsFooter(l("Reduce Transparency is on in Accessibility settings, so the background stays opaque.",
                           "辅助功能中的「降低透明度」已开启，背景保持不透明。"))
                }
            }
            Section {
                Picker(l("Hide during silence", "静音时隐藏"), selection: $hideAfter) {
                    Text(l("Never", "从不")).tag(0)
                    ForEach([6, 12, 30], id: \.self) { seconds in
                        Text(l("After \(seconds) seconds", "\(seconds) 秒后")).tag(seconds)
                    }
                }
                Toggle(isOn: $positionLocked) {
                    SettingsLabel(title: l("Lock position", "锁定位置"),
                                  detail: l("Prevents dragging the captions by accident.", "防止误拖动字幕浮窗。"))
                }
                Toggle(isOn: $clickThrough) {
                    SettingsLabel(title: l("Let clicks pass through", "鼠标穿透"),
                                  detail: l("To undo, click the menu bar icon and turn off Click-through.",
                                            "如需恢复，单击菜单栏图标并关闭「鼠标穿透」。"))
                }
                LabeledContent(l("Position", "位置")) {
                    Button(l("Move to Bottom of Display", "移回显示器底部")) {
                        NotificationCenter.default.post(name: SubtitlePanel.resetPosition, object: nil)
                    }
                }
            } header: { Text(l("Floating window", "浮窗")) }
            Section {
                HStack {
                    Spacer()
                    Button(l("Restore Defaults", "恢复默认设置")) {
                        CaptionStyle.storageKeys.forEach(UserDefaults.standard.removeObject(forKey:))
                    }
                }.listRowBackground(Color.clear)
            }
        }
        .formStyle(.grouped)
    }
}

/// A miniature of the floating window over a landscape, drawn with the same
/// metrics as `CaptionView` so it matches what appears on screen.
struct CaptionPreview: View {
    var height: CGFloat = 150
    private var style = CaptionStyle()
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let landscape = Bundle.main.url(forResource: "Coast", withExtension: "jpg").flatMap(NSImage.init(contentsOf:))

    var body: some View {
        let ink: Color = style.light ? .black : .white
        let font = NSFont.systemFont(ofSize: style.size, weight: .semibold)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        ZStack(alignment: .bottom) {
            GeometryReader { geometry in
                if let landscape = Self.landscape {
                    Image(nsImage: landscape).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                } else {
                    LinearGradient(colors: [.teal, .blue.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if style.labels {
                    Text(l("Video", "影片")).font(.caption.weight(.medium)).foregroundStyle(ink.opacity(0.78))
                        .lineLimit(1).frame(width: 54, alignment: .leading)
                }
                SubtitleText(text: "A quiet morning on the coast.",
                             translation: l("Una mañana tranquila en la costa.", "海岸迎来宁静的清晨。"),
                             budget: style.lines, previous: l("The tide is going out.", "潮水正在退去。"))
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: 420)
            .background((style.light ? Color.white : .black).opacity(solid ? 1 : style.opacity),
                        in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16).padding(.bottom, 12)
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: style.size)
        }
        .frame(height: max(height, lineHeight * CGFloat(style.lines) + 28))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.18)))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l("Caption appearance preview", "字幕外观预览"))
        .accessibilityValue("\(style.layout.title) · \(style.lines) " + l("lines", "行") + " · \(Int(style.size)) pt")
    }
}

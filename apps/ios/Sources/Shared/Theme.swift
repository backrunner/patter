import SwiftUI

extension Color {
    static let jade = Color("AccentColor")
    static let jadeText = Color(uiColor: UIColor { traits in
        let rgb = traits.userInterfaceStyle == .dark ? 0x3DBD99 : 0x066E57
        return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    })
    static let paper = Color(uiColor: .secondarySystemGroupedBackground)
    static let canvas = Color(uiColor: .systemGroupedBackground)
}

struct WorkspaceBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Color.canvas
            LinearGradient(colors: [Color.jade.opacity(scheme == .dark ? 0.14 : 0.075), .clear],
                           startPoint: .top, endPoint: .init(x: 0.5, y: 0.58))
        }.ignoresSafeArea()
    }
}

extension View {
    /// Filled buttons have white labels even in Dark Mode. Use the brand
    /// fill there and reserve the brighter tint for text on a dark surface.
    func jadeButtonStyle(prominent: Bool = true) -> some View {
        glassButtonStyle(prominent: prominent)
            .tint(prominent ? Color.jade : Color.jadeText)
    }

    func paper(_ radius: CGFloat = 24) -> some View {
        background(Color.paper, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(color: .black.opacity(0.035), radius: 12, x: 0, y: 4)
    }
    func contentColumn() -> some View {
        frame(maxWidth: 700).padding(.horizontal, 18).frame(maxWidth: .infinity)
    }
}

struct IconAction: View {
    let label: String
    let symbol: String
    var active = false
    let action: () -> Void

    init(_ label: String, _ symbol: String, active: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.symbol = symbol
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.jadeText : Color.secondary)
        .accessibilityLabel(label)
    }
}

struct CopyButton: View {
    var value: String
    @State private var copied = false
    @State private var reset: Task<Void, Never>?
    var body: some View {
        IconAction(copied ? l("Copied", "已复制") : l("Copy", "复制"), copied ? "checkmark" : "doc.on.doc", active: copied) {
            UIPasteboard.general.string = value
            copied = true
            reset?.cancel()
            reset = Task {
                try? await Task.sleep(for: .seconds(1.6))
                if !Task.isCancelled { copied = false }
            }
        }
        .onChange(of: value) { copied = false }
        .onDisappear { reset?.cancel(); copied = false }
        .sensoryFeedback(.success, trigger: copied) { !$0 && $1 }
    }
}

struct InlineFailure: View {
    let message: String
    var retry: (() -> Void)?
    var settings: (() -> Void)?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 20) {
                    if let retry { Button(l("Retry", "重试"), action: retry) }
                    if let settings { Button(l("Settings", "设置"), action: settings) }
                }.font(.subheadline.weight(.semibold)).tint(Color.jadeText)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18).paper(18)
    }
}

struct LanguageBar: View {
    @Binding var pair: LanguagePair
    @State private var picker: Side?
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turns: Double = 0
    private enum Side: String, Identifiable { case source, target; var id: Self { self } }

    var body: some View {
        HStack(spacing: 2) {
            choice(.source, pair.from)
            Button {
                withAnimation(reduceMotion ? nil : .snappy) {
                    pair = pair.reversed
                    turns += 180
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right").rotationEffect(.degrees(turns))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.jadeText)
                    .frame(width: 40, height: 34)
                    .background(Color.jade.opacity(0.10), in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(l("Swap languages", "交换语言")).accessibilityIdentifier("pair.swap")
            choice(.target, pair.to)
        }
        .font(.body.weight(.medium))
        .padding(.horizontal, 5).padding(.vertical, 4)
        .paper(26)
        .sheet(item: $picker) { side in
            LanguagePicker(selected: side == .source ? pair.from : pair.to,
                           title: side == .source ? l("From", "源语言") : l("To", "目标语言")) { lang in
                pair.select(lang, source: side == .source)
            }
        }
    }

    private func choice(_ side: Side, _ language: Language) -> some View {
        Button { picker = side } label: {
            HStack(spacing: 6) {
                Text(language.short)
                    .lineLimit(type.isAccessibilitySize ? nil : 2)
                    .minimumScaleFactor(0.78)
                    .multilineTextAlignment(.center)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 5).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityLabel(side == .source ? l("Source language", "源语言") : l("Target language", "目标语言"))
        .accessibilityValue(language.title).accessibilityIdentifier("pair." + side.rawValue)
    }
}

struct LanguagePicker: View {
    let selected: Language
    let title: String
    let choose: (Language) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss
    private var languages: [Language] {
        Language.all.filter { $0.matches(search) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    var body: some View {
        NavigationStack {
            List {
                if search.isEmpty {
                    Section(l("Frequent", "常用")) {
                        ForEach([Language.chinese, .english, .japanese, Language("ko")]) { option($0) }
                    }
                }
                Section(l("All languages", "全部语言")) {
                    ForEach(languages) { option($0) }
                }
            }
            .overlay {
                if languages.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: l("Search languages", "搜索语言"))
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
        }
    }

    private func option(_ language: Language) -> some View {
        Button {
            choose(language)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(language.title).foregroundStyle(.primary)
                    if language.nativeName != language.title {
                        Text(language.nativeName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if selected == language { Image(systemName: "checkmark").foregroundStyle(Color.jadeText) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("language." + language.code)
    }
}

struct CloseButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Button(l("Close", "关闭"), systemImage: "xmark") { dismiss() }
    }
}

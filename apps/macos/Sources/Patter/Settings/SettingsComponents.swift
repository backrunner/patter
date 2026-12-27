import AppKit
import CaptureKit
import SwiftUI

// Building blocks shared by every settings pane, so rows look and behave alike.

/// A form row with a title, an optional explanation underneath, and an optional symbol.
struct SettingsLabel: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let icon {
                Image(systemName: icon).font(.system(size: 15)).foregroundStyle(.secondary)
                    .frame(width: 22).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(detail ?? "")
    }
}

/// A continuous slider that snaps to `step` without drawing a tick for every value.
struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var low: String? = nil
    var high: String? = nil
    var editableUnit: String? = nil
    let format: (Double) -> String
    @State private var draft: String?
    @FocusState private var editing: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, ($0 / step).rounded() * step)) }),
                       in: range) {
                    Text(title)
                } minimumValueLabel: {
                    if let low { Image(systemName: low).foregroundStyle(.secondary).accessibilityLabel(l("Decrease ", "减小") + title) }
                } maximumValueLabel: {
                    if let high { Image(systemName: high).foregroundStyle(.secondary).accessibilityLabel(l("Increase ", "增大") + title) }
                }
                .labelsHidden()
                .frame(minWidth: 120, maxWidth: 210)
                .accessibilityValue(format(value))
                if let editableUnit {
                    HStack(spacing: 4) {
                        TextField(title, text: Binding(get: { draft ?? String(Int(value)) }, set: { draft = $0 }))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 44)
                            .focused($editing)
                            .onSubmit { commit() }
                            .onChange(of: editing) { _, focused in if !focused { commit() } }
                            .onChange(of: value) { _, _ in draft = nil }
                            .onExitCommand { draft = nil; editing = false }
                            .help("\(Int(range.lowerBound))–\(Int(range.upperBound)) \(editableUnit)")
                        Text(verbatim: editableUnit).foregroundStyle(.secondary)
                    }
                } else {
                    Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(minWidth: 42, alignment: .trailing)
                }
            }
        }
    }

    // Wait for Return or blur before bounding a number, so the first digit of
    // a two-digit size never changes the preview on its own.
    private func commit() {
        defer { draft = nil }
        guard let draft, let number = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        value = min(range.upperBound, max(range.lowerBound, Double(number)))
    }
}

/// A small colored capsule that reports a state such as "Allowed" or "In use".
struct StatusBadge: View {
    let text: String
    var tint: Color = .green
    var body: some View {
        Text(text).font(.caption.weight(.medium)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

/// An app's icon and name, or a process-name rule. An identifier without an installed app stands for itself.
struct ApplicationLabel: View {
    let identity: String
    private var processName: String? { AudioSourceCatalog.processRuleName(from: identity) }
    private var app: URL? {
        guard processName == nil, !identity.hasPrefix("pid:") else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: identity)
    }
    var name: String {
        if let processName { return processName }
        guard let app else { return identity }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    var body: some View {
        HStack(spacing: 10) {
            if processName != nil {
                Image(systemName: "terminal").font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 22, height: 22)
            } else if let app {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 22, height: 22)
            } else {
                Image(systemName: "app.dashed").font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1)
                if processName != nil {
                    Text(l("Process name", "进程名")).font(.caption).foregroundStyle(.secondary)
                } else if identity.hasPrefix("pid:") {
                    Text(l("Current session only", "仅限当前进程")).font(.caption).foregroundStyle(.secondary)
                } else if app != nil {
                    Text(verbatim: identity).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// Reusable menu to pick an installed app, running app, audio process, or manual process/bundle ID.
struct ProcessRuleMenu: View {
    let title: String
    @ObservedObject var state: AppState
    var existing: Set<String> = []
    var allowTransientPID = true
    let chooseApplications: () -> Void
    let onSelectIdentity: (String) -> Void
    let onSelectSource: (AudioProcessSource) -> Void
    let onManualEntry: () -> Void

    var body: some View {
        let existingLower = Set(existing.map { $0.lowercased() })
        var seenIdentities = Set<String>()
        let uniqueSources = state.sources.filter { source in
            let id = state.identity(source)
            if !allowTransientPID && id.hasPrefix("pid:") { return false }
            if id.hasPrefix("pid:") { return true }
            return seenIdentities.insert(id.lowercased()).inserted
        }
        let activeBundles = Set(uniqueSources.compactMap { $0.application?.bundleID.lowercased() })
        let running = state.runningApplications().filter { !activeBundles.contains($0.bundleID.lowercased()) }
        Menu(title) {
            Button(l("Choose Applications…", "选择应用…"), action: chooseApplications)
            Button(l("Enter Process Name or Bundle ID…", "输入进程名或 Bundle ID…"), action: onManualEntry)
            if !uniqueSources.isEmpty {
                Divider()
                Section(l("Audio processes", "音频进程")) {
                    ForEach(uniqueSources) { source in
                        let id = state.identity(source)
                        let label = id.hasPrefix("pid:") ? "\(source.name) · PID \(source.pid)" : source.name
                        Button(label) { onSelectSource(source) }
                            .disabled(existingLower.contains(id.lowercased()))
                    }
                }
            }
            if !running.isEmpty {
                Divider()
                Section(l("Running apps", "正在运行的应用")) {
                    ForEach(running) { app in
                        Button(app.name) { onSelectIdentity(app.bundleID) }
                            .disabled(existingLower.contains(app.bundleID.lowercased()))
                    }
                }
            }
        }
        .fixedSize()
    }
}

/// Compact sheet for entering a process executable name or bundle identifier manually.
struct ManualRuleSheet: View {
    let title: String
    let message: String
    let confirmTitle: String
    let onCommit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @FocusState private var focused: Bool

    private var normalized: String? { AudioSourceCatalog.normalizeRuleInput(input) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(l("e.g. QQMusic, mpv, or com.netease.163music", "例如 QQMusic、mpv 或 com.netease.163music"), text: $input)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { submit() }
            if let normalized {
                let kind = AudioSourceCatalog.processRuleName(from: normalized) != nil
                    ? l("Matches process name", "按进程名匹配")
                    : l("Matches bundle ID", "按 Bundle ID 匹配")
                HStack(spacing: 6) {
                    Text(kind).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: AudioSourceCatalog.processRuleName(from: normalized) ?? normalized)
                        .font(.caption.monospaced()).foregroundStyle(.primary)
                }
            }
            HStack {
                Spacer()
                Button(l("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(confirmTitle) { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(normalized == nil)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { focused = true }
    }

    private func submit() {
        guard normalized != nil else { return }
        onCommit(input)
        dismiss()
    }
}

/// Copies a value and briefly confirms it in place.
struct CopyButton: View {
    let title: String
    /// Put together only when it is copied, since it can be a whole document.
    let value: () -> String
    let shortcut: WindowShortcuts.Action?
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?
    init(title: String = l("Copy", "复制"), value: @autoclosure @escaping () -> String, shortcut: WindowShortcuts.Action? = nil) {
        self.title = title
        self.value = value
        self.shortcut = shortcut
    }
    var body: some View {
        if let shortcut {
            button.windowShortcut(shortcut, perform: copy)
        } else {
            button
        }
    }
    private var button: some View {
        Button(action: copy) {
            Label(copied ? l("Copied", "已复制") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
    }
    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value(), forType: .string)
        copied = true
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { copied = false }
        }
    }
}

/// Secondary explanatory text under a form section, aligned with the rows above it.
struct SettingsFooter: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 10)
    }
}

/// Footer text explaining why controls are disabled while captions run.
struct RunningNotice: View {
    /// Footers sit 10 pt in from the section edge; rows don't need the inset.
    var inset = true
    var body: some View {
        Label(l("Stop captions to change these settings.", "停止字幕后才能修改这些设置。"), systemImage: "lock")
            .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, inset ? 10 : 0)
    }
}

/// Deep links into System Settings privacy panes.
enum SystemPrivacy {
    static func openScreenRecording() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }
    static func openMicrophone() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }
    static func openAccessibility() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    private static func open(_ address: String) {
        let workspace = NSWorkspace.shared
        if let url = URL(string: address), workspace.open(url) { return }
        if let fallback = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") { workspace.open(fallback) }
    }
}

import AppKit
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

/// An app's icon and name. An identifier without an installed app stands for itself.
struct ApplicationLabel: View {
    let identity: String
    private var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identity) }
    var name: String {
        guard let app else { return identity }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    var body: some View {
        HStack(spacing: 10) {
            if let app {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 22, height: 22)
            } else {
                Image(systemName: "app.dashed").font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                if app != nil { Text(verbatim: identity).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

/// Copies a value and briefly confirms it in place.
struct CopyButton: View {
    var title = l("Copy", "复制")
    let value: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
        } label: {
            Label(copied ? l("Copied", "已复制") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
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
    static func openAccessibility() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    private static func open(_ address: String) {
        let workspace = NSWorkspace.shared
        if let url = URL(string: address), workspace.open(url) { return }
        if let fallback = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") { workspace.open(fallback) }
    }
}

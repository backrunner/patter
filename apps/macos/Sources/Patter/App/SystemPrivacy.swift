import AppKit
import ApplicationServices
import CoreGraphics

/// Reading a status never prompts. Only a user action should request access.
@MainActor
struct SystemPrivacy {
    let isAllowed: () -> Bool
    let request: () -> Bool
    let openSettings: () -> Void

    static let screenRecording = SystemPrivacy(
        isAllowed: CGPreflightScreenCaptureAccess,
        request: CGRequestScreenCaptureAccess,
        openSettings: { open("Privacy_ScreenCapture") }
    )

    static let accessibility = SystemPrivacy(
        isAllowed: AXIsProcessTrusted,
        request: {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            return AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        },
        openSettings: { open("Privacy_Accessibility") }
    )

    nonisolated static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "Patter"
    }

    // The same privacy URL now opens a different pane from the one for
    // designated assistive technologies. Use the name people will see there.
    nonisolated static var accessibilityPane: String {
        if #available(macOS 27.3, *) {
            return l("System & App Protection Override", "系统与 App 保护覆盖")
        }
        if #available(macOS 27, *) {
            return l("Device Control and Data Access", "设备控制和数据访问")
        }
        return l("Accessibility", "辅助功能")
    }

    nonisolated static var selectionInstructions: String {
        if #available(macOS 27.3, *) {
            return l("In \(accessibilityPane), let \(appName) access the source app. If missing, click + and check Recently Requested.",
                     "在「\(accessibilityPane)」中允许 \(appName) 访问来源应用。若未列出，点「＋」查看「最近请求」。")
        }
        return l("Allow \(appName) in \(accessibilityPane) to read and replace selected text.",
                 "在「\(accessibilityPane)」中允许 \(appName) 读取和替换选中文字。")
    }

    @discardableResult
    func requestIfNeeded() -> Bool {
        isAllowed() || request()
    }

    /// A deep link alone doesn't register the app. AX consent is asynchronous,
    /// and macOS can list a new request only under + → Recently Requested.
    func manage() {
        if !isAllowed(), request() { return }
        openSettings()
    }

    static func openMicrophone() { open("Privacy_Microphone") }

    static func openKeyboard() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func open(_ pane: String) {
        let workspace = NSWorkspace.shared
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"), workspace.open(url) { return }
        if let fallback = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") { workspace.open(fallback) }
    }
}

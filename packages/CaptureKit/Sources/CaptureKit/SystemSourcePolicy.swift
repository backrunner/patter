import AppKit
import CAudioBuffer

extension AudioSourceCatalog {
    /// Resolve the owning bundle from this process incarnation's actual executable.
    /// An unattributable daemon/standalone process cannot enter the system selection.
    public static func policyIdentity(_ source: AudioProcessSource) -> String? {
        source.application?.bundleID ?? owningBundle(of: source.pid, started: source.processStart)?.bundleIdentifier
    }

    /// Resolve a PID supplied by a window server or power snapshot. Verify the process
    /// incarnation on both sides of the executable and bundle lookup.
    public static func owningBundleIdentifier(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        return owningBundle(of: pid, started: PatterProcessStart(pid))?.bundleIdentifier
    }

    static func application(of pid: pid_t, started: UInt64) -> AudioApplication? {
        guard let bundle = owningBundle(of: pid, started: started), let id = bundle.bundleIdentifier else { return nil }
        // Only the running app knows the name people see. Its helpers know their own job.
        let running = [pid, PatterResponsibleProcess(pid)].lazy
            .compactMap { NSRunningApplication(processIdentifier: $0) }.first { $0.bundleIdentifier == id }
        let name = running?.localizedName
            ?? ["CFBundleDisplayName", "CFBundleName"].lazy
                .compactMap { bundle.object(forInfoDictionaryKey: $0) as? String }.first { !$0.isEmpty }
            ?? bundle.bundleURL.deletingPathExtension().lastPathComponent
        return AudioApplication(bundleID: id, name: name,
                                category: bundle.infoDictionary?["LSApplicationCategoryType"] as? String,
                                path: bundle.bundlePath)
    }

    private static func owningBundle(of pid: pid_t, started: UInt64) -> Bundle? {
        guard pid > 0, started != 0, PatterProcessStart(pid) == started, let executable = executable(of: pid) else { return nil }
        var app = outerApplication(containing: executable)
        if app == nil, isWebKitService(executable) {
            // Safari and every embedded web view play through a shared system service.
            // Only macOS knows which app each copy works for.
            app = self.executable(of: PatterResponsibleProcess(pid)).flatMap(outerApplication)
        }
        guard let app, let bundle = Bundle(url: app), bundle.bundleIdentifier?.isEmpty == false,
              PatterProcessStart(pid) == started else { return nil }
        return bundle
    }

    static func executableName(of pid: pid_t, started: UInt64) -> String? {
        guard pid > 0, started != 0, PatterProcessStart(pid) == started,
              let path = executable(of: pid), PatterProcessStart(pid) == started else { return nil }
        let name = path.lastPathComponent
        return name.isEmpty ? nil : name
    }

    private static func executable(of pid: pid_t) -> URL? {
        guard pid > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard length > 0, let executablePath = String(validatingUTF8: path),
              executablePath.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL
    }

    /// The system volume is sealed, so nothing else can claim this path.
    static func isWebKitService(_ executable: URL) -> Bool {
        executable.path.hasPrefix("/System/") && executable.lastPathComponent.hasPrefix("com.apple.WebKit.")
    }

    static func outerApplication(containing executable: URL) -> URL? {
        let components = executable.pathComponents
        guard let index = components.indices.first(where: {
            components[$0].lowercased().hasSuffix(".app")
        }), index + 2 < components.count, components[index + 1] == "Contents" else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])),
                   isDirectory: true)
    }

    public static let processRulePrefix = "process:"

    /// Persistent rule identifier matching a process by executable or display name.
    public static func processRule(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(processRulePrefix) {
            return processRulePrefix + trimmed.dropFirst(processRulePrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return processRulePrefix + trimmed
    }

    /// Returns the process name if `rule` is a `process:<name>` rule.
    public static func processRuleName(from rule: String) -> String? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(processRulePrefix) else { return nil }
        let name = trimmed.dropFirst(processRulePrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Normalizes free-form user input into either a bundle ID rule or a `process:<name>` rule.
    public static func normalizeRuleInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let name = processRuleName(from: trimmed) { return processRulePrefix + name }
        if trimmed.lowercased().hasPrefix(processRulePrefix) { return nil }
        if trimmed.hasPrefix("pid:") { return trimmed }
        let candidate = trimmed.contains("/") ? URL(fileURLWithPath: trimmed).lastPathComponent : trimmed
        guard !candidate.isEmpty else { return nil }
        if candidate.lowercased().hasSuffix(".app") {
            let base = String(candidate.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return base.isEmpty ? nil : processRulePrefix + base
        }
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        let firstAllLetters = parts.first.map { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isLetter } } ?? false
        let lastNotAllDigits = parts.last.map { !$0.isEmpty && !$0.allSatisfy { $0.isASCII && $0.isNumber } } ?? false
        let validParts = parts.allSatisfy {
            !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        let looksLikeBundleID = !trimmed.contains("/") && parts.count >= 2 && validParts && firstAllLetters && lastNotAllDigits
        return looksLikeBundleID ? candidate : processRulePrefix + candidate
    }

    /// Matches one exclusion or automatic-caption rule against a process source.
    /// Supports single-incarnation `pid:<pid>@<start>`, persistent `process:<name>`,
    /// and bundle ID rules (covering nested helpers).
    public static func matchesRule(_ rule: String, source: AudioProcessSource, owner: String? = nil) -> Bool {
        if rule == "pid:\(source.pid)@\(source.processStart)" { return true }
        if let expected = processRuleName(from: rule)?.lowercased() {
            let candidates = [source.processName, source.name, source.application?.name ?? ""]
            return candidates.contains { !$0.isEmpty && $0.lowercased() == expected }
        }
        let resolvedOwner = owner ?? source.application?.bundleID
        return matchesBundleRule(source.bundleID, rule: rule)
            || (resolvedOwner.map { matchesBundleRule($0, rule: rule) } ?? false)
    }

    /// Bundle rules include nested helpers. Process-name rules persist across launches,
    /// while single-incarnation PID exclusions never follow a recycled PID.
    public static func isBlocked(_ source: AudioProcessSource, owner: String?, by rules: Set<String>) -> Bool {
        rules.contains { matchesRule($0, source: source, owner: owner) }
    }

    private static func matchesBundleRule(_ bundle: String, rule: String) -> Bool {
        guard !bundle.isEmpty, !rule.isEmpty,
              !rule.hasPrefix("pid:"), !rule.lowercased().hasPrefix(processRulePrefix) else { return false }
        let id = bundle.lowercased()
        let key = rule.lowercased()
        return id == key || id.hasPrefix(key + ".")
    }

    /// HAL snapshots are filtered before their explicit positive taps are prepared.
    /// Capture creation revalidates HAL identity. An empty result means no capture.
    public static func systemSelection(from sources: [AudioProcessSource], excluding blocked: Set<String>,
                                       claimed: Set<UInt32>) -> [AudioProcessSource] {
        systemSelection(from: sources, excluding: blocked, claimed: claimed, resolveOwner: policyIdentity)
    }

    static func systemSelection(from sources: [AudioProcessSource], excluding blocked: Set<String>,
                                claimed: Set<UInt32>, resolveOwner: (AudioProcessSource) -> String?) -> [AudioProcessSource] {
        let reserved = blocked.union([
            "app.patter.mac", "com.apple.coreaudiod", "com.apple.audio",
            "com.apple.AUHostingService", "com.apple.audiohald",
            "com.apple.notificationcenterui", "com.apple.UserNotificationCenter",
            "com.apple.systemuiserver", "com.apple.controlcenter"
        ])
        var assigned = claimed
        return sources.filter { source in
            guard source.objectID != 0, source.pid > 0, source.pid != getpid(),
                  source.processStart != 0, source.isRunningOutput, !assigned.contains(source.objectID),
                  let owner = resolveOwner(source), !owner.isEmpty,
                  !isBlocked(source, owner: owner, by: reserved) else { return false }
            return assigned.insert(source.objectID).inserted
        }
    }
}

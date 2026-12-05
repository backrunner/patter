import CAudioBuffer
import Darwin
import Foundation

extension AudioSourceCatalog {
    /// Resolve the owning bundle from this process incarnation's actual executable.
    /// An unattributable daemon/standalone process cannot enter the system selection.
    public static func policyIdentity(_ source: AudioProcessSource) -> String? {
        owningBundleIdentifier(of: source.pid, started: source.processStart)
    }

    /// Resolve a PID supplied by a window server snapshot. Verify the process
    /// incarnation on both sides of the executable and bundle lookup.
    public static func owningBundleIdentifier(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        return owningBundleIdentifier(of: pid, started: PatterProcessStart(pid))
    }

    private static func owningBundleIdentifier(of pid: pid_t, started: UInt64) -> String? {
        guard pid > 0, started != 0, PatterProcessStart(pid) == started else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard length > 0, let executablePath = String(validatingUTF8: path),
              executablePath.hasPrefix("/") else { return nil }
        let executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL
        guard let app = outerApplication(containing: executable),
              let owner = Bundle(url: app)?.bundleIdentifier, !owner.isEmpty,
              PatterProcessStart(pid) == started else { return nil }
        return owner
    }

    static func outerApplication(containing executable: URL) -> URL? {
        let components = executable.pathComponents
        guard let index = components.indices.first(where: {
            components[$0].lowercased().hasSuffix(".app")
        }), index + 2 < components.count, components[index + 1] == "Contents" else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])),
                   isDirectory: true)
    }

    /// Bundle rules include nested helpers. A single-incarnation exclusion never
    /// follows a recycled PID.
    public static func isBlocked(_ source: AudioProcessSource, owner: String?, by rules: Set<String>) -> Bool {
        rules.contains("pid:\(source.pid)@\(source.processStart)")
            || matchesBundleRule(source.bundleID, rules: rules)
            || (owner.map { matchesBundleRule($0, rules: rules) } ?? false)
    }

    private static func matchesBundleRule(_ bundle: String, rules: Set<String>) -> Bool {
        guard !bundle.isEmpty else { return false }
        let id = bundle.lowercased()
        return rules.contains { rule in
            let key = rule.lowercased()
            return id == key || id.hasPrefix(key + ".")
        }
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
            "com.apple.WebKit", "com.apple.AUHostingService", "com.apple.audiohald",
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

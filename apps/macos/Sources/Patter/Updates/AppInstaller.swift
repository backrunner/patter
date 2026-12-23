import AppKit

@MainActor
enum AppInstaller {
    /// A verified copy of the new app performs the replacement after the old
    /// process exits. It runs from a cache directory, never from a mounted DMG.
    static func installPreparedUpdate() async {
        var destination: URL?
        var stoppedOldApp = false
        do {
            guard let index = CommandLine.arguments.firstIndex(of: "--update-destination"),
                  CommandLine.arguments.count > index + 1 else {
                throw AppUpdateError.notInstalled
            }
            let target = URL(fileURLWithPath: CommandLine.arguments[index + 1]).standardizedFileURL
            let source = Bundle.main.bundleURL
            guard isInstalled(target),
                  target.lastPathComponent == AppUpdateConstants.appName,
                  target.path == target.resolvingSymlinksInPath().path,
                  source != target,
                  let old = Bundle(url: target),
                  old.bundleIdentifier == AppUpdateConstants.bundleIdentifier,
                  let oldText = old.object(forInfoDictionaryKey: AppUpdateConstants.releaseVersionKey) as? String,
                  let current = AppReleaseVersion(oldText),
                  let newText = Bundle.main.object(forInfoDictionaryKey: AppUpdateConstants.releaseVersionKey) as? String,
                  let newer = AppReleaseVersion(newText),
                  newer > current,
                  let team = AppUpdatePackage.teamIdentifier(at: target) else {
                throw AppUpdateError.invalidRelease
            }
            destination = target
            let selected = UserDefaults.standard.string(forKey: "updateChannel")
                .flatMap(AppUpdateChannel.init(rawValue:))
                ?? (current.beta == nil ? .stable : .beta)
            guard selected.accepts(newer) else { throw AppUpdateError.invalidRelease }

            try await Task.detached {
                try AppUpdatePackage.verifyApp(target, version: oldText, team: team)
                try AppUpdatePackage.verifyApp(source, version: newText, team: team)
            }.value

            let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppUpdateConstants.bundleIdentifier)
                .filter {
                    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                    $0.bundleURL?.resolvingSymlinksInPath().path == target.path
                }
            for app in running { app.terminate() }
            for _ in 0..<100 {
                if running.allSatisfy(\.isTerminated) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard running.allSatisfy(\.isTerminated) else { throw AppUpdateError.installationFailed }
            stoppedOldApp = true

            let backup = try await Task.detached {
                try AppBundleInstallation.commit(source: source, destination: target,
                                                 bundleIdentifier: AppUpdateConstants.bundleIdentifier,
                                                 replaceExisting: true) { source, stage in
                    try AppUpdatePackage.run("/usr/bin/ditto", [source.path, stage.path])
                    try AppUpdatePackage.verifyApp(stage, version: newText, team: team)
                }
            }.value

            UserDefaults.standard.removeObject(forKey: "preparedAppUpdate")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = ["--show-controls"]
            do {
                _ = try await NSWorkspace.shared.openApplication(at: target, configuration: configuration)
                backup?.discard()
            } catch {
                try backup?.restore()
                throw error
            }
        } catch {
            if stoppedOldApp, let destination {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                _ = try? await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
            }
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert(error: error)
            alert.messageText = l("Patter update did not finish", "Patter 更新未完成")
            alert.runModal()
        }
        NSApp.terminate(nil)
    }

    static func isInstalled(_ url: URL) -> Bool {
        let parent = url.resolvingSymlinksInPath().deletingLastPathComponent()
        return parent.path == "/Applications"
            || parent.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").resolvingSymlinksInPath().path
    }

    /// Resolve the actual disk image mount, including App Translocation's original volume.
    static func isRunningFromDiskImage(_ bundle: URL) -> Bool {
        if bundle.path.contains("/AppTranslocation/") { return true }
        guard bundle.path.hasPrefix("/Volumes/") else { return false }
        guard let data = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return false }
        return images.contains { image in
            (image["system-entities"] as? [[String: Any]] ?? []).contains { entity in
                guard let mount = entity["mount-point"] as? String else { return false }
                return bundle.path.hasPrefix(mount + "/")
            }
        }
    }

    static func installFromDiskImage() async {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let fm = FileManager.default
        let directory = fm.isWritableFile(atPath: "/Applications")
            ? URL(fileURLWithPath: "/Applications")
            : fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let destination = directory.appendingPathComponent(AppUpdateConstants.appName)
        let bundleID = Bundle.main.bundleIdentifier ?? AppUpdateConstants.bundleIdentifier
        if fm.fileExists(atPath: destination.path) {
            let alert = NSAlert()
            alert.messageText = l("Update Patter?", "更新 Patter？")
            alert.informativeText = l("This will replace the existing copy in Applications. Your downloaded models, transcripts, and settings will be preserved.",
                                      "将替换应用程序中的现有版本，已下载的模型、转写记录和偏好设置会保留。")
            alert.addButton(withTitle: l("Update and Open", "更新并打开"))
            alert.addButton(withTitle: l("Cancel", "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { NSApp.terminate(nil); return }
        } else {
            let alert = NSAlert()
            alert.messageText = l("Install Patter to Applications?", "将 Patter 安装到应用程序？")
            alert.informativeText = l("Patter will copy itself into \(directory.path) so automatic updates and system permissions work reliably.",
                                      "Patter 将复制到 \(directory.path)，以确保自动更新和系统权限正常工作。")
            alert.addButton(withTitle: l("Install and Open", "安装并打开"))
            alert.addButton(withTitle: l("Cancel", "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { NSApp.terminate(nil); return }
        }
        do {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter {
                    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                    $0.bundleURL?.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath()
                }
            for app in running { app.terminate() }
            for _ in 0..<50 {
                if running.allSatisfy(\.isTerminated) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard running.allSatisfy(\.isTerminated) else {
                throw PatterError(l("Please quit the running copy of Patter before reinstalling.",
                                    "请先退出正在运行的 Patter，再重新安装。"))
            }
            let source = Bundle.main.bundleURL
            let progress = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 110),
                                    styleMask: [.titled], backing: .buffered, defer: false)
            progress.isReleasedWhenClosed = false
            progress.title = l("Installing Patter", "安装 Patter")
            let label = NSTextField(labelWithString: l("Copying Patter to Applications…", "正在安装到应用程序…"))
            label.frame = NSRect(x: 28, y: 44, width: 284, height: 22)
            progress.contentView?.addSubview(label)
            progress.center()
            progress.makeKeyAndOrderFront(nil)
            defer { progress.close() }
            try await Task.detached {
                try AppBundleInstallation.install(source: source, destination: destination, bundleIdentifier: bundleID) { source, stage in
                    _ = try Self.run("/usr/bin/ditto", [source.path, stage.path])
                    _ = try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", stage.path])
                }
            }.value
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.arguments = ["--show-controls"]
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: config)
            NSApp.terminate(nil)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = l("Patter installation did not finish", "Patter 安装未完成")
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    nonisolated private static func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw PatterError(l("Failed to copy or verify Patter. Check write permissions for Applications and redownload the DMG.",
                                "复制或校验应用失败，请检查应用程序目录的写入权限，并重新下载完整的 DMG。"))
        }
        return data
    }
}

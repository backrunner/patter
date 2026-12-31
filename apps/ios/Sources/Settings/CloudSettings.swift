#if PATTER_ICLOUD
import CloudKit
import SwiftUI

/// Only built for an app signed with the Patter iCloud container. Fetches are
/// read-only until the user reviews a change of provider or credential.
@MainActor @Observable final class CloudSettings {
    private let recordID = CKRecord.ID(recordName: "connections-v1")
    private var database: CKDatabase { CKContainer.default().privateCloudDatabase }
    private var enabledKey = "cloudSettings.enabled"
    private var tagKey = "cloudSettings.tag"
    private var dirtyKey = "cloudSettings.dirty"
    private var record: CKRecord?
    private var task: Task<Void, Never>?
    var enabled = UserDefaults.standard.bool(forKey: "cloudSettings.enabled")
    var busy: Bool { task != nil }
    var candidate: SettingsArchive.Preview?
    var message: String?
    private(set) var changedAt: Date?

    func setEnabled(_ value: Bool, _ local: Preferences) {
        task?.cancel()
        task = nil
        enabled = value
        UserDefaults.standard.set(value, forKey: enabledKey)
        record = nil
        candidate = nil
        changedAt = nil
        message = nil
        if value { sync(local, changed: true) }
        else {
            UserDefaults.standard.removeObject(forKey: tagKey)
            UserDefaults.standard.removeObject(forKey: dirtyKey)
        }
    }

    func sync(_ local: Preferences, changed: Bool = false, replaceRemote: Bool = false) {
        guard enabled else { return }
        if changed { UserDefaults.standard.set(true, forKey: dirtyKey) }
        task?.cancel()
        message = nil
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                let latest: CKRecord?
                do { latest = try await database.record(for: recordID) }
                catch let error as CKError where error.code == .unknownItem { latest = nil }
                try Task.checkCancellation()
                let tag = UserDefaults.standard.string(forKey: tagKey)
                if let latest, latest.recordChangeTag != tag, !(replaceRemote && latest.recordChangeTag == record?.recordChangeTag) {
                    // Never let an older preview approve the tag of an unreadable update.
                    record = nil
                    candidate = nil
                    guard let data = latest.encryptedValues["settings"] as? Data else { throw CocoaError(.fileReadCorruptFile) }
                    let preview = try SettingsArchive.decode(data, current: local)
                    record = latest
                    changedAt = latest.modificationDate
                    candidate = preview
                    return
                }
                if latest == nil && tag != nil {
                    setEnabled(false, local)
                    message = l("The iCloud copy was deleted. Sync is off.", "云端副本已删除，同步已关闭。")
                    return
                }
                if latest == nil || replaceRemote || UserDefaults.standard.bool(forKey: dirtyKey) {
                    let update = latest ?? CKRecord(recordType: "PatterConnections", recordID: recordID)
                    update.encryptedValues["settings"] = try SettingsArchive.encode(local) as NSData
                    let saved = try await database.save(update)
                    try Task.checkCancellation()
                    accept(saved)
                } else { changedAt = latest?.modificationDate }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func accept(_ record: CKRecord) {
        UserDefaults.standard.set(record.recordChangeTag, forKey: tagKey)
        UserDefaults.standard.removeObject(forKey: dirtyKey)
        changedAt = record.modificationDate
        self.record = nil
        candidate = nil
        message = nil
    }

    func acceptCloud(_ preview: SettingsArchive.Preview, app: AppModel) throws {
        guard let record, candidate?.id == preview.id else { return }
        try app.save(preview.preferences, sync: false)
        accept(record)
    }

    func delete(_ local: Preferences) {
        setEnabled(false, local)
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do { _ = try await database.deleteRecord(withID: recordID) }
            catch let error as CKError where error.code == .unknownItem {}
            catch { message = error.localizedDescription; return }
            changedAt = nil
            message = l("Deleted the iCloud copy.", "已删除云端副本。")
        }
    }
}

struct CloudSection: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Preferences
    @State private var review = false
    @State private var deleting = false
    @State private var replacing = false
    private var cloud: CloudSettings { app.cloud }
    var body: some View {
        Section {
            Toggle(l("Sync connections", "同步连接"), isOn: Binding(get: { cloud.enabled }, set: {
                cloud.setEnabled($0, app.settings)
            })).disabled(cloud.busy)
            if cloud.busy { ProgressView() }
            else if cloud.enabled {
                if cloud.candidate != nil {
                    Button(l("Review iCloud changes", "查看云端更改")) { review = true }
                    Button(l("Keep this device’s settings", "保留本机配置")) { replacing = true }
                } else {
                    Button(l("Sync now", "立即同步")) { cloud.sync(app.settings) }
                }
                if let when = cloud.changedAt {
                    Text(when, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary)
                }
            }
            if let message = cloud.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            Button(l("Delete iCloud copy", "删除云端副本"), role: .destructive) { deleting = true }.disabled(cloud.busy)
        } header: { Text("iCloud") } footer: {
            Text(l("Sync saved engine choices and keys as encrypted fields in your private iCloud database. Review incoming changes here before using them. Finish other settings changes first.",
                   "将已保存的引擎设置和密钥以加密字段存入 iCloud 私有数据库。新配置需要在此确认才会生效。请先保存其他设置。"))
        }
        .disabled(draft != app.settings)
        .confirmationDialog(l("Delete the iCloud copy and turn off sync?", "删除云端副本并关闭同步？"),
                            isPresented: $deleting, titleVisibility: .visible) {
            Button(l("Delete", "删除"), role: .destructive) { cloud.delete(app.settings) }
        }
        .confirmationDialog(l("Replace settings in iCloud?", "覆盖云端配置？"), isPresented: $replacing, titleVisibility: .visible) {
            Button(l("Replace", "覆盖"), role: .destructive) { cloud.sync(app.settings, replaceRemote: true) }
        }
        .sheet(isPresented: $review) {
            if let preview = cloud.candidate {
                ArchivePreview(preview: preview) {
                    do { try cloud.acceptCloud(preview, app: app); draft = app.settings }
                    catch { cloud.message = error.localizedDescription }
                }
            }
        }
    }
}
#endif

import AppKit
import SwiftUI

/// What the models take up, and what can go.
struct ModelStorageView: View {
    @ObservedObject var library: ModelLibrary
    let running: Bool
    let onDelete: ([ReclaimableModel]) -> Void

    var body: some View {
        let used = library.presets.filter { library.installed.contains($0.id) && (library.isSelected($0) || library.isActiveDraftMT($0)) }
        Section {
            LabeledContent {
                Button(l("Show in Finder", "在访达中显示")) {
                    try? FileManager.default.createDirectory(at: ModelLibrary.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([ModelLibrary.root])
                }
            } label: {
                SettingsLabel(title: l("Models use \(ModelText.size(library.totalDiskUsage))", "模型共占用 \(ModelText.size(library.totalDiskUsage))"),
                              detail: library.freeSpace.map { l("\(ModelText.size($0)) free on this Mac", "本机剩余 \(ModelText.size($0))") }, icon: "internaldrive")
            }
        }
        if !library.reclaimable.isEmpty {
            Section {
                ForEach(library.reclaimable) { item in
                    row(item.displayName, detail: reason(item), size: item.size) {
                        Button { onDelete([item]) } label: { Image(systemName: "trash") }.buttonStyle(.borderless).disabled(running)
                            .help(l("Delete", "删除")).accessibilityLabel(l("Delete", "删除") + " · " + item.displayName)
                    }
                }
                HStack {
                    Spacer()
                    Button(l("Delete All (\(ModelText.size(library.reclaimableBytes)))…", "全部删除（\(ModelText.size(library.reclaimableBytes))）…")) { onDelete(library.reclaimable) }
                        .disabled(running)
                }
            } header: { Text(l("Not in use", "未使用")) }
        }
        if !used.isEmpty {
            Section { ForEach(used) { model in row(model.name, detail: library.isActiveDraftMT(model) ? l("Faster live captions", "更快的实时字幕") : ModelText.title(model.kind), size: model.size) { EmptyView() } } }
                header: { Text(l("In use", "使用中")) }
        }
    }

    private func row(_ name: String, detail: String, size: Int64, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(ModelText.size(size)).monospacedDigit().foregroundStyle(.secondary)
            trailing()
        }
    }

    private func reason(_ item: ReclaimableModel) -> String {
        switch item.kind {
        case .obsoleteFolder: l("Patter no longer offers this model", "Patter 已不再提供此模型")
        case .stalePartial: l("Left over from an unfinished download", "未完成下载的残留文件")
        case .unusedInstalled(_, let kind): ModelText.title(kind)
        }
    }
}

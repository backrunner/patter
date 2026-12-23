import SwiftUI

/// Downloads under way, paused or failed, floating over whichever model page is open.
struct ModelDownloadsBar: View {
    @ObservedObject var library: ModelLibrary
    let token: String

    private var items: [ModelPreset] {
        library.presets.filter { library.downloads[$0.id] != nil || library.paused.contains($0.id) || library.failures[$0.id] != nil }
    }

    var body: some View {
        let items = items
        if !items.isEmpty {
            VStack(spacing: 10) {
                ForEach(items.prefix(3)) { model in
                    if model.id != items.first?.id { Divider() }
                    row(model)
                }
                if items.count > 3 {
                    Text(l("\(items.count - 3) more", "另有 \(items.count - 3) 项")).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 16).padding(.vertical, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func row(_ model: ModelPreset) -> some View {
        let download = library.downloads[model.id], failure = download == nil ? library.failures[model.id] : nil
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if failure != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
                    Text(model.displayTitle).fontWeight(.medium).lineLimit(1)
                    if model.quantizationLabel != nil { Text(ModelText.format(model)).foregroundStyle(.secondary) }
                }
                if let failure {
                    Text(failure).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                } else {
                    bar(model, download)
                    Text(caption(model, download)).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                if let download {
                    if download.phase != .converting {
                        control("pause.fill", l("Pause", "暂停")) { library.pause(model.id) }
                    }
                    control("xmark", l("Cancel", "取消")) { library.cancel(model.id) }
                } else {
                    control(failure == nil ? "play.fill" : "arrow.clockwise", failure == nil ? l("Resume", "继续下载") : l("Try Again", "重试")) { resume(model) }
                    // Cancelling also removes what was downloaded, and clears a failure with nothing on disk.
                    control("xmark", l("Cancel", "取消")) { library.cancel(model.id) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.name)
    }

    @ViewBuilder private func bar(_ model: ModelPreset, _ download: ModelDownload?) -> some View {
        if let download, download.phase != .downloading, download.phase != .preparing {
            ProgressView().progressViewStyle(.linear)
        } else {
            ProgressView(value: download?.fraction ?? Double(library.partials[model.id] ?? 0) / Double(max(1, model.size)))
                .tint(download == nil ? .secondary : .patter)
        }
    }

    private func caption(_ model: ModelPreset, _ download: ModelDownload?) -> String {
        if let download { return ModelText.progress(download) }
        let done = ModelText.size(library.partials[model.id] ?? 0), all = ModelText.size(model.size)
        return l("Paused · \(done) of \(all)", "已暂停 · \(done) / \(all)")
    }

    /// Keeps the plan it had: only a model that was going to be used replaces the current one.
    private func resume(_ model: ModelPreset) {
        let token = model.repository == nil ? "" : token
        if library.switching[model.kind] == model.id || library.model(inUseFor: model.kind) == nil && model.id != ModelLibrary.draftModelID {
            library.use(model, token: token)
        } else {
            library.download(model, token: token)
        }
    }

    private func control(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 14, height: 14) }
            .buttonStyle(QuietButtonStyle()).help(title).accessibilityLabel(title)
    }
}

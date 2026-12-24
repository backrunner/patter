import SwiftUI

/// One task's models: pick a model, then its format. A choice that is already downloaded applies
/// at once; anything else gets a single button that downloads it and then uses it.
struct ModelChoiceView<Header: View>: View {
    let kind: String
    @ObservedObject var library: ModelLibrary
    let running: Bool
    /// A service or another Mac does this task, so nothing here is in use.
    let elsewhere: Bool
    let token: String
    /// The version being looked at, when it isn't the one in use.
    @Binding var viewed: String?
    let onAdd: () -> Void
    let onDetails: (ModelPreset, ModelGroup) -> Void
    let onDelete: (ModelPreset) -> Void
    @ViewBuilder let header: Header

    private var inUse: ModelPreset? { elsewhere ? nil : library.model(inUseFor: kind) }

    var body: some View {
        let groups = library.groups(for: kind), current = shown(in: groups)
        Section {
            ForEach(groups) { group in
                ModelRow(group: group, library: library, open: group.variants.contains { $0.id == current?.id },
                         current: current, inUse: inUse, running: running,
                         onPick: { pick(preferred(in: group)) }, onFormat: pick,
                         onInstall: { viewed = nil; library.use($0, token: $0.repository == nil ? "" : token) },
                         onDetails: { onDetails($0, group) }, onDelete: onDelete)
            }
            Button(action: onAdd) {
                Label(l("Add from Hugging Face…", "从 Hugging Face 添加…"), systemImage: "plus")
            }
            .buttonStyle(PatterLinkStyle())
        } header: { header }
        if kind == "mt", ModelLibrary.draftsFitThisMac, let inUse,
           !ModelLibrary.lightweightTranslators.contains(inUse.id), let draft = library.presets.first(where: { $0.id == ModelLibrary.draftModelID }) {
            Section {
                ModelSwitchRow(title: l("Faster live captions", "更快的实时字幕"),
                               detail: l("\(draft.displayTitle) shows a quick translation first, then \(inUse.displayTitle) refines it. Uses about \(ModelText.size(draft.estimatedMemoryBytes)) more memory.",
                                         "先由 \(draft.displayTitle) 快速翻译，再由 \(inUse.displayTitle) 完善，约多占用 \(ModelText.size(draft.estimatedMemoryBytes)) 内存。"),
                               icon: "bolt", model: draft, library: library, isOn: library.draftsEnabled && library.installed.contains(draft.id)) { on in
                    library.setDraftsEnabled(on)
                    if on { if !library.installed.contains(draft.id) { library.download(draft) } } else if library.downloads[draft.id] != nil { library.cancel(draft.id) }
                }
                .disabled(running)
            }
        }
    }

    private func pick(_ model: ModelPreset) {
        withAnimation(.snappy) {
            if library.installed.contains(model.id), inUse?.id != model.id, !running {
                viewed = nil
                library.use(model)
            } else {
                viewed = model.id
            }
        }
    }

    private func shown(in groups: [ModelGroup]) -> ModelPreset? {
        let all = groups.flatMap(\.variants)
        for id in [viewed, library.switching[kind], inUse?.id] {
            if let id, let match = all.first(where: { $0.id == id }) { return match }
        }
        if elsewhere { return nil }
        // Nothing is set up yet, so start with what suits this Mac.
        return (groups.first { $0.id == ModelHardwareAdvisor.recommendedFamily(for: kind) } ?? groups.first).map(preferred)
    }

    /// The format to open a model with: the one in use, on its way or on disk, then the one that suits this Mac.
    private func preferred(in group: ModelGroup) -> ModelPreset {
        return group.variants.first { $0.id == library.model(inUseFor: kind)?.id }
            ?? group.variants.first { library.downloads[$0.id] != nil || library.paused.contains($0.id) }
            ?? group.variants.first { library.installed.contains($0.id) }
            ?? group.variants.first { $0.id == ModelHardwareAdvisor.recommendedVariantID(in: group.variants, machineMemoryGB: ModelHardwareAdvisor.machineMemoryGB) }
            ?? group.variants[0]
    }
}

private struct ModelRow: View {
    let group: ModelGroup
    @ObservedObject var library: ModelLibrary
    let open: Bool
    let current: ModelPreset?
    let inUse: ModelPreset?
    let running: Bool
    let onPick: () -> Void
    let onFormat: (ModelPreset) -> Void
    let onInstall: (ModelPreset) -> Void
    let onDetails: (ModelPreset) -> Void
    let onDelete: (ModelPreset) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onPick) {
                HStack(spacing: 11) {
                    Image(systemName: open ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16)).frame(width: 18).foregroundStyle(open ? AnyShapeStyle(.patter) : AnyShapeStyle(.tertiary))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(group.title).fontWeight(open ? .semibold : .regular)
                            if group.id == ModelHardwareAdvisor.recommendedFamily(for: group.kind) {
                                StatusBadge(text: l("Recommended", "推荐"), tint: .secondary)
                            }
                        }
                        Text(ModelText.summary(group)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    status
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(open ? .isSelected : [])
            if open, let current { choice(current).padding(.leading, 29) }
        }
        .padding(.vertical, 3)
        .contextMenu {
            ForEach(group.variants.filter { library.installed.contains($0.id) }) { model in
                Button(l("Delete \(model.name)…", "删除 \(model.name)…"), role: .destructive) { onDelete(model) }.disabled(running)
            }
            if let model = current, open { Button(l("Details…", "详情…")) { onDetails(model) } }
        }
    }

    @ViewBuilder private var status: some View {
        if let active = group.variants.first(where: { library.downloads[$0.id] != nil }), let download = library.downloads[active.id] {
            HStack(spacing: 6) {
                if download.phase == .downloading {
                    Text(download.fraction, format: .percent.precision(.fractionLength(0))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                ModelProgressRing(download: download)
            }
        } else if let inUse, group.variants.contains(where: { $0.id == inUse.id }) {
            StatusBadge(text: l("In use", "使用中"), tint: .patterText)
        } else if group.variants.contains(where: { library.paused.contains($0.id) }) {
            Text(l("Paused", "已暂停")).font(.caption).foregroundStyle(.secondary)
        } else if group.variants.contains(where: { library.installed.contains($0.id) }) {
            Text(l("Downloaded", "已下载")).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: The chosen model

    @ViewBuilder private func choice(_ model: ModelPreset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if group.hasMultipleQuantizations {
                Text(l("Format", "格式")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                GlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(group.variants) { variant in
                            FormatTile(model: variant, chosen: variant.id == model.id, installed: library.installed.contains(variant.id)) { onFormat(variant) }
                        }
                    }
                }
                .accessibilityElement(children: .contain).accessibilityLabel(l("Format", "格式"))
            }
            HStack(alignment: .center, spacing: 10) {
                note(model)
                Spacer(minLength: 8)
                if let terms = ModelText.terms(model), !library.installed.contains(model.id) {
                    Link(terms.title, destination: terms.url).font(.caption).foregroundStyle(.patterText)
                }
                action(model)
                Menu {
                    Button(l("Details…", "详情…")) { onDetails(model) }
                    if library.installed.contains(model.id) {
                        Button(l("Delete \(ModelText.size(model.size))…", "删除（\(ModelText.size(model.size))）…"), role: .destructive) { onDelete(model) }.disabled(running)
                    } else if model.repository != nil, library.downloads[model.id] == nil {
                        Button(l("Remove from List", "从列表中移除")) { library.cancel(model.id); library.forget(model) }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 14, height: 16) }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(QuietButtonStyle()).fixedSize()
                .help(l("More", "更多")).accessibilityLabel(l("More for \(model.name)", "\(model.name) 的更多选项"))
            }
        }
        .transition(.opacity)
    }

    @ViewBuilder private func note(_ model: ModelPreset) -> some View {
        if library.switching[model.kind] == model.id {
            let text = library.downloads[model.id] == nil && library.installed.contains(model.id)
                ? l("Patter switches to it when captions stop.", "停止字幕后将切换到此模型。")
                : library.paused.contains(model.id) && library.downloads[model.id] == nil
                    ? l("Resume below to finish downloading.", "可在下方继续下载。")
                    : l("Patter switches to it when it’s ready.", "准备就绪后将自动切换到此模型。")
            Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            let (text, warning) = ModelHardwareAdvisor.guidance(for: model, machineMemoryGB: ModelHardwareAdvisor.machineMemoryGB,
                                                                hasFourBitAlternative: group.variants.contains { $0.quantizationBits == 4 })
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
                Text(text).foregroundStyle(warning ? .primary : .secondary).fixedSize(horizontal: false, vertical: true)
            }.font(.caption)
        }
    }

    @ViewBuilder private func action(_ model: ModelPreset) -> some View {
        if library.downloads[model.id] != nil || library.switching[model.kind] == model.id && library.installed.contains(model.id) {
            EmptyView()
        } else if library.installed.contains(model.id) {
            // Without captions running, choosing it has already applied it.
            if inUse?.id != model.id { Button(l("Use After Captions Stop", "停止字幕后使用")) { onInstall(model) } }
        } else {
            Button { onInstall(model) } label: {
                Text(library.paused.contains(model.id) ? l("Resume and Use", "继续下载并使用") : l("Download and Use", "下载并使用"))
            }
            .glassButtonStyle(prominent: true)
        }
    }
}

private struct FormatTile: View {
    let model: ModelPreset
    let chosen: Bool
    let installed: Bool
    let action: () -> Void
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(ModelText.format(model)).font(.callout.weight(.semibold))
                    Spacer(minLength: 4)
                    if installed {
                        Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            .help(l("Downloaded", "已下载")).accessibilityLabel(l("Downloaded", "已下载"))
                    }
                    Text(ModelText.size(model.size)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(ModelText.tradeoff(model)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: 230, alignment: .leading)
            // Part of the content, because glass washes out what is drawn around it.
            .overlay(shape.inset(by: 1).strokeBorder(Color.patter, lineWidth: 1.5).opacity(chosen ? 1 : 0))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .glassSurface(in: shape, tint: chosen ? .patter.opacity(0.16) : nil, interactive: true)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// An optional model as a switch. Turning it on downloads the model first if it has to.
struct ModelSwitchRow: View {
    let title: String
    let detail: String
    var icon: String? = nil
    let model: ModelPreset
    @ObservedObject var library: ModelLibrary
    let isOn: Bool
    let onChange: (Bool) -> Void
    var body: some View {
        let download = library.downloads[model.id]
        HStack(spacing: 10) {
            SettingsLabel(title: title, detail: detail, icon: icon)
            Spacer(minLength: 8)
            if let download { ModelProgressRing(download: download) }
            else if !library.installed.contains(model.id) {
                Text(ModelText.size(model.size)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .help(l("Downloads when you turn it on", "开启时下载"))
            }
            Toggle(title, isOn: Binding(get: { isOn || download != nil }, set: onChange)).labelsHidden().toggleStyle(.switch)
        }
        .padding(.vertical, 2)
    }
}

import SwiftUI

/// Models by task. Each tile shows a task's current choice and opens it below.
struct ModelManagementView: View {
    @ObservedObject var library: ModelLibrary
    let running: Bool
    private let online: OnlineModels
    /// Off for previews, whose states aren't on disk.
    private let refreshes: Bool
    @State private var tab: Tab
    @State private var viewed: [String: String]
    /// The side being looked at, when it isn't the one in use.
    @State private var place: [String: Place] = [:]
    @State private var viewedDevice: UUID?
    @State private var setup: OnlineModelSheet.Start?
    /// Kept in memory for downloads from private repositories.
    @State private var token = ""
    @State private var adding = false
    @State private var details: Details?
    @State private var deletion: Deletion?

    enum Tab: String, CaseIterable, Identifiable {
        case translation, transcription, speakers, files
        var id: Self { self }
        var title: String {
            switch self {
            case .translation: l("Translation", "翻译")
            case .transcription: l("Transcription", "听写")
            case .speakers: l("Speakers", "说话人")
            case .files: l("Storage", "存储")
            }
        }
        var icon: String {
            switch self {
            case .translation: "translate"
            case .transcription: "waveform"
            case .speakers: "person.2"
            case .files: "internaldrive"
            }
        }
        /// The task that needs exactly one model.
        var kind: String? {
            switch self { case .translation: "mt"; case .transcription: "asr"; default: nil }
        }
    }
    enum Place: Hashable { case local, online }
    static let speakerKinds = ["diarization", "voiceprint", "separation", "separation3", "vad"]

    private struct Details: Identifiable {
        let model: ModelPreset, group: ModelGroup
        var id: String { model.id }
    }
    private enum Deletion: Identifiable {
        case model(ModelPreset), files([ReclaimableModel])
        var id: String {
            switch self { case .model(let model): model.id; case .files(let items): items.map(\.id).joined(separator: "/") }
        }
    }

    /// `viewed` opens a model that isn't in use, by task.
    init(library: ModelLibrary, running: Bool, online: OnlineModels = OnlineModels(), tab: Tab? = nil, viewed: [String: String] = [:], place: Place? = nil, refreshes: Bool = true) {
        self.library = library
        self.running = running
        self.refreshes = refreshes
        self.online = online
        if let place { _place = State(initialValue: ["mt": place, "asr": place]) }
        // Captions can't start without a transcription model, so open there when it is the one missing.
        _tab = State(initialValue: tab ?? ((library.ready.contains("mt") || online.config.stages.mt != nil) && !library.ready.contains("asr") && online.config.stages.asr == nil ? .transcription : .translation))
        _viewed = State(initialValue: viewed)
    }

    var body: some View {
        Form {
            if let error = library.error, !library.failures.values.contains(error) {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            }
            if let kind = tab.kind, side(kind) == .online {
                OnlineChoiceView(kind: kind, online: online, running: running, viewed: $viewedDevice, onOpen: { setup = $0 }) { taskHeader(kind) }
            } else if let kind = tab.kind {
                ModelChoiceView(kind: kind, library: library, running: running, elsewhere: online.config.device(for: kind) != nil, token: token,
                                viewed: Binding(get: { viewed[kind] }, set: { viewed[kind] = $0 }),
                                onAdd: { adding = true }, onDetails: { details = Details(model: $0, group: $1) }, onDelete: { deletion = .model($0) }) { taskHeader(kind) }
            } else if tab == .speakers {
                speakers
            } else {
                ModelStorageView(library: library, running: running) { deletion = .files($0) }
            }
        }
        .formStyle(.grouped)
        .floatingBar(edge: .top) { tiles }
        .floatingBar { ModelDownloadsBar(library: library, token: token).animation(.snappy, value: library.downloads.keys.sorted()) }
        .tint(.patter)
        .onAppear { if refreshes { library.refresh() } }
        .sheet(item: $details) { ModelDetailsSheet(model: $0.model, group: $0.group, library: library, running: running) }
        .sheet(item: $setup) { start in
            OnlineModelSheet(start: start, kind: tab.kind, running: running) { profile, kind in
                var next = online.config
                if let index = next.devices.firstIndex(where: { $0.id == profile.id }) { next.devices[index] = profile } else { next.devices.append(profile) }
                if !running, !profile.model(for: kind).isEmpty { next.use(profile.id, for: kind) }
                try online.apply(next)
                viewedDevice = running ? profile.id : nil
            }
        }
        .sheet(isPresented: $adding) {
            AddModelSheet(library: library, token: $token) { model in
                // Show it where it belongs, whichever list was open.
                if let home = Tab.allCases.first(where: { $0.kind == model.kind }) { tab = home; place[model.kind] = .local; viewed[model.kind] = model.id }
                else { tab = .speakers }
            }
        }
        .alert(deletionTitle, isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), presenting: deletion) { item in
            Button(l("Delete", "删除"), role: .destructive) {
                switch item {
                case .model(let model): library.remove(model.id); library.forget(model); viewed[model.kind] = nil
                case .files(let items): library.removeReclaimable(items)
                }
            }
            Button(l("Cancel", "取消"), role: .cancel) {}
        } message: { Text(deletionMessage($0)) }
    }

    // MARK: Tasks

    private func side(_ kind: String) -> Place { place[kind] ?? (online.config.device(for: kind) == nil ? .local : .online) }

    /// What does the task now, when that's on the side not being shown.
    private func otherSide(_ kind: String) -> String? {
        let device = online.config.device(for: kind)
        guard (device != nil) != (side(kind) == .online) else { return nil }
        return device?.name ?? library.model(inUseFor: kind)?.displayTitle
    }

    private func taskHeader(_ kind: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ModelText.purpose(kind)).foregroundStyle(.secondary)
                if let name = otherSide(kind) {
                    Text(l("\(name) stays in use until you pick one here.", "在此处选择之前，仍使用 \(name)。")).foregroundStyle(.patterText)
                }
            }
            .font(.callout).fontWeight(.regular).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Picker(l("Where it runs", "运行位置"), selection: Binding(get: { side(kind) }, set: { value in withAnimation(.snappy) { place[kind] = value; viewedDevice = nil } })) {
                Text(l("This Mac", "此 Mac")).tag(Place.local)
                Text(l("Online", "在线")).tag(Place.online)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .padding(.bottom, 4)
    }

    private var tiles: some View {
        GlassGroup(spacing: 8) {
            HStack(spacing: 8) { ForEach(Tab.allCases) { tile($0) } }
        }
        .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 10)
    }

    private func tile(_ item: Tab) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous), chosen = item == tab, current = current(item)
        return Button { withAnimation(.snappy) { tab = item } } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: item.icon).font(.system(size: 12, weight: .medium)).frame(width: 22, alignment: .leading)
                        .foregroundStyle(chosen ? AnyShapeStyle(.patterText) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
                    Text(item.title).font(.callout.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                }
                HStack(spacing: 4) {
                    if current.missing { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
                    Text(current.text).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }.font(.caption)
            }
            .padding(.horizontal, 11).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(shape.inset(by: 1).strokeBorder(Color.patter, lineWidth: 1.5).opacity(chosen ? 0.7 : 0))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .glassSurface(in: shape, tint: chosen ? .patter.opacity(0.18) : nil, interactive: true)
        .accessibilityLabel(item.title).accessibilityValue(current.text).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// The model that does a tab's task now, wherever it runs.
    private func current(_ item: Tab) -> (text: String, missing: Bool) {
        switch item {
        case .translation, .transcription:
            if let kind = item.kind, let device = online.config.device(for: kind) { return (device.name, false) }
            guard let model = library.model(inUseFor: item.kind ?? "") else { return (l("Choose a model", "请选择模型"), true) }
            return (model.displayTitle, false)
        case .speakers:
            let on = Self.speakerKinds.filter { library.model(inUseFor: $0) != nil }.count
            return (on == 0 ? l("Off", "关闭") : l("\(on) on", "已开启 \(on) 项"), false)
        case .files: return (library.totalDiskUsage == 0 ? l("Empty", "空") : ModelText.size(library.totalDiskUsage), false)
        }
    }

    // MARK: Speakers

    @ViewBuilder private var speakers: some View {
        if running { Section { RunningNotice(inset: false) } }
        Section {
            optional("diarization", icon: "person.2")
            optional("voiceprint", icon: "person.wave.2")
            let voices = library.presets.filter { $0.kind == "voiceprint" }
            if voices.count > 1, let voice = library.model(inUseFor: "voiceprint") ?? voices.first(where: { library.downloads[$0.id] != nil }) {
                Picker(selection: Binding(get: { library.switching["voiceprint"] ?? voice.id }, set: { id in if let model = voices.first(where: { $0.id == id }) { library.use(model) } })) {
                    ForEach(voices) { model in
                        Text(ModelText.summary(ModelGroup(id: model.id, kind: model.kind, title: model.name, variants: [model]))).tag(model.id)
                    }
                } label: { Text(l("Languages to recognize voices in", "声音识别的语言")).padding(.leading, 32) }
                .disabled(running)
            }
        }
        Section {
            optional("separation", icon: "person.line.dotted.person", needsSpeakers: true)
            optional("separation3", icon: "person.3", needsSpeakers: true)
        } header: { Text(l("Overlapping voices", "声音重叠")) } footer: {
            if library.model(inUseFor: "diarization") == nil {
                SettingsFooter(l("Turn on “\(ModelText.title("diarization"))” to use these.", "需先开启「\(ModelText.title("diarization"))」。"))
            }
        }
        Section { optional("vad", icon: "waveform.badge.minus") } header: { Text(l("Speech", "语音")) }
    }

    @ViewBuilder private func optional(_ kind: String, icon: String, needsSpeakers: Bool = false) -> some View {
        let models = library.presets.filter { $0.kind == kind }, inUse = library.model(inUseFor: kind)
        // What turning it on uses: the one on its way or on disk, then the recommended one.
        let model = inUse ?? models.first { library.downloads[$0.id] != nil } ?? models.first { library.installed.contains($0.id) }
            ?? models.first { $0.id == ModelHardwareAdvisor.recommendedFamily(for: kind) } ?? models.first
        if let model {
            ModelSwitchRow(title: ModelText.title(kind), detail: ModelText.purpose(kind), icon: icon, model: model, library: library, isOn: inUse != nil) { on in
                if on { library.use(model) } else if inUse != nil { library.disableOptionalModel(kind) } else { library.cancel(model.id) }
            }
            .disabled(running || needsSpeakers && inUse == nil && library.model(inUseFor: "diarization") == nil)
        }
    }

    // MARK: Deleting

    private var deletionTitle: String {
        switch deletion {
        case .model(let model): l("Delete \(model.name)?", "删除 \(model.name)？")
        case .files(let items) where items.count == 1: l("Delete \(items[0].displayName)?", "删除 \(items[0].displayName)？")
        case .files(let items): l("Delete \(items.count) unused models?", "删除 \(items.count) 项未使用的模型？")
        case nil: ""
        }
    }
    private func deletionMessage(_ item: Deletion) -> String {
        switch item {
        case .model(let model):
            let frees = l("This frees \(ModelText.size(model.size)).", "将释放 \(ModelText.size(model.size)) 空间。")
            guard library.isSelected(model) else { return frees }
            let others = library.presets.contains { $0.kind == model.kind && $0.id != model.id && library.installed.contains($0.id) }
            return frees + l(" ", "") + (others
                ? l("It is in use; Patter switches to another model you have downloaded.", "此模型正在使用，删除后将改用其他已下载的模型。")
                : l("It is in use, and “\(ModelText.title(model.kind))” needs a model to work.", "此模型正在使用，删除后「\(ModelText.title(model.kind))」将无法使用。"))
        case .files(let items):
            let frees = l("This frees \(ModelText.size(items.reduce(0) { $0 + $1.size })). The models in use stay.", "将释放 \(ModelText.size(items.reduce(0) { $0 + $1.size })) 空间，使用中的模型不受影响。")
            return items.count == 1 ? frees : frees + "\n\n" + items.map { "\($0.displayName) · \(ModelText.size($0.size))" }.joined(separator: "\n")
        }
    }
}

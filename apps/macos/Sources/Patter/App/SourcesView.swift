import AppKit
import SwiftUI
import CaptureKit

/// Pick processes, system audio or files to caption, then start or stop the session.
struct SourcesView: View {
    @ObservedObject var state: AppState
    @State private var search = ""
    @State private var showExcluded = false
    @State private var showInactive = false

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { state.automaticCaptions }, set: { state.setAutomaticCaptions($0) })) {
                    SettingsLabel(title: l("Automatic captions", "自动字幕"),
                                  detail: l("Start when a video or call plays, and stop when it ends.", "播放视频或通话时自动开始，结束后自动停止。"),
                                  icon: "play.rectangle")
                }
                .toggleStyle(.switch)
                if state.automaticCaptions { automaticRules }
                Toggle(isOn: $state.includeSystem) {
                    SettingsLabel(title: l("System audio", "系统声音"),
                                  detail: l("Follow apps as they start playing, except excluded ones.", "跟随可确认归属且正在播放的应用，遵守排除规则。"),
                                  icon: "speaker.wave.2.circle")
                }
                .toggleStyle(.switch).disabled(state.running)
            }
            let files = state.active.keys.filter(state.isFileTrack).sorted()
            if !files.isEmpty {
                Section(l("Files", "文件")) {
                    ForEach(files, id: \.self) { id in
                        HStack {
                            SettingsLabel(title: state.active[id] ?? "", icon: "waveform")
                            Spacer()
                            Button(l("Stop", "停止此路")) { state.pipeline.stop(id) }
                                .accessibilityLabel(l("Stop ", "停止 ") + (state.active[id] ?? ""))
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            }
            if !visibleInputDevices.isEmpty {
                Section(l("Audio inputs", "音频输入设备")) {
                    ForEach(visibleInputDevices) { device in inputDeviceRow(device) }
                }
            }
            Section {
                ForEach(visibleSources) { item in sourceRow(item) }
                if visibleSources.isEmpty {
                    SettingsLabel(title: search.isEmpty ? l("No apps are playing audio", "没有正在播放的应用") : l("No matching processes", "没有匹配的进程"),
                                  detail: search.isEmpty ? l("Play audio in an app, or turn on System audio.", "在应用中播放声音，或开启系统声音。") : nil,
                                  icon: search.isEmpty ? "speaker.slash" : "magnifyingglass")
                        .foregroundStyle(.secondary).padding(.vertical, 6)
                }
            } header: {
                HStack {
                    Text(search.isEmpty && !showInactive ? l("Playing audio", "正在播放的应用") : l("Apps", "应用"))
                    Spacer()
                    if search.isEmpty {
                        Button(showInactive ? l("Hide Inactive", "隐藏未播放的进程") : l("Show All", "显示全部进程")) {
                            withAnimation { showInactive.toggle() }
                        }.buttonStyle(.link).font(.callout)
                    }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .floatingBar { actionBar }
        .searchable(text: $search, placement: .toolbar, prompt: Text(l("Filter processes", "筛选进程")))
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Button(l("Open Audio Files…", "打开音频文件…")) { state.chooseFiles() }
                    Button(l("Open Separate Speaker Channels…", "按独立说话人声道打开…")) { state.chooseFiles(independentChannels: true) }
                } label: { Label(l("Audio Files", "音频文件"), systemImage: "waveform.badge.plus") }
                  primaryAction: { state.chooseFiles() }
                  .help(l("Caption audio files", "为音频文件生成字幕"))
                Button { state.refresh() } label: { Label(l("Refresh", "刷新"), systemImage: "arrow.clockwise") }
                    .help(l("Refresh audio processes", "刷新音频进程"))
                Button { showExcluded.toggle() } label: { Label(l("Excluded Sources", "已排除的来源"), systemImage: "nosign") }
                    .help(l("Excluded sources", "已排除的来源"))
                    .popover(isPresented: $showExcluded) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(l("Excluded sources", "已排除的来源")).font(.headline)
                            exclusionRows
                        }.padding().frame(minWidth: 280)
                    }
            }
        }
        .onAppear { state.refresh() }
    }

    /// Videos and calls need no list. This one is for everything else the user wants, or never wants.
    @ViewBuilder private var automaticRules: some View {
        HStack {
            SettingsLabel(title: l("Other apps", "其他应用"),
                          detail: l("Also start whenever a chosen app plays sound, such as a podcast player.", "所选应用只要播放声音就自动开始，例如播客应用。"),
                          icon: "plus.app")
            Spacer()
            Button(l("Add App…", "添加应用…")) { state.chooseAutomaticApplications() }
        }
        ForEach(state.automaticRules.keys.sorted(), id: \.self) { id in
            HStack {
                ApplicationLabel(identity: id)
                Spacer()
                if state.blocked.contains(id) { StatusBadge(text: l("Excluded", "已排除"), tint: .secondary) }
                rulePicker(for: id).labelsHidden().fixedSize()
            }
            .padding(.leading, 32)
        }
    }

    private func rulePicker(for application: String) -> some View {
        Picker(l("Automatic captions", "自动字幕"), selection: Binding(
            get: { state.automaticRules[application] }, set: { state.setAutomaticRule($0, for: application) }
        )) {
            Text(l("For videos and calls", "仅视频与通话")).tag(AutomaticPlayback.Rule?.none)
            Text(l("Whenever it plays sound", "播放任何声音时")).tag(AutomaticPlayback.Rule?.some(.always))
            Text(l("Never", "从不")).tag(AutomaticPlayback.Rule?.some(.never))
        }
    }

    private var visibleInputDevices: [AudioInputDevice] {
        state.inputDevices.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
        }
    }

    private func inputDeviceRow(_ device: AudioInputDevice) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { state.selectedInputs[device.id] != nil || state.isInputEnrolled(device) },
                set: { _ in state.toggleInput(device) }
            )) {
                Text(device.name)
            }.labelsHidden().toggleStyle(.checkbox)
            Image(systemName: device.channelCount >= 2 ? "mic.and.signal.meter" : "mic")
                .font(.system(size: 18)).foregroundStyle(.secondary).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: "\(device.channelCount) ch · \(Int((device.sampleRate / 1000).rounded())) kHz")
                    if device.isDefaultInput { Text(l("Default", "默认")) }
                    if state.independentChannels(device) { Text(l("Ch 1 / Ch 2", "分轨 1 / 2")) }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if state.isInputEnrolled(device) {
                StatusBadge(text: l("Captioning", "字幕中"), tint: .accentColor)
            }
            if device.channelCount >= 2 {
                Menu {
                    Toggle(l("Separate channel 1 and channel 2", "分离声道 1 与声道 2"), isOn: Binding(
                        get: { state.independentChannels(device) },
                        set: { state.setIndependentChannels($0, for: device) }
                    )).disabled(state.isInputEnrolled(device))
                    ForEach(state.inputChannelLanes(device), id: \.id) { lane in
                        Button(lane.channel == 0 ? l("Stop channel 1", "停止声道 1") : l("Stop channel 2", "停止声道 2")) {
                            state.pipeline.stop(lane.id)
                        }
                    }
                } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(l("Options for ", "输入选项，") + device.name)
            }
        }
        .padding(.vertical, 3)
    }

    private var visibleSources: [AudioProcessSource] {
        state.sources.filter {
            if !search.isEmpty { return $0.name.localizedCaseInsensitiveContains(search) || String($0.pid).contains(search) }
            return showInactive || $0.isRunningOutput || state.selected[$0.id] != nil || state.isEnrolled($0)
        }
    }

    private func sourceRow(_ item: AudioProcessSource) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { state.selected[item.id] != nil || state.isEnrolled(item) }, set: { _ in state.toggle(item) })) {
                Text(item.name)
            }.labelsHidden().toggleStyle(.checkbox).disabled(state.isBlocked(item))
            // A helper has no icon of its own.
            if let icon = item.application.map({ NSWorkspace.shared.icon(forFile: $0.path) }) ?? NSRunningApplication(processIdentifier: item.pid)?.icon {
                Image(nsImage: icon).resizable().frame(width: 28, height: 28)
            } else {
                Image(systemName: "app.dashed").font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: "PID \(item.pid)")
                    if state.independentChannels(item) { Text(l("Left / Right", "左右分轨")) }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if state.isBlocked(item) { StatusBadge(text: l("Excluded", "已排除"), tint: .secondary) }
            else if state.isEnrolled(item) { StatusBadge(text: l("Captioning", "字幕中"), tint: .accentColor) }
            else if item.isRunningOutput {
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
                    .accessibilityLabel(l("Playing", "正在播放"))
            }
            Menu {
                Toggle(l("Separate left and right speakers", "左右声道各一位说话人"), isOn: Binding(
                    get: { state.independentChannels(item) },
                    set: { state.setIndependentChannels($0, for: item) }
                )).disabled(state.isEnrolled(item) || state.isBlocked(item))
                    .help(l("Use when each speaker already occupies a separate channel. Mono audio appears in both channels.",
                            "用于两位发言人本来就各占一个声道的来源。单声道内容会在左右两路重复。"))
                ForEach(state.channelLanes(item), id: \.id) { lane in
                    Button(lane.channel == 0 ? l("Stop left channel", "停止左声道") : l("Stop right channel", "停止右声道")) {
                        state.pipeline.stop(lane.id)
                    }
                }
                Divider()
                if state.automaticCaptions, let application = item.application { rulePicker(for: application.bundleID) }
                Button(l("Exclude this source", "排除此来源")) { state.exclude(item) }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(l("Options for ", "来源选项，") + item.name)
        }
        .padding(.vertical, 3)
    }

    /// Language choice and the primary action float over the bottom of the list.
    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.captionPowerMode != .normal {
                Label(state.captionPowerMode == .hot
                      ? l("While your Mac cools, local captions appear after each phrase.", "Mac 正在降温，本机字幕将逐句显示。")
                      : l("Low Power Mode reduces interim caption updates.", "低电量模式下，字幕草稿的刷新频率会降低。"),
                      systemImage: state.captionPowerMode == .hot ? "thermometer.medium" : "leaf")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassSurface(in: Capsule())
            }
            GlassGroup {
                HStack(spacing: 10) {
                    TranslationLanguagePicker(target: $state.target).fixedSize().disabled(state.running)
                        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 5)
                        .glassSurface(in: Capsule())
                    Spacer()
                    Button {
                        if state.running { state.stopAll() } else { state.start() }
                    } label: {
                        Label(state.running ? l("Stop Captions", "停止字幕") : l("Start Captions", "开始字幕"),
                              systemImage: state.running ? "stop.fill" : "play.fill")
                            .padding(.horizontal, 6)
                    }
                    .glassButtonStyle(prominent: true).controlSize(.large)
                    .tint(state.running ? .red : .accentColor)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!state.running && !state.canStart)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    @ViewBuilder private var exclusionRows: some View {
        if state.blocked.isEmpty {
            Text(l("No exclusions", "暂无排除项")).foregroundStyle(.secondary)
        }
        ForEach(state.blocked.sorted(), id: \.self) { id in
            HStack {
                Text(verbatim: id)
                Spacer()
                Button(l("Allow", "重新允许")) { state.allow(id) }
                    .accessibilityLabel(l("Allow ", "重新允许 ") + id)
            }
        }
    }
}

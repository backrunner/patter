import SwiftUI

struct TranscriptView: View {
    @ObservedObject var state: AppState
    @State private var filter: UInt64?
    @State private var search = ""
    @State private var confirmClear = false
    private struct HistoryList: Identifiable {
        let id = UUID()
        let sessions: [ArchivedSession]
    }
    @State private var presentedHistory: HistoryList?
    @State private var historical: ArchivedSession?
    @State private var savedLines: [Caption] = []
    @State private var loading = false
    @State private var savedSources: [UInt64: String] = [:]
    @State private var historyPage = 0
    @State private var hasNextPage = false
    @State private var following = true
    @State private var exporting = false
    private let pageSize = 200
    private struct HistoryRequest: Equatable {
        var session: String?
        var filter: UInt64?
        var search: String
        var page: Int
    }

    var body: some View {
        let rows = historical == nil ? state.captions : savedLines
        let labels = historical == nil ? Dictionary(rows.map { ($0.sourceID, $0.source) }, uniquingKeysWith: { _, new in new }) : savedSources
        let lines = historical == nil ? rows.filter { (filter == nil || filter == $0.sourceID) && $0.matchesTranscript(search) } : rows
        let origin = historical?.origin ?? state.transcriptOrigin ?? 0
        let request = HistoryRequest(session: historical?.id, filter: filter, search: search, page: historyPage)
        VStack(spacing: 0) {
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if lines.isEmpty {
                ContentUnavailableView(search.isEmpty ? l("No captions", "暂无字幕") : l("No matching captions", "没有匹配的字幕"),
                                       systemImage: search.isEmpty ? "text.bubble" : "magnifyingglass")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                  List(lines) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(row.source).fontWeight(.medium)
                            Text(AppState.timestamp(row.start, from: origin)).monospacedDigit()
                        }.font(.caption).foregroundStyle(.secondary)
                        if row.speakerTurns.isEmpty {
                            Text(row.text)
                            if let translation = row.translation, translation != row.text { Text(translation).fontWeight(.medium) }
                        } else {
                            ForEach(Array(row.speakerTurns.enumerated()), id: \.offset) { _, turn in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(turn.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Text(turn.text)
                                    if let translation = turn.translation, translation != turn.text { Text(translation).fontWeight(.medium) }
                                }
                            }
                        }
                    }.textSelection(.enabled).padding(.vertical, 5).id(row.id)
                  }
                  .background(TranscriptScrollObserver { if historical == nil { following = false } })
                  .onChange(of: lines.last?.id, initial: true) { _, id in
                      if historical == nil && following, let id { proxy.scrollTo(id, anchor: .bottom) }
                  }
                  .onChange(of: following) { _, value in
                      if value, let id = lines.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                  }
                }
            }
        }
        .floatingBar(edge: .top) {
            if let historical {
                HStack(spacing: 10) {
                    Label(historical.date.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                    Spacer()
                    Button(l("Return to Current Session", "返回当前会话")) { self.historical = nil; filter = nil; savedLines = []; following = true }
                        .glassButtonStyle()
                }
                .font(.callout).padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
                .glassSurface(in: Capsule())
                .padding(.horizontal, 16).padding(.vertical, 8)
            } else if state.trimmedLines > 0 || rows.count >= state.transcriptLimit * 4 / 5 {
                Text(l("Live view keeps the latest \(state.transcriptLimit) captions. Open Saved Sessions for earlier captions recorded with local history enabled.",
                       "实时视图最多保留最近 \(state.transcriptLimit) 段。开启本机保存期间的较早定稿可在「已保存的会话」查看。"))
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .floatingBar {
            // A single pill: page through a saved session, or follow the live one.
            Group {
                if historical != nil {
                    GlassGroup {
                        HStack(spacing: 6) {
                            Button { historyPage -= 1 } label: { Image(systemName: "chevron.left") }
                                .disabled(historyPage == 0 || loading).help(l("Previous page", "上一页"))
                            Text("\(historyPage + 1)").monospacedDigit().frame(minWidth: 28)
                            Button { historyPage += 1 } label: { Image(systemName: "chevron.right") }
                                .disabled(!hasNextPage || loading).help(l("Next page", "下一页"))
                        }.glassButtonStyle()
                    }
                } else if !lines.isEmpty {
                    Button { following.toggle() } label: {
                        Label(following ? l("Pause Following", "暂停跟随") : l("Jump to Latest", "回到最新"),
                              systemImage: following ? "pause.fill" : "arrow.down.to.line")
                    }.glassButtonStyle(prominent: !following)
                }
            }
            .padding(.vertical, 12)
        }
        .searchable(text: $search, placement: .toolbar, prompt: Text(l("Search transcript", "搜索记录")))
        .toolbar {
            ToolbarItemGroup {
                Picker(selection: $filter) {
                    Text(l("All Sources", "全部来源")).tag(UInt64?.none)
                    ForEach(labels.keys.sorted(), id: \.self) { id in Text(labels[id] ?? "").tag(Optional(id)) }
                } label: { Label(l("Source", "来源"), systemImage: "line.3.horizontal.decrease") }
                .help(l("Show one source", "只看一个来源"))
                Button { Task { await openHistory() } } label: { Label(l("Saved Sessions", "已保存的会话"), systemImage: "clock.arrow.circlepath") }
                    .help(l("Saved sessions", "已保存的会话"))
                Menu {
                    ForEach(TranscriptFormat.allCases, id: \.self) { format in
                        Button(format == .txt ? l("Text (.txt)", "文本 (.txt)") :
                               format == .srt ? l("SubRip by source (.srt)", "按来源导出 SubRip (.srt)") :
                                                l("WebVTT by source (.vtt)", "按来源导出 WebVTT (.vtt)")) {
                            let split = format != .txt && filter == nil && labels.count > 1
                            guard let url = TranscriptExport.destination(format: format, split: split) else { return }
                            let session = historical, source = filter, query = search
                            exporting = true
                            Task {
                                defer { exporting = false }
                                do {
                                    if let session {
                                        try await state.archive.export(session, source: source, search: query, format: format, split: split, to: url)
                                    } else {
                                        try await Task.detached(priority: .utility) {
                                            let sorted = split ? lines.sorted { ($0.sourceID, $0.start) < ($1.sourceID, $1.start) } : lines
                                            try TranscriptExport.write(to: url, format: format, split: split, origin: origin) { append in
                                                for row in sorted { try append(row) }
                                            }
                                        }.value
                                    }
                                } catch { state.issue = error.localizedDescription }
                            }
                        }
                    }
                } label: { Label(l("Export", "导出"), systemImage: "square.and.arrow.up") }
                    .help(l("Export transcript", "导出转写记录"))
                    .disabled(lines.isEmpty || exporting || loading)
                Button(role: .destructive) { confirmClear = true } label: {
                    Label(historical == nil ? l("Clear", "清空") : l("Delete Session", "删除会话"), systemImage: "trash")
                }
                .help(historical == nil ? l("Clear transcript", "清空转写记录") : l("Delete this saved session", "删除这个已保存的会话"))
                .disabled(historical == nil && (rows.isEmpty || state.running))
            }
        }
        .onChange(of: filter) { _, _ in historyPage = 0 }
        .onChange(of: search) { _, _ in historyPage = 0 }
        .task(id: request) {
            guard let id = request.session else { loading = false; return }
            loading = true
            do {
                if !request.search.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                let names = try await state.archive.sourceNames(in: id)
                let result = try await state.archive.lines(in: id, source: request.filter, search: request.search,
                                                           offset: request.page * pageSize, limit: pageSize + 1)
                try Task.checkCancellation()
                savedSources = names; savedLines = Array(result.prefix(pageSize)); hasNextPage = result.count > pageSize
                loading = false
            } catch {
                if !Task.isCancelled { state.issue = error.localizedDescription; loading = false }
            }
        }
        .confirmationDialog(l("Remove this transcript?", "移除这份转写记录？"), isPresented: $confirmClear) {
            Button(l("Remove", "移除"), role: .destructive) {
                if let historical {
                    Task {
                        do { try await state.deleteArchivedSession(historical.id); self.historical = nil; filter = nil; savedLines = [] }
                        catch { state.issue = error.localizedDescription }
                    }
                } else { state.clearTranscript() }
            }
        }
        .sheet(item: $presentedHistory) { history in
            VStack(alignment: .leading, spacing: 12) {
                Text(l("Saved sessions", "已保存的会话")).font(.title3.weight(.semibold))
                if history.sessions.isEmpty {
                    ContentUnavailableView(l("No saved sessions", "暂无已保存会话"), systemImage: "clock",
                                           description: Text(l("Enable local history in Privacy settings to save future captions.", "在隐私设置中开启本机保存后，新的定稿将显示在这里。")))
                } else {
                    List(history.sessions) { session in
                        Button {
                            filter = nil; search = ""; historyPage = 0; historical = session; savedLines = []; loading = true; presentedHistory = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(session.date.formatted(date: .abbreviated, time: .standard))
                                Text(session.sources + " · \(session.count)").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain).padding(.vertical, 4)
                    }
                }
                HStack { Spacer(); Button(l("Done", "完成")) { presentedHistory = nil }.keyboardShortcut(.cancelAction) }
            }.padding(20).frame(width: 420, height: 340)
        }
    }
    private func openHistory() async {
        do { presentedHistory = HistoryList(sessions: try await state.archive.sessions()) }
        catch { state.issue = error.localizedDescription }
    }
}

/// AppKit identifies user-initiated scrolling independently of scrollTo().
/// Only scroll views inside this transcript's bounds may pause its live follow.
private struct TranscriptScrollObserver: NSViewRepresentable {
    var pause: () -> Void
    final class ObserverView: NSView {
        var pause: (() -> Void)?
        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self)
            guard window != nil else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                name: NSScrollView.willStartLiveScrollNotification, object: nil)
        }
        @objc private func scrolled(_ note: Notification) {
            guard let scroll = note.object as? NSScrollView, scroll.window === window,
                  convert(scroll.bounds, from: scroll).intersects(bounds) else { return }
            pause?()
        }
    }
    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ view: ObserverView, context: Context) { view.pause = pause }
}

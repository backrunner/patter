import SwiftUI

struct HistoryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var favorites = false
    @State private var search = ""
    @State private var confirm = false

    private var items: [Entry] {
        app.history.entries.filter {
            (!favorites || $0.starred) &&
                (search.trimmed.isEmpty || $0.source.localizedStandardContains(search.trimmed) || $0.result.localizedStandardContains(search.trimmed))
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(l("History", "记录"), selection: $favorites) {
                    Text(l("All", "全部")).tag(false)
                    Text(l("Favorites", "收藏")).tag(true)
                }.pickerStyle(.segmented).contentColumn().padding(.vertical, 10)
                if !items.isEmpty {
                    List {
                        ForEach(items) { entry in
                            HStack(spacing: 6) {
                                Button { app.display(entry); dismiss() } label: {
                                    VStack(alignment: .leading, spacing: 7) {
                                        HStack {
                                            Text(entry.pair.from.short + " → " + entry.pair.to.short)
                                            Spacer()
                                            Text(entry.date, format: .dateTime.month().day().hour().minute())
                                        }.font(.caption).foregroundStyle(.secondary)
                                        Text(entry.source).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                        Text(entry.result).font(.body.weight(.medium)).lineLimit(3)
                                    }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                StarButton(entry: entry)
                            }
                            .swipeActions {
                                Button(l("Delete", "删除"), systemImage: "trash", role: .destructive) { app.history.remove(entry.id) }
                            }
                            .contextMenu {
                                Button(l("Copy translation", "复制译文"), systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.result }
                                ShareLink(item: entry.source + "\n" + entry.result)
                            }
                        }
                    }.scrollContentBackground(.hidden)
                } else if !search.trimmed.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView {
                        Label(favorites ? l("No favorites", "还没有收藏") : l("No history", "还没有记录"),
                              systemImage: favorites ? "star" : "clock")
                    } description: {
                        Text(favorites || app.settings.saveHistory
                             ? l("Tap the star on a translation to keep it here.", "点按译文旁的星标即可收藏。")
                             : l("Only favorites are saved. Turn on history to keep other translations on this device.",
                                 "目前只保留收藏。开启历史记录后，其他译文也会保存在此设备。"))
                    } actions: {
                        if !app.settings.saveHistory && !favorites {
                            Button(l("Privacy settings", "隐私设置")) { dismiss(); app.openSettings(.privacy) }.glassButtonStyle()
                        }
                    }
                }
            }
            .background(WorkspaceBackground())
            .navigationTitle(l("History", "记录"))
            .searchable(text: $search, prompt: l("Search both languages", "搜索原文和译文"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !app.history.entries.isEmpty {
                        Button(l("Clear history", "清空记录"), systemImage: "trash") { confirm = true }
                    }
                }
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
            }
            .confirmationDialog(l("Clear saved history?", "清空历史记录？"), isPresented: $confirm, titleVisibility: .visible) {
                Button(l("Keep favorites", "保留收藏，清除其他记录"), role: .destructive) { app.history.clear(keepStars: true) }
                Button(l("Delete everything", "全部删除"), role: .destructive) { app.history.clear(keepStars: false) }
            }
        }
    }
}

struct RecentTranslations: View {
    @Environment(AppModel.self) private var app
    let showAll: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(l("Recent", "最近翻译")).font(.headline)
                Spacer()
                Button(l("See all", "全部"), action: showAll).font(.subheadline).tint(Color.jadeText)
            }.padding(.horizontal, 5).frame(minHeight: 36)
            VStack(spacing: 0) {
                ForEach(app.history.entries.prefix(3)) { entry in
                    if entry.id != app.history.entries.first?.id { Divider().padding(.leading, 18) }
                    HStack(spacing: 4) {
                        Button { app.display(entry) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.source).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                Text(entry.result).font(.body.weight(.medium)).lineLimit(2)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        ListenButton(value: entry.result, language: entry.pair.to)
                    }.padding(.leading, 18).padding(.trailing, 6).padding(.vertical, 13)
                }
            }.paper()
        }
    }
}

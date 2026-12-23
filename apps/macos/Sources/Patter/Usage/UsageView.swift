import Charts
import SwiftUI

/// The calendar periods the page can show, and how finely each is divided.
enum UsageRange: String, CaseIterable, Identifiable {
    case day, week, month, year
    var id: Self { self }
    var title: String {
        switch self { case .day: l("Day", "日"); case .week: l("Week", "周"); case .month: l("Month", "月"); case .year: l("Year", "年") }
    }
    var component: Calendar.Component { switch self { case .day: .day; case .week: .weekOfYear; case .month: .month; case .year: .year } }
    var bucket: Calendar.Component { switch self { case .day: .hour; case .week, .month: .day; case .year: .month } }

    func interval(containing date: Date, calendar: Calendar = .current) -> DateInterval {
        calendar.dateInterval(of: component, for: date) ?? DateInterval(start: date, duration: 86_400)
    }
    func move(_ date: Date, by value: Int, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: component, value: value, to: interval(containing: date, calendar: calendar).start) ?? date
    }
    func label(_ interval: DateInterval) -> String {
        switch self {
        case .day: interval.start.formatted(.dateTime.weekday(.wide).month().day())
        case .week: (interval.start..<interval.end.addingTimeInterval(-1)).formatted(.interval.month().day())
        case .month: interval.start.formatted(.dateTime.year().month(.wide))
        case .year: interval.start.formatted(.dateTime.year())
        }
    }
}

enum UsageGrouping: String, CaseIterable, Identifiable {
    case model, provider
    var id: Self { self }
    var title: String { self == .model ? l("Model", "模型") : l("Provider", "提供方") }
    func key(_ row: UsageRow) -> UsageSeries { UsageSeries(provider: row.provider, model: self == .model ? row.model : nil) }
}

struct UsageSeries: Hashable {
    let provider: String
    let model: String?
    var providerTitle: String { provider.isEmpty ? l("This Mac", "此 Mac") : provider }
    var title: String { model.map { provider.isEmpty ? ModelNames.title($0) : $0 } ?? providerTitle }
}

/// Everything the page draws, computed once per load.
struct UsageSummary {
    struct Column: Identifiable {
        struct Part { let slot: Int; let tokens: Int }
        let date: Date
        let parts: [Part]
        var id: Date { date }
        var total: Int { parts.reduce(0) { $0 + $1.tokens } }
    }
    struct Line: Identifiable { let series: UsageSeries; let slot: Int; var row: UsageRow; var id: UsageSeries { series } }

    static let other = 8
    let columns: [Column]
    let lines: [Line]
    let total: UsageRow

    /// `known` lists every series by first use. A series keeps its color as others come and go;
    /// past eight, the smallest share one neutral color.
    init(_ rows: [UsageRow], known: [UsageSeries], grouping: UsageGrouping, range: UsageRange, interval: DateInterval, calendar: Calendar = .current) {
        func add(_ row: UsageRow, to sum: inout UsageRow) {
            sum.requests += row.requests; sum.input += row.input; sum.output += row.output
            sum.cached += row.cached; sum.estimated += row.estimated; sum.audioSeconds += row.audioSeconds
        }
        var bySeries: [UsageSeries: UsageRow] = [:]
        var byDate: [Date: [UsageSeries: Int]] = [:]
        var total = UsageRow(time: interval.start, provider: "", model: "")
        for row in rows {
            let key = grouping.key(row)
            add(row, to: &bySeries[key, default: UsageRow(time: interval.start, provider: row.provider, model: row.model)])
            add(row, to: &total)
            let start = calendar.dateInterval(of: range.bucket, for: row.time)?.start ?? row.time
            byDate[start, default: [:]][key, default: 0] += row.tokens
        }
        let ranked = bySeries.keys.sorted { (bySeries[$0]!.tokens, $1.title) > (bySeries[$1]!.tokens, $0.title) }
        let order = Dictionary(known.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        var slots: [UsageSeries: Int] = [:]
        var free = Set(0..<Self.other)
        for key in ranked.prefix(Self.other) { if let index = order[key], free.remove(index) != nil { slots[key] = index } }
        for key in ranked.prefix(Self.other) where slots[key] == nil { if let next = free.min() { free.remove(next); slots[key] = next } }
        func slot(_ key: UsageSeries) -> Int { slots[key] ?? Self.other }

        columns = byDate.keys.sorted().map { date in
            var parts = [Int](repeating: 0, count: Self.other + 1)
            for (key, tokens) in byDate[date]! { parts[slot(key)] += tokens }
            return Column(date: date, parts: parts.enumerated().filter { $0.element > 0 }.map { .init(slot: $0.offset, tokens: $0.element) })
        }
        lines = ranked.map { Line(series: $0, slot: slot($0), row: bySeries[$0]!) }
        self.total = total
    }
}

/// What translation consumed, by model or provider, for a day, week, month or year.
struct UsageView: View {
    var ledger = UsageLedger.shared
    @AppStorage("usageRange") private var range = UsageRange.week
    @AppStorage("usageGrouping") private var grouping = UsageGrouping.model
    @State private var anchor = Date()
    @State private var rows: [UsageRow] = []
    @State private var known: [UsageRow] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var confirming = false
    @State private var pointer: Date?
    @Environment(\.colorScheme) private var scheme

    private var interval: DateInterval { range.interval(containing: anchor) }
    private var summary: UsageSummary {
        var seen = Set<UsageSeries>()
        return UsageSummary(rows, known: known.map(grouping.key).filter { seen.insert($0).inserted }, grouping: grouping, range: range, interval: interval)
    }

    var body: some View {
        let summary = summary
        Form {
            Section {
                controls
                figures(summary.total)
                chart(summary)
            } footer: {
                if summary.total.estimated > 0 {
                    SettingsFooter(l("≈ Local models and some services don't report tokens. Those counts are estimated from the text.",
                                     "≈ 本地模型和部分服务不返回 Token 数，这部分根据文字估算。"))
                }
            }
            if !summary.lines.isEmpty { Section { table(summary) } header: { Text(grouping.title) } }
            Section {
                LabeledContent {
                    Button(l("Clear…", "清除…"), role: .destructive) { confirming = true }.disabled(known.isEmpty)
                } label: {
                    SettingsLabel(title: l("Usage history", "用量记录"),
                                  detail: l("Counts only, kept on this Mac. No text is stored.", "仅在本机保存计数，不保存任何文字。"))
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(l("Clear all usage history?", "清除全部用量记录？"), isPresented: $confirming) {
            Button(l("Clear History", "清除记录"), role: .destructive) { Task { await perform { try await ledger.clear() } } }
        } message: { Text(l("This can't be undone.", "此操作无法撤销。")) }
        .task(id: [range.rawValue, String(anchor.timeIntervalSince1970)]) {
            while !Task.isCancelled {
                await perform {}
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func perform(_ change: () async throws -> Void) async {
        do {
            try await change()
            let interval = interval
            let result = try await ledger.rows(from: interval.start, to: interval.end)
            let series = try await ledger.series()
            guard !Task.isCancelled else { return }
            rows = result; known = series; loaded = true; error = nil
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Picker(l("Period", "时间范围"), selection: $range) { ForEach(UsageRange.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).fixedSize()
            Button { anchor = range.move(anchor, by: -1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel(l("Previous period", "上一时段"))
            Text(range.label(interval)).monospacedDigit().lineLimit(1).frame(minWidth: 110)
            Button { anchor = range.move(anchor, by: 1) } label: { Image(systemName: "chevron.right") }
                .disabled(interval.end > Date()).accessibilityLabel(l("Next period", "下一时段"))
            Spacer(minLength: 0)
            Picker(l("Group by", "分组方式"), selection: $grouping) { ForEach(UsageGrouping.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.menu).fixedSize()
        }
        .labelsHidden().buttonStyle(.borderless)
    }

    private func figures(_ total: UsageRow) -> some View {
        HStack(alignment: .top, spacing: 0) {
            figure(l("Tokens", "Token 总数"), tokens(total.tokens, estimated: total.estimated > 0))
            figure(l("Input", "输入"), tokens(total.input))
            figure(l("Output", "输出"), tokens(total.output))
            figure(l("Requests", "请求"), total.requests.formatted(.number.notation(.compactName)))
        }
        .padding(.vertical, 2)
    }
    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private func tokens(_ value: Int, estimated: Bool = false) -> String {
        (estimated ? "≈ " : "") + (value < 10_000 ? value.formatted() : value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))))
    }

    @ViewBuilder private func chart(_ summary: UsageSummary) -> some View {
        if summary.total.tokens == 0 {
            ContentUnavailableView {
                Label(loaded ? l("No tokens used", "暂无用量") : l("Loading…", "正在载入…"), systemImage: "chart.bar.xaxis")
            } description: {
                if loaded { Text(l("Translate something, or choose another period.", "翻译一些内容，或选择其他时段。")) }
            }
            .frame(height: 220)
        } else {
            let peak = summary.columns.map(\.total).max() ?? 1
            // Two points of surface between stacked parts, in token units.
            let gap = Double(peak) * 2 / 190
            let selected = pointer.flatMap { date in
                Calendar.current.dateInterval(of: range.bucket, for: date).flatMap { bucket in summary.columns.first { $0.date == bucket.start } }
            }
            Chart {
                ForEach(summary.columns) { column in
                    ForEach(Array(stack(column, gap: gap).enumerated()), id: \.offset) { _, part in
                        BarMark(x: .value(l("Time", "时间"), column.date, unit: range.bucket),
                                yStart: .value("Start", part.start), yEnd: .value(l("Tokens", "Token"), part.end),
                                width: .fixed(range == .day ? 12 : range == .month ? 11 : 24))
                            .foregroundStyle(color(part.slot))
                            .clipShape(UnevenRoundedRectangle(topLeadingRadius: part.last ? 4 : 0, topTrailingRadius: part.last ? 4 : 0))
                            .opacity(selected == nil || selected?.date == column.date ? 1 : 0.45)
                            .accessibilityLabel(column.date.formatted(date: .abbreviated, time: range == .day ? .shortened : .omitted))
                            .accessibilityValue(name(part.slot, summary) + " " + part.tokens.formatted())
                    }
                }
                if let selected {
                    RuleMark(x: .value(l("Time", "时间"), selected.date, unit: range.bucket)).foregroundStyle(.clear)
                        .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { tooltip(selected, summary) }
                }
            }
            .chartXScale(domain: interval.start...interval.end)
            .chartXSelection(value: $pointer)
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Color(nsColor: .separatorColor))
                    AxisValueLabel { if let count = value.as(Double.self) { Text(tokens(Int(count))).monospacedDigit() } }
                }
            }
            .chartXAxis {
                switch range {
                case .day: AxisMarks(values: .stride(by: .hour, count: 6)) { _ in AxisValueLabel(format: .dateTime.hour()) }
                case .week: AxisMarks(values: .stride(by: .day)) { _ in AxisValueLabel(format: .dateTime.weekday(.abbreviated), centered: true) }
                case .month: AxisMarks(values: .stride(by: .day, count: 7)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated).day()) }
                case .year: AxisMarks(values: .stride(by: .month)) { _ in AxisValueLabel(format: .dateTime.month(.narrow), centered: true) }
                }
            }
            .frame(height: 220)
            .accessibilityLabel(l("Tokens over time", "Token 用量趋势"))
            if summary.lines.count > 1 { legend(summary) }
        }
    }

    private struct Segment { let slot: Int; let tokens: Int; let start: Double; let end: Double; let last: Bool }
    private func stack(_ column: UsageSummary.Column, gap: Double) -> [Segment] {
        var base = 0.0
        return column.parts.enumerated().map { index, part in
            let start = base, end = base + Double(part.tokens)
            base = end
            let last = index == column.parts.count - 1
            return Segment(slot: part.slot, tokens: part.tokens, start: start, end: last ? end : max(start, end - gap), last: last)
        }
    }

    private func legend(_ summary: UsageSummary) -> some View {
        let slots = Set(summary.lines.map(\.slot)).sorted()
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(slots, id: \.self) { slot in key(slot, name(slot, summary)) }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
    private func key(_ slot: Int, _ title: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color(slot)).frame(width: 9, height: 9).accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle)
        }
    }
    private func name(_ slot: Int, _ summary: UsageSummary) -> String {
        slot == UsageSummary.other ? l("Other", "其他") : summary.lines.first { $0.slot == slot }?.series.title ?? ""
    }
    private func tooltip(_ column: UsageSummary.Column, _ summary: UsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(range == .day ? column.date.formatted(.dateTime.hour()) : range == .year ? column.date.formatted(.dateTime.month(.wide))
                 : column.date.formatted(.dateTime.weekday().month().day())).foregroundStyle(.secondary)
            ForEach(column.parts, id: \.slot) { part in
                HStack(spacing: 12) {
                    key(part.slot, name(part.slot, summary))
                    Spacer(minLength: 0)
                    Text(part.tokens.formatted()).monospacedDigit()
                }
            }
            if column.parts.count > 1 {
                Divider()
                HStack { Text(l("Total", "合计")); Spacer(); Text(column.total.formatted()).monospacedDigit() }.fontWeight(.medium)
            }
        }
        .font(.caption).padding(8).frame(width: 210)
        .background(.background, in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 0.5))
    }

    private func table(_ summary: UsageSummary) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 9) {
            GridRow {
                Text(grouping.title).gridColumnAlignment(.leading)
                Text(l("Input", "输入")); Text(l("Cached", "缓存")); Text(l("Output", "输出")); Text(l("Total", "合计"))
                Text(l("Requests", "请求")); Text(l("Audio", "音频"))
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(summary.lines) { line in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    VStack(alignment: .leading, spacing: 1) {
                        key(line.slot, line.series.title)
                        if grouping == .model { Text(line.series.providerTitle).font(.caption).foregroundStyle(.secondary).padding(.leading, 15) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    number(line.row.input); number(line.row.cached); number(line.row.output)
                    Text(line.row.tokens == 0 ? "–" : (line.row.estimated > 0 ? "≈ " : "") + line.row.tokens.formatted())
                    number(line.row.requests)
                    Text(line.row.audioSeconds < 1 ? "–" : Duration.seconds(line.row.audioSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)))
                }
                .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity)
    }
    private func number(_ value: Int) -> Text { Text(value == 0 ? "–" : value.formatted()) }

    // Eight hues validated for adjacent color-vision separation in each appearance, then gray.
    private static let light: [UInt32] = [0x257DE0, 0xF47230, 0x00B894, 0xF2A600, 0xEE7FAC, 0x008A17, 0x6A4CE2, 0xEC4647, 0x8E8E93]
    private static let dark: [UInt32] = [0x338CED, 0xE76624, 0x00A888, 0xD28E05, 0xE24D8B, 0x0AAC23, 0x9887EF, 0xEB6263, 0x8E8E93]
    private func color(_ slot: Int) -> Color {
        let hex = (scheme == .dark ? Self.dark : Self.light)[min(slot, UsageSummary.other)]
        return Color(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

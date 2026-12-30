import SwiftUI
import AppKit

struct WorkReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var period = ReviewPeriod.week
    @State private var start = ReviewPeriod.week.dates().0
    @State private var end = ReviewPeriod.week.dates().1
    @State private var project = ""
    @State private var agent = ""
    @State private var category = ""
    @State private var query = ""
    @State private var items = [ReviewTurn]()
    @State private var selected: DataCollector.HistoryEntry?
    @State private var loading = true
    @State private var refresh = UUID()
    @State private var report = WorkReview.Report()
    private var groups: [WorkReview.Group] { report.groups }
    @State private var job: Task<Void, Never>?
    @State private var failure = ""
    @State private var confirm = false

    private var range: Range<Date> {
        let c = Calendar.current
        let lower = c.startOfDay(for: start)
        return lower..<max(lower, c.date(byAdding: .day, value: 1, to: c.startOfDay(for: end))!)
    }
    private var filtered: [ReviewTurn] {
        items.filter { t in
            (project.isEmpty || t.entry.project == project) && (agent.isEmpty || t.entry.kind == agent)
                && (category.isEmpty || t.category == category)
                && (query.isEmpty || [t.question, t.answer, t.entry.title].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    private func reset() {
        job?.cancel()
        job = nil
        report = WorkReview.Report()
        failure = ""
    }
    private func generate(_ rows: [ReviewTurn]) {
        reset()
        job = Task { @MainActor in
            do {
                let results = try await WorkReview.summarize(rows) { update in
                    if !Task.isCancelled { report = update }
                }
                guard !Task.isCancelled else { return }
                report = results
                if let first = results.errors.first {
                    failure = "\(results.failed.count) 条未归纳 · \(first)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            job = nil
        }
    }
    private func picker(_ name: String, _ values: [String], _ selection: Binding<String>) -> some View {
        Picker(name, selection: selection) {
            Text(name).tag("")
            ForEach(Set(values).subtracting([""]).sorted(), id: \.self) { value in
                Text(value).tag(value)
            }
        }.labelsHidden().accessibilityLabel(name)
    }
    private func metric(_ title: String, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(count.formatted()).font(.title2.bold()).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let rows = filtered
        let days = Dictionary(grouping: rows) { Calendar.current.startOfDay(for: $0.date) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("工作回顾", systemImage: "calendar").font(.title2.bold())
                Spacer()
                Button("刷新") { refresh = UUID() }.disabled(loading)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("时间", selection: $period) {
                ForEach(ReviewPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
                .onChange(of: period) { _, value in
                    if value != .custom { (start, end) = value.dates() }
                }
            HStack {
                if period == .custom {
                    DatePicker("从", selection: $start, displayedComponents: .date)
                    DatePicker("至", selection: $end, displayedComponents: .date)
                } else {
                    Text("\(start.formatted(date: .numeric, time: .omitted)) – \(end.formatted(date: .numeric, time: .omitted))")
                }
                Spacer()
                TextField("搜索提问、回复或标题", text: $query).frame(width: 205)
            }
            HStack {
                picker("全部项目", items.map(\.entry.project), $project).frame(maxWidth: 310)
                picker("全部 Agent", items.map(\.entry.kind), $agent)
                picker("全部分类", items.map(\.category), $category)
                Button("重置") { project = ""; agent = ""; category = ""; query = "" }
            }
            if loading {
                ProgressView("正在读取本地历史…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                Text(range.isEmpty ? "结束日期不能早于开始日期" : "没有匹配的记录，试试调整时间或筛选条件。")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    metric("会话", Set(rows.map(\.entry.id)).count)
                    metric("记录", rows.count)
                    metric("项目", Set(rows.map(\.entry.project)).subtracting([""]).count)
                    metric("活跃天数", days.count)
                    if job != nil {
                        ProgressView().controlSize(.small)
                        Text(report.progress).font(.caption).monospacedDigit()
                        Button("取消") { reset() }
                    } else {
                        Button(groups.isEmpty ? "AI 归纳任务" : "重新归纳") { confirm = true }
                            .buttonStyle(.borderedProminent)
                    }
                }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                Text("按提问日期统计，分类按关键词估算。仅有标题的 \(rows.filter(\.approximate).count) 条按会话更新时间计入。")
                    .font(.caption).foregroundStyle(.secondary)
                if !failure.isEmpty {
                    Text(failure).foregroundStyle(.red).help(report.errors.joined(separator: "\n"))
                }
                timeline(rows, days: days)
            }
        }
        .padding(18).frame(width: 760, height: 610)
        .sheet(item: $selected) { SessionHistoryBrowser(initial: $0) }
        .alert("用 Friday 归纳 \(rows.count) 条记录？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("生成") { generate(rows) }
        } message: {
            Text("将发送筛选后的日期、提问或标题（最多 220 字）及回复摘录（最多 240 字）。按项目和会话分批，格式异常重试一次，输出截断时最多拆分三轮。请排除敏感内容。")
        }
        .onChange(of: [query, project, agent, category]) { _, _ in reset() }
        .onDisappear { reset() }
        .task(id: [start.description, end.description, refresh.uuidString]) {
            reset()
            loading = true
            let interval = range
            let worker = Task.detached(priority: .utility) {
                interval.isEmpty ? [] : WorkReview.collect(home: FileManager.default.homeDirectoryForCurrentUser, range: interval)
            }
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            items = result
            loading = false
        }
    }

    private func projectName(_ group: WorkReview.Group, _ rows: [ReviewTurn]) -> String {
        guard let i = group.sources.first, rows.indices.contains(i), !rows[i].entry.project.isEmpty else { return "未指定项目" }
        return rows[i].entry.project
    }

    private func timeline(_ rows: [ReviewTurn], days: [Date: [ReviewTurn]]) -> some View {
        List {
            if !groups.isEmpty {
                Section {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: projectName(group, rows)).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: group.title).font(.headline)
                            Text(verbatim: group.result).textSelection(.enabled)
                            if !group.pending.isEmpty { Text("待办：\(group.pending)").foregroundStyle(.secondary) }
                            Menu("查看来源") {
                                ForEach(group.sources, id: \.self) { i in
                                    if rows.indices.contains(i) {
                                        Button(String(rows[i].question.prefix(48))) { selected = rows[i].entry }
                                    }
                                }
                            }.fixedSize()
                        }.padding(.vertical, 5)
                    }
                } header: {
                    HStack {
                        Text("AI 归纳 · \(groups.count) 项任务")
                        Spacer()
                        Button("复制总结") {
                            let note = report.failed.isEmpty ? "" : "（\(report.failed.count) 条未归纳）\n"
                            let summary = note + groups.map { g in
                                "• 【\(projectName(g, rows))】\(g.title)：\(g.result)" + (g.pending.isEmpty ? "" : "\n  待办：\(g.pending)")
                            }.joined(separator: "\n")
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(summary, forType: .string)
                        }.disabled(job != nil)
                    }
                }
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Section(day.formatted(date: .complete, time: .omitted)) {
                    ForEach(days[day] ?? []) { row in
                        Button { selected = row.entry } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Text(row.date, style: .time).monospacedDigit().foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    if report.failed.contains(where: { rows.indices.contains($0) && rows[$0].id == row.id }) {
                                        Text("未归纳").font(.caption).foregroundStyle(.orange)
                                    }
                                    Text(verbatim: row.question).lineLimit(2).fontWeight(.medium)
                                    Text("\(row.approximate ? "仅标题 · " : "")\(row.category) · \(row.entry.kind) · \(row.entry.project)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }.padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.listStyle(.inset)
    }
}

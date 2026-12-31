import SwiftUI
import AppKit

private extension ReviewStatus {
    var tint: Color {
        switch self {
        case .done: return .green
        case .active: return .blue
        case .waiting: return .orange
        case .verify: return .purple
        case .blocked: return .red
        case .unknown: return .secondary
        }
    }
    var icon: String {
        switch self {
        case .done: return "checkmark.circle.fill"
        case .active: return "play.circle"
        case .waiting: return "clock"
        case .verify: return "checklist"
        case .blocked: return "exclamationmark.octagon"
        case .unknown: return "questionmark.circle"
        }
    }
}

private func categoryColor(_ label: String) -> Color {
    let colors: [Color] = [.blue, .orange, .purple, .green, .yellow, .teal, .pink, .gray]
    return colors[ReviewTurn.categories.firstIndex(of: label) ?? 7]
}

struct WorkReviewView: View {
    @ObservedObject var model: ObserverModel
    let showPanel: () -> Void
    @AppStorage("review.columns") private var columns = 0
    @AppStorage("review.rows") private var rows = 0
    @AppStorage("review.density") private var size = 1
    @AppStorage("review.flat") private var flat = false
    @AppStorage("review.summaryModel") private var route = ReviewModel.longCat
    @State private var showingModels = false
    @State private var testingCatPaw = false
    @State private var catPawEndpoint = CatPawEndpoint.load()
    @State private var verifiedCatPaw: CatPawEndpoint?
    private var catPawReady: Bool { verifiedCatPaw != nil && verifiedCatPaw == catPawEndpoint }
    @State private var modelQuery = ""
    @State private var period = ReviewPeriod.week
    @State private var start = ReviewPeriod.week.dates().0
    @State private var end = ReviewPeriod.week.dates().1
    @State private var includeEstimated = false
    @State private var project = ""
    @State private var agent = ""
    @State private var category = ""
    @State private var status = ""
    @State private var query = ""
    @State private var cards = [ReviewSession]()
    @State private var selected: String?
    @State private var loading = true
    @State private var refresh = UUID()
    @State private var page = 0
    @State private var collapsed = Set<String>()
    @State private var job: Task<Void, Never>?
    @State private var progress = ""
    @State private var failure = ""
    @State private var confirmation: SummaryConfirmation?
    @State private var rememberChannel = false
    @State private var trustedChannels: [ReviewModel.TrustChannel] = []
    @State private var runningIDs: Set<String> = []

    private struct LoadKey: Equatable {
        let range: Range<Date>
        let estimates: Bool
        let refresh: UUID
        let route: ReviewModel
    }
    private struct SummaryConfirmation {
        let key: LoadKey
        let targets: [ReviewSession]
        let single: Bool
        let catPaw: CatPawEndpoint?
    }

    private var key: LoadKey {
        LoadKey(range: period.range(start: start, end: end), estimates: includeEstimated, refresh: refresh, route: route)
    }
    private var candidates: [ReviewSession] {
        cards.filter { card in
            guard project.isEmpty || card.entry.project == project,
                  agent.isEmpty || card.entry.kind == agent,
                  category.isEmpty || card.category == category else { return false }
            guard !query.isEmpty else { return true }
            return ([card.title, card.entry.project] + card.tags).contains { $0.localizedCaseInsensitiveContains(query) }
                || card.turns.contains { $0.question.localizedCaseInsensitiveContains(query) || $0.answer.localizedCaseInsensitiveContains(query) }
                || card.tasks.contains { $0.title.localizedCaseInsensitiveContains(query) || $0.result.localizedCaseInsensitiveContains(query) }
        }
    }

    private func cancel() {
        job?.cancel()
        job = nil
        progress = ""
        runningIDs = []
        dismissConfirmation()
    }

    private func dismissConfirmation() {
        confirmation = nil
        rememberChannel = false
    }

    private func requestSummary(_ source: [ReviewSession], single: Bool = false) {
        guard job == nil, !loading, !source.isEmpty else { return }
        dismissConfirmation()
        let endpoint = route == .catPaw ? CatPawEndpoint.load() : nil
        if route == .catPaw {
            catPawEndpoint = endpoint
            guard endpoint != nil else { failure = CatPawEndpoint.missing; return }
        }
        let request = SummaryConfirmation(key: key, targets: source, single: single, catPaw: endpoint)
        if request.key.route.requiresConfirmation(catPaw: endpoint) {
            confirmation = request
        } else {
            generate(request)
        }
    }

    private func generate(_ request: SummaryConfirmation) {
        guard job == nil, !loading, request.key == key else { return }
        let source = request.targets
        let requestKey = request.key
        if requestKey.route == .catPaw {
            do { _ = try CatPawEndpoint.requireCurrent(request.catPaw) }
            catch {
                dismissConfirmation()
                failure = error.localizedDescription
                return
            }
        }
        if rememberChannel, let channel = requestKey.route.trustChannel {
            channel.setTrusted(true, catPaw: request.catPaw)
        }
        dismissConfirmation()
        failure = ""
        let turns = source.filter { !$0.approximate }.flatMap(\.turns)
        guard !turns.isEmpty else { return }
        runningIDs = Set(source.map(\.id))
        job = Task { @MainActor in
            do {
                let report = try await WorkReview.summarize(turns, route: requestKey.route, catPaw: request.catPaw) { update in
                    if !Task.isCancelled { progress = update.progress }
                }
                guard !Task.isCancelled, key == requestKey else { return }
                let updated = ReviewSession.make(turns, report: report)
                let stored = try await ReviewCache(range: requestKey.range, route: requestKey.route).saving(updated)
                guard !Task.isCancelled, key == requestKey else { return }
                let byID = Dictionary(uniqueKeysWithValues: stored.cards.map { ($0.id, $0) })
                cards = cards.map { previous in
                    guard let next = byID[previous.id] else { return previous }
                    if next.failed && !previous.tasks.isEmpty && !previous.failed { return previous }
                    return next
                }
                ReviewSession.link(&cards)
                if stored.errors > 0 { failure = "\(stored.errors) 个会话未能保存到本地，本次仍可查看。" }
                // AI may change the category or progress that was used to select these cards.
                if !cards.contains(where: { byID[$0.id] != nil && (status.isEmpty || $0.statusLabel == status) }) { status = "" }
                if !cards.contains(where: { byID[$0.id] != nil && (category.isEmpty || $0.category == category) }) { category = "" }
                if let first = report.errors.first {
                    failure += " \(report.failed.count) 条未归纳 · \(first)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            progress = ""
            runningIDs = []
            job = nil
        }
    }

    private func load(_ snapshot: LoadKey) async {
        cancel()
        loading = true
        selected = nil
        failure = ""
        cards = []
        page = 0
        let worker = Task.detached(priority: .utility) {
            guard !snapshot.range.isEmpty else { return [ReviewSession]() }
            let turns = WorkReview.collect(home: FileManager.default.homeDirectoryForCurrentUser,
                                           range: snapshot.range, includeEstimated: snapshot.estimates)
            return ReviewCache(range: snapshot.range, route: snapshot.route).restore(ReviewSession.make(turns))
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, snapshot == key else { return }
        cards = result
        status = ""
        if !result.contains(where: { $0.entry.project == project }) { project = "" }
        if !result.contains(where: { $0.entry.kind == agent }) { agent = "" }
        loading = false
    }

    var body: some View {
        let pool = candidates
        let list = status.isEmpty ? pool : pool.filter { $0.statusLabel == status }
        let snapshot = key
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                actions(list)
                filters
                if !failure.isEmpty { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
            Divider()
            if loading {
                placeholder("正在读取本地历史…")
            } else {
                if !pool.isEmpty {
                    summary(pool)
                    Divider()
                }
                if list.isEmpty {
                    placeholder(snapshot.range.isEmpty ? "结束时间必须晚于开始时间" : "没有匹配的会话，请调整时间或筛选条件。")
                } else {
                    HSplitView {
                        board(list).frame(minWidth: 310)
                        if let card = list.first(where: { $0.id == selected }) {
                            details(card, list).frame(minWidth: 265, idealWidth: 338, maxWidth: 560).id(card.id)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: snapshot) { await load(snapshot) }
        .onChange(of: [project, agent, category, status, query]) { _, _ in
            page = 0
            selected = nil
            dismissConfirmation()
        }
        .onChange(of: [columns, rows, flat ? 1 : 0]) { _, _ in page = 0 }
        .onDisappear { cancel() }
    }

    private func placeholder(_ message: String) -> some View {
        VStack(spacing: 12) {
            if loading { ProgressView().controlSize(.small) }
            Text(message).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func selectModel(_ choice: ReviewModel) {
        guard job == nil, !testingCatPaw else { return }
        dismissConfirmation()
        showingModels = false
        modelQuery = ""
        route = choice
    }

    @ViewBuilder private func modelRows(_ label: String, choices: [ReviewModel]) -> some View {
        let filtered = choices.filter { modelQuery.isEmpty || $0.label.localizedCaseInsensitiveContains(modelQuery) }
        if !filtered.isEmpty {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(filtered, id: \.self) { choice in
                Button {
                    selectModel(choice)
                } label: {
                    HStack {
                        Text(choice.viaPi ? "\(choice.provider)/\(choice.model)" : choice.model)
                        Spacer()
                        if choice == route { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .disabled(testingCatPaw || (!choice.directFriday && choice.executable == nil) ||
                                (choice == .catPaw && !catPawReady))
                    .accessibilityAddTraits(choice == route ? .isSelected : [])
            }
        }
    }

    private var modelPicker: some View {
        Button {
            let endpoint = CatPawEndpoint.load()
            catPawEndpoint = endpoint
            trustedChannels = ReviewModel.TrustChannel.allCases.filter { $0.isTrusted(catPaw: endpoint) }
            modelQuery = ""
            showingModels = true
        } label: {
            HStack(spacing: 5) {
                Text(route.label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption)
            }
        }
        .frame(maxWidth: 245).help("归纳模型：\(route.destination(catPaw: catPawEndpoint))")
        .accessibilityLabel("归纳模型：\(route.label)")
        .disabled(job != nil || loading)
        .popover(isPresented: $showingModels) {
            VStack(alignment: .leading, spacing: 8) {
                Text("归纳模型").font(.headline)
                TextField("搜索渠道或模型", text: $modelQuery).textFieldStyle(.roundedBorder)
                modelRows("Friday", choices: [.longCat, .deepSeek])
                Divider()
                modelRows("CatPaw · 直连", choices: [.catPaw])
                if let endpoint = catPawEndpoint, !catPawReady {
                    HStack {
                        Text(endpoint.baseURL).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(testingCatPaw ? "验证中…" : "仅用算术题验证") {
                            testingCatPaw = true
                            Task { @MainActor in
                                defer { testingCatPaw = false }
                                do {
                                    try await ReviewModel.catPaw.verifyCatPaw(endpoint)
                                    verifiedCatPaw = try CatPawEndpoint.requireCurrent(endpoint)
                                    failure = ""
                                } catch {
                                    failure = error.localizedDescription + " 未发送会话。"
                                    showingModels = false
                                }
                            }
                        }.disabled(testingCatPaw)
                    }
                } else if catPawEndpoint == nil {
                    Text(CatPawEndpoint.missing).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("Codex 直连不可用：CLI 未通过工具隔离验证。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                modelRows("Pi · 按提供方选择", choices: [.piLongCat, .piDeepSeek, .piCodex])
                Divider()
                if !trustedChannels.isEmpty {
                    Text("已信任的归纳渠道").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(trustedChannels, id: \.self) { channel in
                        HStack {
                            Text(channel.rawValue)
                            Spacer()
                            Button("撤销信任") {
                                channel.setTrusted(false)
                                trustedChannels.removeAll { $0 == channel }
                                dismissConfirmation()
                            }.controlSize(.small).accessibilityLabel("撤销信任：\(channel.rawValue)")
                        }
                    }
                    Divider()
                }
                Text("只影响工作回顾。切换后读取该模型的本地缓存，不自动发送记录。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(14).frame(width: 330)
        }
    }

    @ViewBuilder private func actions(_ list: [ReviewSession]) -> some View {
        let targets = ReviewSession.targets(list)
        let count = targets.count
        let skipped = list.filter { !$0.approximate && !$0.needsSummary }.count
        HStack {
            Button(action: showPanel) {
                let n = model.pendingApprovals.count
                Label(n > 0 ? "返回审批 · \(n)" : "主面板", systemImage: "rectangle.on.rectangle")
            }.keyboardShortcut("1", modifiers: [.command])
            dates
            Spacer(minLength: 4)
            if job != nil {
                ProgressView().controlSize(.small)
                Text(route.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Text(progress).monospacedDigit().font(.callout)
                Button("取消归纳") { cancel() }
            } else {
                Button("刷新", systemImage: "arrow.clockwise") { refresh = UUID() }
                    .labelStyle(.iconOnly).help("刷新本地历史").disabled(loading)
                Button("复制总结", systemImage: "doc.on.doc") { copy(list) }
                    .disabled(!list.contains { !$0.tasks.isEmpty })
                modelPicker
                Button(skipped > 0 ? (count == 0 ? "已全部归纳" : "增量归纳") : "AI 归纳任务", systemImage: "sparkles") {
                    requestSummary(targets)
                }.buttonStyle(.borderedProminent).disabled(count == 0 || loading)
                    .help("批量只处理未归纳、有更新或失败的会话。单个会话可在卡片上重新归纳。")
            }
        }
        if let request = confirmation, request.key == key, let first = request.targets.first {
            let count = request.targets.reduce(0) { $0 + $1.turns.count }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.single ? "仅归纳：\(first.title)" : "归纳 \(request.targets.count) 个会话 · 跳过 \(skipped) 个未变化会话")
                        .font(.headline).lineLimit(1)
                    Text("向 \(request.key.route.destination(catPaw: request.catPaw)) 发送所选时段内 \(count) 条记录的日期、提问前 220 字及回复前 240 字，结果缓存在本机。请排除敏感内容。")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    if let channel = request.key.route.trustChannel {
                        Toggle(channel == .catPaw ? "信任此 CatPaw 地址，以后不再提示" : "信任此渠道（\(channel.rawValue)），以后不再提示", isOn: $rememberChannel)
                            .toggleStyle(.checkbox).help("点击生成后生效。可在归纳模型菜单中撤销。")
                    } else {
                        Text("外部模型每次发送前都需确认。").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("取消") { dismissConfirmation() }
                Button("生成") { generate(request) }.buttonStyle(.borderedProminent)
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var dates: some View {
        HStack(spacing: 8) {
            Picker("时间", selection: $period) {
                ForEach(ReviewPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().fixedSize()
                .onChange(of: period) { old, value in
                    if value == .custom { end = old.range(start: start, end: end).upperBound }
                    else { (start, end) = value.dates() }
                }
            if period != .custom {
                Text("\(start.formatted(date: .numeric, time: .omitted)) – \(end.formatted(date: .numeric, time: .omitted))")
                    .layoutPriority(-1)
                    .foregroundStyle(.secondary).font(.callout).lineLimit(1)
            }
        }
    }

    private var hasFilters: Bool {
        !project.isEmpty || !agent.isEmpty || !category.isEmpty || !query.isEmpty || !status.isEmpty || includeEstimated
    }

    @ViewBuilder private var filters: some View {
        if period == .custom {
            HStack {
                DatePicker("从", selection: $start, displayedComponents: [.date, .hourAndMinute])
                DatePicker("至", selection: $end, displayedComponents: [.date, .hourAndMinute])
                Text("不含结束时刻").font(.caption).foregroundStyle(.secondary)
            }.fixedSize()
        }
        HStack(spacing: 8) {
            Picker("项目", selection: $project) {
                Text("全部项目").tag("")
                ForEach(Set(cards.map(\.entry.project)).subtracting([""]).sorted(), id: \.self) { Text($0).tag($0) }
            }.labelsHidden().frame(minWidth: 120, maxWidth: 200).help(project.isEmpty ? "按项目筛选" : project)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索会话、标签或内容", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }.buttonStyle(.plain).labelStyle(.iconOnly)
                }
            }.padding(.horizontal, 7).frame(minWidth: 126, maxWidth: 340, minHeight: 23)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Menu {
                Picker("Agent", selection: $agent) {
                    Text("全部 Agent").tag("")
                    ForEach(Set(cards.map(\.entry.kind)).sorted(), id: \.self) { Text($0).tag($0) }
                }
                Picker("分类", selection: $category) {
                    Text("全部分类").tag("")
                    ForEach(ReviewTurn.categories, id: \.self) { Text($0).tag($0) }
                }
                Toggle("包含估算记录", isOn: $includeEstimated)
                Divider()
                Button("重置筛选") {
                    project = ""; agent = ""; category = ""; status = ""; query = ""; includeEstimated = false
                }.disabled(!hasFilters)
            } label: {
                let n = [!agent.isEmpty, !category.isEmpty, includeEstimated].filter { $0 }.count
                Label(n == 0 ? "筛选" : "筛选 · \(n)", systemImage: "line.3.horizontal.decrease.circle")
            }.fixedSize().help([agent, category, includeEstimated ? "包含估算记录" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
            Spacer(minLength: 2)
            Picker("视图", selection: $flat) {
                Text("分类分栏").tag(false)
                Text("卡片平铺").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            layoutMenu
        }
    }

    private var layoutMenu: some View {
        Menu {
            Picker("每行列数", selection: $columns) {
                Text("自动").tag(0)
                ForEach(1...6, id: \.self) { Text("\($0) 列").tag($0) }
            }
            if flat {
                Picker("每页行数", selection: $rows) {
                    Text("连续滚动").tag(0)
                    ForEach(1...6, id: \.self) { Text("\($0) 行").tag($0) }
                }
            }
            Picker("卡片大小", selection: $size) {
                Text("紧凑").tag(0)
                Text("标准").tag(1)
                Text("宽松").tag(2)
            }
        } label: { Label("布局", systemImage: "rectangle.3.group") }.fixedSize()
    }

    private func summary(_ pool: [ReviewSession]) -> some View {
        let counts = Dictionary(grouping: pool, by: \.statusLabel).mapValues(\.count)
        let labels = ReviewStatus.allCases.filter { $0 != .unknown }.map(\.rawValue) + ["有更新", "未归纳", "进度未知", "部分失败", "归纳失败"]
        let projects = Set(pool.map(\.entry.project)).subtracting([""]).count
        let estimates = pool.filter(\.approximate).count
        return HStack(spacing: 8) {
            stat("", title: "全部会话", count: pool.count, color: .accentColor)
            Text("\(projects) 项目").foregroundStyle(.secondary)
            if estimates > 0 { Text("含 \(estimates) 估算").foregroundStyle(.secondary) }
            Divider().frame(height: 17)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(labels, id: \.self) { label in
                        if let count = counts[label] {
                            stat(label, title: label, count: count, color: ReviewStatus(rawValue: label)?.tint ?? .secondary)
                        }
                    }
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, 6).font(.callout)
    }

    private func stat(_ key: String, title: String, count: Int, color: Color) -> some View {
        let selected = status == key
        return Button {
            status = selected ? "" : key
        } label: {
            HStack(spacing: 5) {
                if !key.isEmpty { Circle().fill(color).frame(width: 7, height: 7) }
                Text(title)
                Text("\(count)").monospacedDigit().fontWeight(.semibold)
            }.fixedSize().padding(.horizontal, 8).frame(height: 26)
                .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(title) \(count) 个会话")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func board(_ list: [ReviewSession]) -> some View {
        GeometryReader { geo in
            let ideal: CGFloat = size == 0 ? 260 : (size == 1 ? 310 : 365)
            let n = columns == 0 ? min(6, max(1, Int((geo.size.width - 14) / ideal))) : min(6, max(1, columns))
            if flat {
                grid(list, width: geo.size.width, count: n)
            } else {
                let grouped = Dictionary(grouping: list, by: \.category)
                let labels = ReviewTurn.categories.filter { grouped[$0] != nil }
                let count = min(n, max(1, labels.count))
                let available = (geo.size.width - 12) / CGFloat(count) - 12
                let width = max(242, labels.count == 1 ? min(700, available) : available)
                ScrollViewReader { reader in
                    VStack(spacing: 0) {
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: 12) {
                                ForEach(labels, id: \.self) { label in
                                    lane(label, grouped[label] ?? [])
                                        .frame(width: collapsed.contains(label) ? 46 : width, alignment: .top)
                                        .id(label)
                                }
                            }.padding(.horizontal, 12)
                        }
                        if labels.count > count || available < 242 {
                            HStack {
                                Label("共 \(labels.count) 栏 · 横向滚动查看更多", systemImage: "arrow.left.and.right")
                                    .font(.callout).foregroundStyle(.secondary)
                                Spacer()
                                Menu("跳转分类") {
                                    ForEach(labels, id: \.self) { label in
                                        Button(label) {
                                            collapsed.remove(label)
                                            reader.scrollTo(label, anchor: .leading)
                                        }
                                    }
                                }.fixedSize()
                            }.padding(.horizontal, 12).padding(.vertical, 5)
                        }
                    }
                }
            }
        }.background(Color(nsColor: .underPageBackgroundColor))
    }

    private func grid(_ list: [ReviewSession], width: CGFloat, count: Int) -> some View {
        let capacity = max(1, count * rows)
        let last = max(0, list.count - 1) / capacity
        let current = min(page, last)
        let subset = rows == 0 ? list : Array(list.dropFirst(current * capacity).prefix(capacity))
        let layout = Array(repeating: GridItem(.flexible(minimum: 215), spacing: 12, alignment: .top), count: count)
        return VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                LazyVGrid(columns: layout, alignment: .leading, spacing: 12) {
                    ForEach(subset) { card in tile(card) }
                }.frame(width: max(width - 24, CGFloat(count) * 242)).padding(12)
            }.id("\(current)-\(count)")
            if rows > 0 && last > 0 {
                HStack {
                    Button("上一页") { page = current - 1 }.disabled(current == 0)
                    Text("\(current + 1) / \(last + 1)").monospacedDigit()
                    Button("下一页") { page = current + 1 }.disabled(current == last)
                }.padding(8)
            }
        }
    }

    private func lane(_ label: String, _ members: [ReviewSession]) -> some View {
        let folded = collapsed.contains(label)
        return VStack(spacing: 0) {
            Button {
                if !collapsed.insert(label).inserted { collapsed.remove(label) }
            } label: {
                if folded {
                    VStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                        Text(label.map(String.init).joined(separator: "\n")).font(.headline)
                        Text("\(members.count)").foregroundStyle(.secondary)
                    }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2).fill(categoryColor(label)).frame(width: 4, height: 15)
                        Text(label).font(.headline)
                        Text("\(members.count)").monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 5).frame(height: 32).contentShape(Rectangle())
                }
            }.buttonStyle(.plain).accessibilityLabel("\(folded ? "展开" : "折叠")\(label)，\(members.count) 个会话")
            if !folded {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 9) {
                        ForEach(members) { card in tile(card) }
                    }.padding(.top, 2).padding(.bottom, 14)
                }
            }
        }.padding(.top, 5)
    }

    private func badge(_ label: String, color: Color = .secondary) -> some View {
        Text(verbatim: label).font(.caption.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    private func stateLabel(_ card: ReviewSession) -> some View {
        let icon = card.changed ? "arrow.triangle.2.circlepath" : card.failed ? "exclamationmark.triangle" : (card.tasks.isEmpty ? "text.alignleft" : card.status.icon)
        let color = card.changed ? Color.accentColor : card.failed ? Color.orange : card.status.tint
        return Label {
            Text(card.statusLabel).foregroundStyle(card.tasks.isEmpty && !card.failed ? Color.secondary : .primary)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }.font(.callout.weight(.medium)).fixedSize().help("所选时段的工作进度")
    }

    private func summarizeButton(_ card: ReviewSession) -> some View {
        Button(card.tasks.isEmpty ? "归纳此会话" : "重新归纳", systemImage: "sparkles") {
            requestSummary(ReviewSession.targets([card], sessionID: card.id), single: true)
        }.buttonStyle(.borderless).controlSize(.small)
            .disabled(job != nil).help("仅发送这个会话在所选时段内的记录")
    }

    private func progressLine(_ label: String, _ text: String, icon: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 14)
            Text(label).font(.callout.weight(.medium)).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: text).lineLimit(size + 1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func progressArea(_ card: ReviewSession) -> some View {
        if let counts = card.completion {
            let unit = card.tasks.count > 1 ? "任务" : "子任务"
            let percent = Int((100 * Double(counts.done) / Double(counts.total)).rounded())
            VStack(spacing: 4) {
                HStack {
                    Text("\(unit)完成 \(counts.done)/\(counts.total)")
                    Spacer()
                    Text("\(percent)%").fontWeight(.semibold)
                }.font(.callout).monospacedDigit()
                ProgressView(value: Double(counts.done), total: Double(counts.total))
                    .tint(card.status == .done ? .green : .accentColor).accessibilityLabel("\(unit)完成度")
            }
        }
        if card.approximate {
            Text("仅有更新时间，无法判断进度。").font(.callout).foregroundStyle(.secondary)
        } else if let task = card.primary {
            let completed = card.tasks.count > 1
                ? card.tasks.filter { $0.status == .done }.map(\.title)
                : task.steps.filter { $0.state == .done }.map(\.name)
            if !completed.isEmpty {
                progressLine("已完成", completed.joined(separator: "、"), icon: "checkmark.circle", color: .green)
            }
            let label = task.status == .blocked ? "阻塞" : (task.status == .done && completed.isEmpty ? "已完成" : "进展")
            progressLine(label, task.result, icon: task.status.icon, color: task.status.tint)
            if let current = task.steps.first(where: { $0.state == .active }) {
                progressLine("正在做", current.name, icon: "play.circle", color: .blue)
            }
            if !task.pending.isEmpty {
                progressLine("下一步", task.pending, icon: "arrow.right", color: .secondary)
            }
            if card.failed { Text("仅显示已归纳的部分，整体进度待确认。").font(.caption) }
        } else if let last = card.turns.first {
            if card.changed { Text("交互有更新，需重新归纳进度。").font(.callout).foregroundStyle(.secondary) }
            if last.question != card.title || last.answer.isEmpty {
                progressLine("最近提问", last.question, icon: "bubble.left", color: .secondary)
            }
            if !last.answer.isEmpty {
                progressLine("最近回复", last.answer, icon: "arrow.turn.down.right", color: .secondary)
            } else {
                Text("所选时段内暂无对应回复").foregroundStyle(.secondary).font(.callout)
            }
        }
    }

    private func tile(_ card: ReviewSession) -> some View {
        let chosen = selected == card.id
        let activity = model.reviewActivity[card.id]
        return VStack(alignment: .leading, spacing: 8) {
            Button { selected = chosen ? nil : card.id } label: {
                VStack(alignment: .leading, spacing: size == 0 ? 5 : 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: card.title).font(size == 2 ? .title3.bold() : .headline)
                            .lineLimit(size == 0 ? 1 : 2).frame(maxWidth: .infinity, alignment: .leading)
                        stateLabel(card)
                    }
                    progressArea(card)
                    if flat || !card.tags.isEmpty || card.tasks.count > 1 {
                        HStack(spacing: 4) {
                            if flat { badge(card.category, color: categoryColor(card.category)) }
                            ForEach(card.tags.prefix(size == 0 ? 1 : 2), id: \.self) { badge($0) }
                            if card.tasks.count > 1 { badge("\(card.tasks.count) 项任务") }
                        }
                    }
                    if let activity, activity != "空闲" {
                        Text("当前 Agent：\(activity)").font(.callout.weight(.medium))
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(card.title).accessibilityLabel("会话详情：\(card.title)，\(card.statusLabel)")
            Divider()
            HStack(spacing: 5) {
                Text(verbatim: card.entry.project.isEmpty ? card.entry.kind : (card.entry.project as NSString).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                Text(card.latest.formatted(.dateTime.month().day().hour().minute())).lineLimit(1)
                Spacer(minLength: 0)
                if runningIDs.contains(card.id) {
                    Text("归纳中…").foregroundStyle(.secondary)
                } else if !card.approximate {
                    summarizeButton(card)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(size == 0 ? 9 : (size == 1 ? 13 : 17))
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(chosen ? Color.accentColor : Color.secondary.opacity(0.2),
                                                                  lineWidth: chosen ? 2 : 1).allowsHitTesting(false))
    }

    private func details(_ card: ReviewSession, _ list: [ReviewSession]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("会话详情").font(.headline)
                Spacer()
                Button("关闭详情", systemImage: "xmark") { selected = nil }.labelStyle(.iconOnly)
            }.padding(13)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: card.title).font(.title3.bold())
                    HStack {
                        stateLabel(card)
                        if let current = model.reviewActivity[card.id] { Text("当前：\(current)") }
                    }
                    if !card.approximate {
                        Text("归纳模型：\(route.label)").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            summarizeButton(card)
                            if let saved = card.saved {
                                Text("上次归纳 \(saved.formatted(date: .numeric, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(verbatim: card.entry.project).foregroundStyle(.secondary)
                    Text("\(card.entry.kind) · \(card.entry.sessionId.prefix(12))").font(.caption)
                    if card.approximate { Text("仅有更新时间，未确认本时段内有实际交互。") }
                    if !card.tags.isEmpty { Text(card.tags.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary) }
                    ForEach(card.tasks) { task in
                        Divider()
                        if card.tasks.count > 1 && task.id != card.primary?.id {
                            Text(verbatim: task.title).font(.headline)
                            Label { Text(task.status.rawValue) } icon: {
                                Image(systemName: task.status.icon).foregroundStyle(task.status.tint)
                            }
                        }
                        ForEach(task.steps, id: \.name) { step in
                            Label { Text("\(step.name) · \(step.state.rawValue)") } icon: {
                                Image(systemName: step.state.icon).foregroundStyle(step.state.tint)
                            }
                        }
                        if !task.pending.isEmpty { Text("下一步：\(task.pending)").fontWeight(.medium) }
                        Text(verbatim: task.result)
                        if !task.evidence.isEmpty { Text("依据：\(task.evidence)").foregroundStyle(.secondary) }
                    }
                    ForEach(list.filter { card.related.contains($0.id) }) { other in
                        Button("关联：\(other.title) · \(other.entry.kind) · \(other.entry.sessionId.prefix(6))") { selected = other.id }
                    }
                    if !card.approximate {
                        Divider()
                        DisclosureGroup("交互摘录 · \(card.turns.count) 轮") {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(card.turns.indices, id: \.self) { i in
                                    let turn = card.turns[i]
                                    Text(turn.date.formatted(date: .numeric, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: turn.question).fontWeight(.medium)
                                    if !turn.answer.isEmpty { Text(verbatim: turn.answer).foregroundStyle(.secondary) }
                                    Divider()
                                }
                            }.padding(.top, 8)
                        }.font(.body)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14).textSelection(.enabled)
            }
        }
    }

    private func copy(_ list: [ReviewSession]) {
        let text = list.map { card in
            let lines = card.tasks.map { task in
                "• \(task.title)（\(task.status.rawValue)）：\(task.result)" +
                    (task.pending.isEmpty ? "" : "\n  待办：\(task.pending)")
            }
            let note = card.failed ? " · 有记录未归纳" : ""
            return "【\(card.entry.project) · \(card.category)】\(card.statusLabel)\(note)\n" +
                (lines.isEmpty ? "未归纳：\(card.title)" : lines.joined(separator: "\n"))
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

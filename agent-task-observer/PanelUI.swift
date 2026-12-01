import SwiftUI

enum DockEdge: String {
    case none, left, right
}

@MainActor
final class ObserverModel: ObservableObject {
    @Published var snapshot = DashboardSnapshot(quotas: [], tasks: [], updatedAt: Date())
    @Published var dockEdge: DockEdge = .none
    @Published var isMaximized: Bool = false
    @Published var selectedChannel: AgentChannel? = nil
    @Published var maxColumns: Int = 1 {
        didSet {
            let clamped = min(max(maxColumns, 1), 10)
            if clamped != maxColumns { maxColumns = clamped; return }
            UserDefaults.standard.set(clamped, forKey: "AgentTaskObserver.maxColumns")
        }
    }

    private var timer: Timer?
    private var isRefreshing = false

    var isDocked: Bool { dockEdge != .none }

    var filteredTasks: [AgentTaskItem] {
        guard let ch = selectedChannel else { return snapshot.tasks }
        return snapshot.tasks.filter { $0.channel == ch }
    }

    init() {
        let saved = UserDefaults.standard.integer(forKey: "AgentTaskObserver.maxColumns")
        if (1...10).contains(saved) {
            maxColumns = saved
        }
    }

    func toggleChannelFilter(_ ch: AgentChannel) {
        selectedChannel = (selectedChannel == ch) ? nil : ch
    }

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        DispatchQueue.global(qos: .utility).async {
            let snap = DataCollector.collect()
            Task { @MainActor [weak self] in
                self?.snapshot = snap
                self?.isRefreshing = false
            }
        }
    }
}

// MARK: - Custom Brand Icons for Friday / CatPaw / Codex

struct ChannelBadgeIcon: View {
    let channel: AgentChannel
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(bgGradient)
                .frame(width: size, height: size)
            Image(systemName: symbolName)
                .font(.system(size: size * 0.56, weight: .bold))
                .foregroundColor(.white)
        }
        .shadow(color: glowColor.opacity(0.45), radius: 2)
    }

    private var symbolName: String {
        switch channel {
        case .friday: return "bolt.fill"
        case .catpaw: return "pawprint.fill"
        case .codex:  return "chevron.left.forwardslash.chevron.right"
        }
    }

    private var glowColor: Color {
        switch channel {
        case .friday: return Color(red: 1.0, green: 0.62, blue: 0.18)
        case .catpaw: return Color(red: 0.72, green: 0.42, blue: 1.0)
        case .codex:  return Color(red: 0.16, green: 0.84, blue: 0.72)
        }
    }

    private var bgGradient: LinearGradient {
        switch channel {
        case .friday:
            return LinearGradient(colors: [Color(red: 1.0, green: 0.68, blue: 0.20), Color(red: 0.92, green: 0.36, blue: 0.16)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .catpaw:
            return LinearGradient(colors: [Color(red: 0.76, green: 0.45, blue: 1.0), Color(red: 0.46, green: 0.24, blue: 0.88)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .codex:
            return LinearGradient(colors: [Color(red: 0.18, green: 0.86, blue: 0.76), Color(red: 0.10, green: 0.52, blue: 0.78)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

// MARK: - Main Dashboard View

struct ObserverRootView: View {
    @ObservedObject var model: ObserverModel
    let onMinimize: () -> Void
    let onToggleMaximize: () -> Void
    let onExpand: () -> Void
    let onClose: () -> Void

    private var runningCount: Int { model.snapshot.tasks.filter { $0.state == .running }.count }
    private var waitingCount: Int { model.snapshot.tasks.filter { $0.state == .waiting }.count }
    private var doneCount: Int    { model.snapshot.tasks.filter { $0.state == .done }.count }

    var body: some View {
        ZStack {
            if model.isDocked {
                dockedStrip
            } else {
                fullDashboard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contextMenu {
            if model.isDocked {
                Button("展开面板", action: onExpand)
            } else {
                Button("最小化贴边", action: onMinimize)
                Button(model.isMaximized ? "还原窗口" : "最大化铺满", action: onToggleMaximize)
                if model.selectedChannel != nil {
                    Button("显示全部通道任务") { model.selectedChannel = nil }
                }
            }
            Divider()
            Button("立即刷新") { model.refresh() }
            Button("退出 AgentTaskObserver", action: onClose)
        }
    }

    private var fullDashboard: some View {
        VStack(spacing: 0) {
            titleBar
            Divider().background(Color.white.opacity(0.10))
            quotaStrip
            Divider().background(Color.white.opacity(0.10))
            taskGridArea
        }
        .background(
            RoundedRectangle(cornerRadius: model.isMaximized ? 8 : 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.12, green: 0.13, blue: 0.17), Color(red: 0.07, green: 0.08, blue: 0.11)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: model.isMaximized ? 8 : 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 12, y: 5)
        .padding(model.isMaximized ? 2 : 5)
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                statPill(color: Color(red: 0.22, green: 0.86, blue: 0.48), text: "\(runningCount)")
                statPill(color: Color(red: 0.98, green: 0.78, blue: 0.20), text: "\(waitingCount)")
                statPill(color: Color.gray.opacity(0.75), text: "\(doneCount)")
            }

            Spacer()

            // Column selector when maximized (1..10 items per row, default 1 list mode)
            if model.isMaximized {
                HStack(spacing: 4) {
                    Text("每行")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.62))
                    Picker("", selection: $model.maxColumns) {
                        ForEach(1...10, id: \.self) { n in
                            Text("\(n) 个").tag(n)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 68)
                }
                .padding(.trailing, 6)
            }

            // Active channel filter clear button
            if let ch = model.selectedChannel {
                Button(action: { model.selectedChannel = nil }) {
                    HStack(spacing: 3) {
                        Text("仅 \(ch.rawValue)")
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.cyan.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .help("点击清除通道筛选，显示全部任务")
            }

            // Minimize (dock to edge), Maximize (fill screen), Close (quit)
            HStack(spacing: 6) {
                windowBtn(icon: "minus", color: Color(red: 0.98, green: 0.76, blue: 0.22), help: "最小化（贴边隐藏）", action: onMinimize)
                windowBtn(icon: model.isMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                          color: Color(red: 0.24, green: 0.82, blue: 0.46),
                          help: model.isMaximized ? "还原窗口大小" : "最大化铺满桌面",
                          action: onToggleMaximize)
                windowBtn(icon: "xmark", color: Color(red: 0.98, green: 0.36, blue: 0.32), help: "关闭退出", action: onClose)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Color.white.opacity(0.03))
    }

    private func statPill(color: Color, text: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.white.opacity(0.07)))
    }

    private func windowBtn(icon: String, color: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color.opacity(0.88)).frame(width: 15, height: 15)
                Image(systemName: icon)
                    .font(.system(size: 8, weight: .black))
                    .foregroundColor(.black.opacity(0.75))
            }
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Top Clickable Quota Filter Bar (Friday / CatPaw / Codex)

    private var quotaStrip: some View {
        HStack(spacing: 8) {
            ForEach(model.snapshot.quotas) { q in
                let isSelected = model.selectedChannel == q.channel
                let count = model.snapshot.tasks.filter { $0.channel == q.channel }.count
                Button(action: { model.toggleChannelFilter(q.channel) }) {
                    HStack(spacing: 6) {
                        ChannelBadgeIcon(channel: q.channel, size: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(q.channel.rawValue)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(isSelected ? .white : .white.opacity(0.62))
                                Text("\(count)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundColor(isSelected ? .black : .white.opacity(0.75))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 0.5)
                                    .background(Capsule().fill(isSelected ? Color.cyan : Color.white.opacity(0.14)))
                            }
                            if !q.statusText.isEmpty {
                                Text(q.statusText)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.95))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? Color.cyan.opacity(0.20) : Color.white.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isSelected ? Color.cyan.opacity(0.85) : Color.white.opacity(0.08), lineWidth: isSelected ? 1.4 : 0.8)
                    )
                    .opacity(model.selectedChannel == nil || isSelected ? 1.0 : 0.52)
                }
                .buttonStyle(.plain)
                .help(q.detailText.isEmpty
                      ? "\(q.channel.rawValue)（点击\(isSelected ? "显示全部" : "仅看此通道任务")）"
                      : "\(q.channel.rawValue)（点击\(isSelected ? "显示全部" : "仅看此通道任务")）：\(q.detailText)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: - Task List / Grid Area (Default 1 per row; Maximized supports 1..10 per row)

    private var gridColumns: [GridItem] {
        let cols = model.isMaximized ? model.maxColumns : 1
        return Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: max(1, cols))
    }

    private var taskGridArea: some View {
        ScrollView(.vertical, showsIndicators: true) {
            let list = model.filteredTasks
            if list.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 26))
                        .foregroundColor(.white.opacity(0.25))
                    Text(model.selectedChannel == nil ? "当前无活跃终端 Agent 会话" : "当前没有 \(model.selectedChannel!.rawValue) 通道的活跃会话")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.48))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(list) { item in
                        taskCard(item)
                    }
                }
                .padding(10)
            }
        }
    }

    private func taskCard(_ item: AgentTaskItem) -> some View {
        let (accent, bgTop, bgBottom, borderAlpha): (Color, Color, Color, Double) = {
            switch item.state {
            case .running:
                return (
                    Color(red: 0.22, green: 0.90, blue: 0.52),
                    Color(red: 0.08, green: 0.26, blue: 0.16),
                    Color(red: 0.05, green: 0.17, blue: 0.11),
                    0.55
                )
            case .waiting:
                return (
                    Color(red: 1.00, green: 0.78, blue: 0.20),
                    Color(red: 0.32, green: 0.22, blue: 0.05),
                    Color(red: 0.21, green: 0.14, blue: 0.04),
                    0.75
                )
            case .done:
                return (
                    Color(red: 0.62, green: 0.68, blue: 0.76),
                    Color(red: 0.16, green: 0.17, blue: 0.21),
                    Color(red: 0.12, green: 0.13, blue: 0.16),
                    0.24
                )
            }
        }()

        return HStack(spacing: 0) {
            // Left high-contrast state bar
            Rectangle()
                .fill(accent)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)
                        .shadow(color: accent.opacity(0.9), radius: 3)
                    Text(item.tabLabel)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.96))
                        .lineLimit(1)
                    Spacer()
                    Text(item.state.rawValue)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(item.state == .waiting ? .black : .white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(accent.opacity(item.state == .done ? 0.32 : 0.85)))
                }

                // Channel icon + model + reasoning effort
                HStack(spacing: 6) {
                    ChannelBadgeIcon(channel: item.channel, size: 16)
                    Text(item.channel.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                    Text(item.modelName)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.95))
                        .lineLimit(1)
                    if !item.reasoningEffort.isEmpty {
                        Text(item.reasoningEffort)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(red: 0.98, green: 0.84, blue: 0.42))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.28)))
                    }
                    Spacer(minLength: 0)
                }

                Text(item.title)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.86))
                    .lineLimit(2)

                HStack {
                    Text(item.detail)
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.60))
                        .lineLimit(1)
                    Spacer()
                    if let pid = item.orphanPid {
                        Button("停止后台") {
                            DataCollector.stopProcess(pid: pid)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { model.refresh() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.red.opacity(0.75)))
                    } else if item.itermSessionId != nil {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.45))
                    }
                }
            }
            .padding(10)
        }
        .background(
            LinearGradient(colors: [bgTop, bgBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(accent.opacity(borderAlpha), lineWidth: item.state == .waiting ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if let sid = item.itermSessionId {
                DataCollector.focusITermSession(uniqueId: sid)
            }
        }
        .help(item.itermSessionId != nil ? "点击跳转到对应 iTerm2 标签页" : "无前台终端的后台任务")
    }

    // MARK: - Docked Edge Strip (100% on-screen 26x138)

    private var dockedStrip: some View {
        dockHandle(chevron: model.dockEdge == .left ? "chevron.right" : "chevron.left")
            .frame(width: ObserverLayout.peekWidth, height: ObserverLayout.dockHeight)
            .contentShape(Rectangle())
    }

    private func dockHandle(chevron: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: chevron)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.88))
            dockCountDot(color: Color(red: 0.22, green: 0.86, blue: 0.48), count: runningCount)
            dockCountDot(color: Color(red: 0.98, green: 0.78, blue: 0.20), count: waitingCount)
            dockCountDot(color: Color.gray.opacity(0.75), count: doneCount)
        }
        .frame(width: ObserverLayout.peekWidth, height: ObserverLayout.dockHeight)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.22, green: 0.24, blue: 0.30), Color(red: 0.12, green: 0.13, blue: 0.17)], startPoint: .leading, endPoint: .trailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.cyan.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
        .help("点击展开 AgentTaskObserver（运行 \(runningCount) / 等待 \(waitingCount) / 完成 \(doneCount)）")
    }

    private func dockCountDot(color: Color, count: Int) -> some View {
        VStack(spacing: 1) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(count)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
        }
    }
}

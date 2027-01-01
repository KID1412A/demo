import SwiftUI

enum DockEdge: String {
    case none, left, right
}

@MainActor
final class ObserverModel: ObservableObject {
    @Published var snapshot = DashboardSnapshot(quotas: [], tasks: [], updatedAt: Date()) {
        didSet { notifyBannerLayoutIfNeeded() }
    }
    // Keep the unmerged collected order so unpinning restores a task's original slot immediately.
    private var baseSnapshot: DashboardSnapshot?
    // Historical pins are not live sessions. Never use their saved state for the review.
    @Published private(set) var reviewActivity: [String: String] = [:]
    var onBannerLayoutChanged: (() -> Void)?
    private var lastBannerLayoutKey: (count: Int, hasApprovals: Bool, layout: BannerLayoutMode) = (-1, false, .auto)

    private func notifyBannerLayoutIfNeeded() {
        let key = (filteredTasks.count, hasPendingApprovals, bannerLayout)
        if key != lastBannerLayoutKey {
            lastBannerLayoutKey = key
            onBannerLayoutChanged?()
        }
    }

    var pendingApprovals: [(task: AgentTaskItem, request: PendingApproval)] {
        snapshot.tasks.flatMap { task in
            task.approvals.map { (task: task, request: $0) }
        }
    }

    var hasPendingApprovals: Bool { !pendingApprovals.isEmpty }
    @Published var dockEdge: DockEdge = .none {
        didSet { if timer != nil { updatePolling() } }
    }
    @Published var isDockPressed = false
    @Published var isMaximized: Bool = false
    @Published var windowStyle: WindowStyleMode = .standard
    @Published private(set) var pinnedSessionKeys: Set<String> = []
    @Published var preventIdleSleep: Bool = UserDefaults.standard.object(forKey: SleepSchedule.enabledKey) as? Bool ?? true
    @Published var sleepScheduleEnabled: Bool = UserDefaults.standard.object(forKey: SleepSchedule.scheduleEnabledKey) as? Bool ?? false
    @Published var sleepStartMinute: Int = UserDefaults.standard.object(forKey: SleepSchedule.startMinuteKey) as? Int ?? SleepSchedule.defaultStartMinute
    @Published var sleepEndMinute: Int = UserDefaults.standard.object(forKey: SleepSchedule.endMinuteKey) as? Int ?? SleepSchedule.defaultEndMinute
    @Published var isSleepAssertionActive: Bool = true
    @Published private(set) var manualRefresh: ManualRefresh?

    enum ManualRefresh {
        case running, complete
    }

    private var clearRefreshNotice: Task<Void, Never>?
    @Published var selectedTerminal: TerminalApp? = nil {
        didSet { notifyBannerLayoutIfNeeded() }
    }
    @Published var selectedChannel: AgentChannel? = nil {
        didSet { notifyBannerLayoutIfNeeded() }
    }
    @Published var selectedState: TaskRunState? = nil {
        didSet { notifyBannerLayoutIfNeeded() }
    }
    @Published var maxColumns: Int = 1 {
        didSet {
            let clamped = min(max(maxColumns, 1), 10)
            if clamped != maxColumns { maxColumns = clamped; return }
            UserDefaults.standard.set(clamped, forKey: "AgentTaskObserver.maxColumns")
        }
    }
    @Published var bannerLayout: BannerLayoutMode = .auto {
        didSet {
            UserDefaults.standard.set(bannerLayout.rawValue, forKey: BannerLayoutMode.defaultsKey)
            notifyBannerLayoutIfNeeded()
        }
    }
    // 最大化时的显示大小倍数，和 maxColumns 一样记住上次的选择
    static let displayScales = [1.0, 1.3, 1.7, 2.0]
    static let displaySizeNames = [1.0: "标准", 1.3: "大", 1.7: "特大", 2.0: "最大"]
    @Published var displayScale: Double = 1.0 {
        didSet {
            guard Self.displayScales.contains(displayScale) else { displayScale = 1.0; return }
            UserDefaults.standard.set(displayScale, forKey: "AgentTaskObserver.displayScale")
        }
    }

    private var timer: Timer?
    private var openCodeWatcher: DataCollector.OpenCodeWatcher?
    private var piWatcher: DataCollector.PiWatcher?
    private var changesDuringScan: [pid_t: DataCollector.OpenCodeChange] = [:]
    private var piChangesDuringScan: [pid_t: DataCollector.PiChange] = [:]
    private var isRefreshing = false
    private var collectionWaiters: [@Sendable () -> Void] = []

    var isDocked: Bool { dockEdge != .none }
    private var isExpanded: Bool { !isDocked && !NSApp.isHidden }
    private var needsDetails: Bool { manualRefresh == .running || isExpanded }

    var showTerminalFilter: Bool {
        let hasITerm = snapshot.tasks.contains { $0.terminalApp == .iterm2 }
        let hasGhostty = snapshot.tasks.contains { $0.terminalApp == .ghostty }
        return hasITerm && hasGhostty
    }

    var hasActiveFilter: Bool { selectedTerminal != nil || selectedChannel != nil || selectedState != nil }

    var activeFilterLabels: [String] {
        [selectedTerminal?.rawValue, selectedChannel?.rawValue, selectedState?.rawValue].compactMap { $0 }
    }

    var filteredTasks: [AgentTaskItem] {
        snapshot.tasks.filter { item in
            if let term = selectedTerminal, item.terminalApp != term { return false }
            if let ch = selectedChannel, item.channel != ch { return false }
            if let state = selectedState, item.displayedState != state { return false }
            return true
        }
    }

    func taskCount(for terminal: TerminalApp) -> Int {
        snapshot.tasks.filter { item in
            item.terminalApp == terminal
                && (selectedChannel == nil || item.channel == selectedChannel)
                && (selectedState == nil || item.displayedState == selectedState)
        }.count
    }

    func taskCount(for channel: AgentChannel) -> Int {
        snapshot.tasks.filter { item in
            item.channel == channel
                && (selectedTerminal == nil || item.terminalApp == selectedTerminal)
                && (selectedState == nil || item.displayedState == selectedState)
        }.count
    }

    func taskCount(for state: TaskRunState) -> Int {
        snapshot.tasks.filter { item in
            item.displayedState == state
                && (selectedTerminal == nil || item.terminalApp == selectedTerminal)
                && (selectedChannel == nil || item.channel == selectedChannel)
        }.count
    }

    init() {
        let saved = UserDefaults.standard.integer(forKey: "AgentTaskObserver.maxColumns")
        if (1...10).contains(saved) {
            maxColumns = saved
        }
        let savedScale = UserDefaults.standard.double(forKey: "AgentTaskObserver.displayScale")
        if Self.displayScales.contains(savedScale) {
            displayScale = savedScale
        }
        if let rawBanner = UserDefaults.standard.string(forKey: BannerLayoutMode.defaultsKey),
           let savedBanner = BannerLayoutMode(rawValue: rawBanner) {
            bannerLayout = savedBanner
        }
        pinnedSessionKeys = PinnedSessionsStore.shared.keys()
    }

    func isPinned(_ task: AgentTaskItem) -> Bool {
        guard let key = SessionPinning.key(for: task) else { return false }
        return pinnedSessionKeys.contains(key)
    }

    func togglePin(_ task: AgentTaskItem) -> (pinned: Bool, saved: Bool)? {
        guard SessionPinning.key(for: task) != nil else { return nil }
        let result = PinnedSessionsStore.shared.toggle(task)
        if result.saved {
            pinnedSessionKeys = PinnedSessionsStore.shared.keys()
            publish(baseSnapshot ?? snapshot)
        }
        return result
    }

    func refreshPins() {
        pinnedSessionKeys = PinnedSessionsStore.shared.keys()
        publish(baseSnapshot ?? snapshot)
    }

    func toggleTerminalFilter(_ term: TerminalApp) {
        selectedTerminal = (selectedTerminal == term) ? nil : term
    }

    func toggleChannelFilter(_ ch: AgentChannel) {
        selectedChannel = (selectedChannel == ch) ? nil : ch
    }

    func toggleStateFilter(_ state: TaskRunState) {
        selectedState = (selectedState == state) ? nil : state
    }

    func clearAllFilters() {
        selectedTerminal = nil
        selectedChannel = nil
        selectedState = nil
    }

    func start() {
        updatePolling()
        refresh()
    }

    func updatePolling() {
        let interval: TimeInterval = isExpanded ? 3 : 10
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refreshManually() {
        guard manualRefresh != .running else { return }
        clearRefreshNotice?.cancel()
        manualRefresh = .running
        // If the timer started a collection already, show the result of that collection.
        refresh()
    }

    private func openCodeChanged(_ change: DataCollector.OpenCodeChange) {
        if isRefreshing { changesDuringScan[change.pid] = change }
        let source = baseSnapshot ?? snapshot
        var tasks = source.tasks
        if change.apply(to: &tasks) {
            let updated = DashboardSnapshot(quotas: source.quotas, tasks: tasks, updatedAt: Date())
            baseSnapshot = updated
            publish(updated)
        } else if !isRefreshing {
            refresh()
        }
    }

    private func piChanged(_ change: DataCollector.PiChange) {
        if isRefreshing { piChangesDuringScan[change.pid] = change }
        let source = baseSnapshot ?? snapshot
        var tasks = source.tasks
        if change.apply(to: &tasks) {
            let updated = DashboardSnapshot(quotas: source.quotas, tasks: tasks, updatedAt: Date())
            baseSnapshot = updated
            publish(updated)
        } else if !isRefreshing {
            refresh()
        }
    }

    func refresh(onCollected: (@Sendable () -> Void)? = nil) {
        if let onCollected { collectionWaiters.append(onCollected) }
        guard !isRefreshing else { return }
        if openCodeWatcher == nil || openCodeWatcher?.isCancelled == true {
            openCodeWatcher = DataCollector.OpenCodeWatcher(home: FileManager.default.homeDirectoryForCurrentUser) { [weak self] change in
                DispatchQueue.main.async { [weak self] in self?.openCodeChanged(change) }
            }
        }
        if piWatcher == nil || piWatcher?.isCancelled == true {
            piWatcher = DataCollector.PiWatcher(home: FileManager.default.homeDirectoryForCurrentUser) { [weak self] change in
                DispatchQueue.main.async { [weak self] in self?.piChanged(change) }
            }
        }
        isRefreshing = true
        // A scan already in flight may predate the new session. Batch later requests into the next scan.
        let waiters = collectionWaiters
        collectionWaiters.removeAll()
        let detailed = needsDetails
        DispatchQueue.global(qos: .utility).async {
            let snap = DataCollector.collect(detailed: detailed)
            Task { @MainActor [weak self] in
                guard let self else { return }
                PermissionBridge.live.publishTasks(snap.tasks)
                waiters.forEach { $0() }
                // An older in-flight snapshot must not undo an event that was already displayed.
                var tasks = snap.tasks
                var rescan = false
                for change in self.changesDuringScan.values {
                    if !change.apply(to: &tasks) { rescan = true }
                }
                self.changesDuringScan.removeAll()
                for change in self.piChangesDuringScan.values {
                    if !change.apply(to: &tasks) { rescan = true }
                }
                self.piChangesDuringScan.removeAll()
                let collected = DashboardSnapshot(quotas: snap.quotas, tasks: tasks, updatedAt: snap.updatedAt)
                self.baseSnapshot = collected
                self.publish(collected)
                self.isRefreshing = false
                if rescan || !self.collectionWaiters.isEmpty || (!detailed && self.needsDetails) {
                    self.refresh()
                    return
                }
                if self.manualRefresh == .running {
                    self.manualRefresh = .complete
                    self.clearRefreshNotice = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        self?.manualRefresh = nil
                    }
                }
            }
        }
    }

    func refreshApprovals() {
        publish(baseSnapshot ?? snapshot)
    }

    private func publish(_ snap: DashboardSnapshot) {
        // Use live requests even when the collection began before a grant or cancellation.
        let liveTasks = DataCollector.applyingApprovals(PermissionBridge.live.pendingRequests(), to: snap.tasks)
        let activity = WorkReviewWindow.activity(liveTasks)
        if reviewActivity != activity { reviewActivity = activity }
        let tasks = PinnedSessionsStore.shared.merging(liveTasks)
        let previousTasks = snapshot.tasks
        let previousApprovalIDs = Set(previousTasks.flatMap { $0.approvals.map(\.id) })
        if tasks != previousTasks || snap.quotas != snapshot.quotas {
            snapshot = DashboardSnapshot(quotas: snap.quotas, tasks: tasks, updatedAt: snap.updatedAt)
        }
        for id in tasks.flatMap({ $0.approvals.map(\.id) }) where !previousApprovalIDs.contains(id) {
            PermissionBridge.diagnose("panel_request_in_snapshot", requestID: id)
        }
        if selectedTerminal != nil && !showTerminalFilter {
            selectedTerminal = nil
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
            if channel == .codex, let icon = Self.codexIcon {
                // 官方图标自带深色圆角底，直接铺满整个外框
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.56, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .shadow(color: glowColor.opacity(0.45), radius: 2)
    }

    // build.sh 会把 Codex-icon.png 拷进应用；不在应用包里运行（如 --self-test）时为空，退回系统符号
    private static let codexIcon: NSImage? =
        Bundle.main.url(forResource: "Codex-icon", withExtension: "png").flatMap { NSImage(contentsOf: $0) }

    private var symbolName: String {
        switch channel {
        case .friday: return "bolt.fill"
        case .catpaw: return "pawprint.fill"
        case .codex:  return "chevron.left.forwardslash.chevron.right"
        case .pi:     return "terminal"
        }
    }

    private var glowColor: Color {
        switch channel {
        case .friday: return Color(red: 1.0, green: 0.62, blue: 0.18)
        case .catpaw: return Color(red: 0.72, green: 0.42, blue: 1.0)
        case .codex, .pi: return Color.white
        }
    }

    private var bgGradient: LinearGradient {
        switch channel {
        case .friday:
            return LinearGradient(colors: [Color(red: 1.0, green: 0.68, blue: 0.20), Color(red: 0.92, green: 0.36, blue: 0.16)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .catpaw:
            return LinearGradient(colors: [Color(red: 0.76, green: 0.45, blue: 1.0), Color(red: 0.46, green: 0.24, blue: 0.88)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .codex, .pi:
            // 黑底配白色花瓣结；比面板底色略深一点，方形轮廓才看得出来
            return LinearGradient(colors: [Color(red: 0.16, green: 0.16, blue: 0.18), Color(red: 0.05, green: 0.05, blue: 0.06)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

// MARK: - Main Dashboard View

private struct PanelPressStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(.white.opacity(configuration.isPressed ? 0.23 : 0))
                    .allowsHitTesting(false)
            }
    }
}

struct ObserverRootView: View {
    @ObservedObject var model: ObserverModel
    let onMinimize: () -> Void
    let onToggleMaximize: () -> Void
    let onExpand: () -> Void
    let onClose: () -> Void
    var onSelectWindowStyle: (WindowStyleMode) -> Void = { _ in }
    var onInputActiveChanged: (Bool) -> Void = { _ in }
    var onOpenWebUI: () -> Void = {}
    var onCopyWebURL: () -> String = { "" }
    var onShowPairingQR: () -> Void = {}
    var onShowReview: () -> Void = {}
    @StateObject private var taskCenter = TaskCenter()

    private func showCenter(_ tab: TaskCenter.Tab, task: String? = nil) {
        taskCenter.show(tab, task: task, model: model, approval: { request, item in
            AnyView(approvalDetails(request, item: item))
        }, jump: { item in jumpToTerminal(item) })
    }

    private var attentionCount: Int {
        model.snapshot.tasks.filter { taskCenter.attention($0) != nil }.count
    }

    @ViewBuilder private func workspaceLine(_ item: AgentTaskItem) -> some View {
        if let repo = taskCenter.scan.workspace(item.workingDirectory) {
            let risk = taskCenter.scan.risk(repo.root, tasks: model.snapshot.tasks)
            Button { showCenter(.workspace, task: item.id) } label: {
                HStack(spacing: 5) {
                    Image(systemName: risk == nil ? "arrow.triangle.branch" : "exclamationmark.triangle.fill")
                    Text("\(repo.name) · \(repo.branch)").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    Text(risk ?? repo.summary).lineLimit(1)
                }.font(.system(size: scaled(10), weight: .medium))
                    .foregroundColor(repo.hasConflict ? .red : (risk == nil ? .cyan : .orange))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看工作目录变更：\(repo.root)")
        }
    }
    var webModeProvider: () -> WebAccessMode = { .privateLAN }
    var onSelectWebMode: (WebAccessMode) -> Void = { _ in }
    var onRotateToken: () -> Void = {}
    var preventIdleSleepProvider: () -> Bool = { true }
    var onTogglePreventIdleSleep: () -> Void = {}
    var onConfigureSleepSchedule: () -> Void = {}
    @State private var stopConfirmation: (taskID: String, sessionID: String, token: UUID)?
    @State private var stoppingTasks: Set<String> = []
    @State private var jumpingTaskID: String?
    @State private var jumpNotice: (taskID: String, sessionID: String, text: String)?
    @State private var actionNotice: (id: UUID, text: String)?
    @State private var showSessionHistory = false
    @State private var replyingTaskID: String?
    @State private var replyDraft: String = ""
    @State private var sendingTaskID: String?
    @State private var sendNotice: (taskID: String, sessionID: String, text: String, isError: Bool, token: UUID)?
    @State private var recentReplies: [String] = []
    @State private var loadingReplies: Bool = false
    @State private var hoveringSleepBtn: Bool = false
    @State private var selectedApprovalID: UUID?
    @State private var submittingApprovals: Set<UUID> = []
    @State private var pinMenuTaskID: String?
    @FocusState private var replyFieldFocused: Bool

    private var isBannerMode: Bool { !model.isMaximized && model.windowStyle.isBanner }

    @discardableResult
    private func showNotice(_ text: String, autoDismiss: Bool = true) -> UUID {
        let id = UUID()
        actionNotice = (id, text)
        if autoDismiss {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if actionNotice?.id == id {
                    actionNotice = nil
                }
            }
        }
        return id
    }

    private var runningCount: Int { model.snapshot.tasks.filter { $0.displayedState == .running }.count }
    private var waitingCount: Int { model.snapshot.tasks.filter { $0.displayedState == .waiting }.count }
    private var doneCount: Int    { model.snapshot.tasks.filter { $0.displayedState == .done }.count }
    private var failedCount: Int  { model.snapshot.tasks.filter { $0.displayedState == .failed }.count }

    var body: some View {
        ZStack {
            if model.isDocked {
                dockedStrip
            } else {
                fullDashboard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.snapshot.tasks, initial: true) { _, tasks in taskCenter.update(tasks) }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                taskCenter.update(model.snapshot.tasks)
            }
        }
        .onChange(of: model.snapshot.tasks.map(\.id)) { _, ids in
            if let replyingTaskID, !ids.contains(replyingTaskID) {
                closeQuickReply()
            }
        }
        .onChange(of: model.isDocked) { _, docked in
            if docked && replyingTaskID != nil {
                closeQuickReply()
            }
        }
        .sheet(isPresented: $showSessionHistory) { SessionHistoryBrowser() }
        .contextMenu {
            if model.isDocked {
                Button("展开面板", action: onExpand)
            } else {
                Button("最小化贴边", action: onMinimize)
                Button(model.isMaximized ? "还原窗口" : "最大化铺满", action: onToggleMaximize)
                Menu("窗口样式（\(model.isMaximized ? "最大化" : model.windowStyle.label)）") {
                    ForEach(WindowStyleMode.presets, id: \.rawValue) { style in
                        let selected = !model.isMaximized && model.windowStyle == style
                        Button((selected ? "✓ " : "") + "\(style.label)（置顶）") {
                            onSelectWindowStyle(style)
                        }
                    }
                    if model.isMaximized || model.windowStyle == .custom {
                        Divider()
                        Text(model.isMaximized ? "当前：最大化（不置顶）" : "当前：自由尺寸（不置顶）")
                    }
                }
                if isBannerMode {
                    Menu("横幅布局（\(model.bannerLayout.label)）") {
                        ForEach(BannerLayoutMode.allOptions, id: \.self) { option in
                            Button((model.bannerLayout == option ? "✓ " : "") + option.label) {
                                model.bannerLayout = option
                            }
                        }
                    }
                }
                if model.hasActiveFilter {
                    Button("清除筛选（显示全部任务）") { model.clearAllFilters() }
                }
            }
            Divider()
            Menu("远程模式：\(webModeProvider().label)") {
                ForEach(WebAccessMode.allCases, id: \.rawValue) { m in
                    Button((webModeProvider() == m ? "✓ " : "") + m.label) {
                        onSelectWebMode(m)
                        showNotice("已切换为 \(m.label)")
                    }
                }
            }
            Button("在浏览器打开网页版", action: onOpenWebUI)
            Button("显示手机配对二维码…", action: onShowPairingQR)
            Button("拷贝手机访问地址（当前模式）") {
                let url = onCopyWebURL()
                if !url.isEmpty { showNotice("已拷贝访问地址（一次性配对码，2 分钟内有效）") }
            }
            Button("轮换访问令牌（旧令牌立即失效）") {
                onRotateToken()
                showNotice("已轮换访问令牌，请重新拷贝访问地址")
            }
            Button((model.preventIdleSleep ? "✓ " : "") + "锁屏防休眠（保持手机在线）") {
                onTogglePreventIdleSleep()
                showNotice(model.preventIdleSleep ? "已开启锁屏防休眠（仍可正常锁屏息屏）" : "已关闭锁屏防休眠")
            }
            Button(model.sleepScheduleEnabled
                   ? "设置防休眠时间段（\(SleepSchedule.rangeLabel(startMinute: model.sleepStartMinute, endMinute: model.sleepEndMinute))）…"
                   : "设置防休眠时间段（当前全天）…", action: onConfigureSleepSchedule)
            Divider()
            Button("需要我处理（\(attentionCount)）") { showCenter(.inbox) }
            Button("工作空间") { showCenter(.workspace) }
            Button("工作回顾", action: onShowReview)
            Button("全部历史会话") { showSessionHistory = true }
            Button(model.manualRefresh == .running ? "刷新中…" : "立即刷新") { model.refreshManually() }
                .disabled(model.manualRefresh == .running)
            Button("退出 AgentTaskObserver", action: onClose)
        }
    }

    private var fullDashboard: some View {
        VStack(spacing: 0) {
            titleBar
                .zIndex(10)
            Divider().background(Color.white.opacity(0.10))
            if model.showTerminalFilter {
                terminalStrip
                Divider().background(Color.white.opacity(0.10))
            }
            if !isBannerMode {
                quotaStrip
                Divider().background(Color.white.opacity(0.10))
            }
            if let refresh = model.manualRefresh {
                Label(refresh == .running ? "正在刷新…" : "已刷新",
                      systemImage: refresh == .running ? "arrow.clockwise" : "checkmark")
                    .font(.system(size: scaled(11)))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            if let actionNotice {
                HStack {
                    Text(actionNotice.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("关闭") { self.actionNotice = nil }
                        .padding(4)
                        .buttonStyle(PanelPressStyle())
                }
                .font(.system(size: scaled(11)))
                .padding(8)
            }
            if isBannerMode && model.windowStyle == .bottomBanner && model.hasPendingApprovals {
                bannerApprovalBar
                Divider().background(Color.white.opacity(0.14))
            }
            taskGridArea
            if isBannerMode && model.windowStyle == .topBanner && model.hasPendingApprovals {
                Divider().background(Color.white.opacity(0.14))
                bannerApprovalBar
            }
        }
        .background(
            RoundedRectangle(cornerRadius: model.isMaximized ? 8 : (model.windowStyle.isBanner ? 10 : 14), style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.12, green: 0.13, blue: 0.17), Color(red: 0.07, green: 0.08, blue: 0.11)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: model.isMaximized ? 8 : (model.windowStyle.isBanner ? 10 : 14), style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 12, y: 5)
        .padding(model.isMaximized ? 2 : 5)
    }

    private var titleBar: some View {
        ViewThatFits(in: .horizontal) {
            titleBarContents(compact: false)
            titleBarContents(compact: true)
        }
        .frame(height: isBannerMode ? 42 : 36)
        .background(Color.white.opacity(0.03))
    }

    private func titleBarContents(compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 8) {
            HStack(spacing: compact ? 3 : 5) {
                let titleFailedCount = model.taskCount(for: .failed)
                statPill(compact: compact, state: .running, color: Color(red: 0.22, green: 0.86, blue: 0.48), label: "运行", count: model.taskCount(for: .running))
                statPill(compact: compact, state: .waiting, color: Color(red: 0.98, green: 0.78, blue: 0.20), label: "等待", count: model.taskCount(for: .waiting))
                statPill(compact: compact, state: .done, color: Color.gray.opacity(0.75), label: "完成", count: model.taskCount(for: .done))
                if titleFailedCount > 0 || model.selectedState == .failed {
                    statPill(compact: compact, state: .failed, color: .red, label: "失败", count: titleFailedCount)
                }
            }

            Spacer(minLength: compact ? 2 : 6)

            if !compact || isBannerMode {
                Button { showCenter(.inbox) } label: {
                    Label("待处理 \(attentionCount)", systemImage: "tray")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(attentionCount > 0 ? Color.orange : Color.secondary)
                }.buttonStyle(.plain).help("需要我处理")
            }
            if isBannerMode {
                bannerQuotaPills
                Spacer(minLength: 6)
            }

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

                // Display size selector when maximized (text, icons and padding scale together)
                HStack(spacing: 4) {
                    Text("大小")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.62))
                    Picker("", selection: $model.displayScale) {
                        ForEach(ObserverModel.displayScales, id: \.self) { scale in
                            Text(ObserverModel.displaySizeNames[scale] ?? "标准").tag(scale)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 68)
                }
                .padding(.trailing, 6)
                .help("最大化时的显示大小：任务卡片和顶部两个栏的字、图标一起放大")
            }

            // In compact mode, clearing filters is in the same menu as history.
            if model.hasActiveFilter && !compact {
                let parts = model.activeFilterLabels
                Button(action: { model.clearAllFilters() }) {
                    HStack(spacing: 3) {
                        Text("仅 \(parts.joined(separator: " · "))")
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.cyan.opacity(0.16)))
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 9))
                .help("点击清除全部筛选，显示全部任务")
            }

            // Prevent idle sleep toggle + Minimize / Maximize / Close
            HStack(spacing: compact ? 3 : 6) {
                let sleepActive = model.isSleepAssertionActive
                let sleepPausedBySchedule = model.preventIdleSleep && model.sleepScheduleEnabled && !sleepActive
                let sleepIcon = !model.preventIdleSleep ? "moon.zzz.fill" : (sleepPausedBySchedule ? "clock.fill" : "cup.and.saucer.fill")
                let sleepTint: Color = !model.preventIdleSleep
                    ? .white.opacity(0.45)
                    : (sleepPausedBySchedule ? Color.cyan.opacity(0.85) : Color(red: 0.98, green: 0.82, blue: 0.34))
                let sleepBg: Color = !model.preventIdleSleep
                    ? Color.white.opacity(0.08)
                    : (sleepPausedBySchedule ? Color.cyan.opacity(0.16) : Color(red: 0.98, green: 0.78, blue: 0.24).opacity(0.20))
                let sleepBorder: Color = !model.preventIdleSleep
                    ? Color.white.opacity(0.14)
                    : (sleepPausedBySchedule ? Color.cyan.opacity(0.55) : Color(red: 0.98, green: 0.78, blue: 0.24).opacity(0.65))
                let rangeText = SleepSchedule.rangeLabel(startMinute: model.sleepStartMinute, endMinute: model.sleepEndMinute)
                let sleepHoverText: String = {
                    if !model.preventIdleSleep { return "锁屏防休眠：已关闭（左键开启，右键设时段）" }
                    if !model.sleepScheduleEnabled { return "锁屏防休眠：全天生效中（左键关闭，右键设时段）" }
                    return sleepActive
                        ? "锁屏防休眠：生效中 \(rangeText)（左键关闭，右键改时段）"
                        : "锁屏防休眠：时段外暂停 \(rangeText)（右键改时段）"
                }()

                if !compact {
                    Button { showSessionHistory = true } label: {
                        Label("全部历史会话", systemImage: "clock.arrow.circlepath").labelStyle(.iconOnly)
                    }.buttonStyle(.plain).help("全部历史会话")
                }
                Menu {
                    Button("需要我处理（\(attentionCount)）") { showCenter(.inbox) }
                    Button("工作空间") { showCenter(.workspace) }
                    Divider()
                    Button("工作回顾", action: onShowReview)
                    if compact {
                        Button("全部历史会话") { showSessionHistory = true }
                        if model.hasActiveFilter {
                            Button("清除筛选（显示全部任务）") { model.clearAllFilters() }
                        }
                        Divider()
                    }
                    ForEach(WindowStyleMode.presets, id: \.rawValue) { style in
                        let selected = !model.isMaximized && model.windowStyle == style
                        Button {
                            onSelectWindowStyle(style)
                        } label: {
                            Label(
                                (selected ? "✓ " : "") + "\(style.label)（置顶）",
                                systemImage: style.iconName
                            )
                        }
                    }
                    if isBannerMode {
                        Divider()
                        Menu("横幅布局（\(model.bannerLayout.label)）") {
                            ForEach(BannerLayoutMode.allOptions, id: \.self) { option in
                                Button((model.bannerLayout == option ? "✓ " : "") + option.label) {
                                    model.bannerLayout = option
                                }
                            }
                        }
                    }
                    Divider()
                    if model.isMaximized {
                        Text("当前：最大化（不置顶）")
                    } else if model.windowStyle == .custom {
                        Text("当前：自由尺寸（不置顶）")
                    } else {
                        Text("拖拽边缘缩放后自动转为自由尺寸（不置顶）")
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: compact ? "ellipsis.circle" : model.isMaximized ? "arrow.up.left.and.arrow.down.right" : model.windowStyle.iconName)
                            .font(.system(size: 10, weight: .semibold))
                        if !model.isMaximized && model.windowStyle.isPreset {
                            Circle()
                                .fill(Color.cyan.opacity(0.85))
                                .frame(width: 4, height: 4)
                        }
                    }
                    .foregroundColor(!model.isMaximized && model.windowStyle.isPreset ? .white.opacity(0.88) : .white.opacity(0.52))
                    .frame(width: 26, height: 18)
                    .background(Capsule().fill(Color.white.opacity(!model.isMaximized && model.windowStyle.isPreset ? 0.12 : 0.06)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8).allowsHitTesting(false))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(compact ? "更多：历史会话、窗口样式与筛选" : "窗口样式：当前为\(model.isMaximized ? "最大化（不置顶）" : "\(model.windowStyle.label)（\(model.windowStyle.floatsAboveOthers ? "置顶" : "不置顶")）")")
                .accessibilityLabel(compact ? "历史会话与窗口菜单" : "切换窗口样式")

                Button(action: onTogglePreventIdleSleep) {
                    Image(systemName: sleepIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(sleepTint)
                        .frame(width: 22, height: 18)
                        .background(Capsule().fill(sleepBg))
                        .overlay(Capsule().strokeBorder(sleepBorder, lineWidth: 0.8).allowsHitTesting(false))
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 9))
                .onHover { hoveringSleepBtn = $0 }
                .contextMenu {
                    Button(model.preventIdleSleep ? "关闭锁屏防休眠" : "开启锁屏防休眠", action: onTogglePreventIdleSleep)
                    Button("设置防休眠时间段…", action: onConfigureSleepSchedule)
                }
                .overlay(alignment: .topTrailing) {
                    if hoveringSleepBtn {
                        Text(sleepHoverText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.white.opacity(0.95))
                            .fixedSize()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color(red: 0.10, green: 0.12, blue: 0.18).opacity(0.96))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                            )
                            .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                            .offset(y: 24)
                            .allowsHitTesting(false)
                    }
                }
                .zIndex(20)
                .help(sleepHoverText)
                .accessibilityLabel(sleepHoverText)

                windowBtn(icon: "minus", color: Color(red: 0.98, green: 0.76, blue: 0.22), help: "最小化（贴边隐藏）", action: onMinimize)
                windowBtn(icon: model.isMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                          color: Color(red: 0.24, green: 0.82, blue: 0.46),
                          help: model.isMaximized ? "还原窗口大小" : "最大化铺满桌面",
                          action: onToggleMaximize)
                windowBtn(icon: "xmark", color: Color(red: 0.98, green: 0.36, blue: 0.32), help: "关闭退出", action: onClose)
            }
        }
        .padding(.horizontal, compact ? 6 : 12)
    }

    private func statPill(compact: Bool, state: TaskRunState, color: Color, label: String, count: Int) -> some View {
        let isSelected = model.selectedState == state
        let icon: String
        switch state {
        case .running: icon = "play.fill"
        case .waiting: icon = "pause.fill"
        case .done: icon = "checkmark"
        case .failed: icon = "exclamationmark.triangle.fill"
        }
        return Button(action: { model.toggleStateFilter(state) }) {
            HStack(spacing: compact ? 2 : 5) {
                if compact {
                    Image(systemName: icon).font(.system(size: 8, weight: .bold)).accessibilityHidden(true)
                } else {
                    Text(label)
                }
                Text(verbatim: String(count))
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(isSelected ? .white : color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, compact ? 3 : 6)
            .padding(.vertical, compact ? 4 : 2)
            .background(Capsule().fill(isSelected ? color.opacity(0.28) : Color.white.opacity(0.07)))
                .overlay(
                    Capsule().strokeBorder(isSelected ? color.opacity(0.92) : Color.clear, lineWidth: 1.2)
                )
                .opacity(model.selectedState == nil || isSelected ? 1.0 : 0.55)
        }
        .buttonStyle(PanelPressStyle(cornerRadius: 9))
        .accessibilityLabel("\(label) \(count)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("\(state.rawValue)（\(count) 个任务，点击\(isSelected ? "显示全部状态" : "仅看此状态任务")）")
    }

    private func windowBtn(icon: String, color: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color.opacity(0.88)).frame(width: 15, height: 15)
                Image(systemName: icon)
                    .font(.system(size: 8, weight: .black))
                    .foregroundColor(.black.opacity(0.75))
            }
            .frame(width: 22, height: 22)
        }
        .buttonStyle(PanelPressStyle(cornerRadius: 11))
        .accessibilityLabel(help)
        .help(help)
    }

    // 顶栏用的两个终端应用图标（build.sh 会拷进应用包），只读一次
    private static let termIcons: [TerminalApp: NSImage] = {
        var icons = [TerminalApp: NSImage]()
        for (term, name) in [(TerminalApp.iterm2, "iTerm-icon"), (.ghostty, "Ghostty-icon")] {
            if let url = Bundle.main.url(forResource: name, withExtension: "png"),
               let img = NSImage(contentsOf: url) {
                icons[term] = img
            }
        }
        return icons
    }()

    // MARK: - Top Clickable Terminal Filter Bar (iTerm2 / Ghostty)

    // 最大化时的显示大小倍数；标题栏是操作区不跟着放大，普通窗口和贴边状态恒为 1
    private var uiScale: CGFloat { model.isMaximized ? CGFloat(model.displayScale) : 1 }

    // 按显示大小放大后的字号、图标或间距
    private func scaled(_ size: CGFloat) -> CGFloat { size * uiScale }

    // 顶栏和卡片里的终端标志（抠出的图不是正方形，等比缩放不拉伸）
    private func termMark(_ icon: NSImage, size: CGFloat = 13) -> some View {
        Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }

    private var terminalStrip: some View {
        HStack(spacing: 8) {
            ForEach(TerminalApp.allCases) { term in
                let isSelected = model.selectedTerminal == term
                let count = model.taskCount(for: term)
                let accent: Color = term == .ghostty
                    ? Color(red: 0.64, green: 0.50, blue: 1.0)
                    : Color(red: 0.24, green: 0.84, blue: 0.66)
                let symbol = term == .ghostty ? "sparkles.rectangle.stack.fill" : "terminal.fill"

                Button(action: { model.toggleTerminalFilter(term) }) {
                    HStack(spacing: 6) {
                        // 终端自己的应用图标；不在应用包里运行时为空，退回系统符号
                        if let icon = Self.termIcons[term] {
                            termMark(icon, size: scaled(13))
                        } else {
                            Image(systemName: symbol)
                                .font(.system(size: scaled(11), weight: .semibold))
                                .foregroundColor(isSelected ? .white : accent)
                        }
                        Text(term.rawValue)
                            .font(.system(size: scaled(10.5), weight: .bold, design: .monospaced))
                            .foregroundColor(isSelected ? .white : .white.opacity(0.78))
                        Spacer(minLength: 0)
                        Text("\(count)")
                            .font(.system(size: scaled(9.5), weight: .bold, design: .monospaced))
                            .foregroundColor(isSelected ? .black : .white.opacity(0.80))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(isSelected ? accent : Color.white.opacity(0.14)))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? accent.opacity(0.24) : Color.white.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isSelected ? accent.opacity(0.90) : Color.white.opacity(0.08), lineWidth: isSelected ? 1.3 : 0.8)
                    )
                    .opacity(model.selectedTerminal == nil || isSelected ? 1.0 : 0.72)
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 7))
                .help("\(term.rawValue)（点击\(isSelected ? "显示全部终端" : "仅看此终端任务")，可与下方通道联动筛选）")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, scaled(6))
    }

    // MARK: - Top Clickable Quota Filter Bar (Friday / CatPaw / Codex)

    private var quotaStrip: some View {
        HStack(spacing: 8) {
            ForEach(model.snapshot.quotas) { q in
                let isSelected = model.selectedChannel == q.channel
                let count = model.taskCount(for: q.channel)
                Button(action: { model.toggleChannelFilter(q.channel) }) {
                    HStack(spacing: 6) {
                        ChannelBadgeIcon(channel: q.channel, size: scaled(20))
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(q.channel.rawValue)
                                    .font(.system(size: scaled(9.5), weight: .bold, design: .monospaced))
                                    .foregroundColor(isSelected ? .white : .white.opacity(0.62))
                                Text("\(count)")
                                    .font(.system(size: scaled(9), weight: .bold, design: .monospaced))
                                    .foregroundColor(isSelected ? .black : .white.opacity(0.75))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 0.5)
                                    .background(Capsule().fill(isSelected ? Color.cyan : Color.white.opacity(0.14)))
                            }
                            if !q.statusText.isEmpty {
                                Text(q.statusText)
                                    .font(.system(size: scaled(10.5), weight: .semibold, design: .monospaced))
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
                    .opacity(model.selectedChannel == nil || isSelected ? 1.0 : 0.80)
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 8))
                .help(q.detailText.isEmpty
                      ? "\(q.channel.rawValue)（\(count) 个任务，点击\(isSelected ? "显示全部" : "仅看此通道任务")）"
                      : "\(q.channel.rawValue)（\(count) 个任务，点击\(isSelected ? "显示全部" : "仅看此通道任务")）：\(q.detailText)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, scaled(8))
    }

    // MARK: - Task List / Grid Area (Auto multi-column when widened/banner; Maximized supports 1..10 per row)

    private func gridColumns(for width: CGFloat) -> [GridItem] {
        let cols = WindowGeometry.autoColumns(
            for: width,
            isMaximized: model.isMaximized,
            isBanner: isBannerMode,
            bannerLayout: model.bannerLayout,
            maxColumns: model.maxColumns
        )
        return Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: cols)
    }

    private var taskGridArea: some View {
        GeometryReader { geo in
            let list = model.filteredTasks
            if list.isEmpty {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.system(size: scaled(26)))
                            .foregroundColor(.white.opacity(0.25))
                        Text({
                            let parts = model.activeFilterLabels
                            return parts.isEmpty ? "当前无活跃终端 Agent 会话" : "当前没有 \(parts.joined(separator: " + ")) 的活跃会话"
                        }())
                            .font(.system(size: scaled(12)))
                            .foregroundColor(.white.opacity(0.48))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                }
            } else if isBannerMode && model.bannerLayout == .singleRow {
                let approvalList = list.filter { !$0.approvals.isEmpty }
                let pinnedList = list.filter { $0.approvals.isEmpty && model.isPinned($0) }
                let normalList = list.filter { $0.approvals.isEmpty && !model.isPinned($0) }
                let dividerCount = (approvalList.isEmpty ? 0 : (!pinnedList.isEmpty || !normalList.isEmpty ? 1 : 0))
                    + (!pinnedList.isEmpty && !normalList.isEmpty ? 1 : 0)
                let count = max(1, list.count)
                let dividerSpace = CGFloat(dividerCount) * 12
                let fitWidth = (geo.size.width - 20 - dividerSpace - CGFloat(count - 1) * 10) / CGFloat(count)
                let cardWidth = max(280, fitWidth)
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(approvalList) { item in
                            taskCard(item)
                                .frame(width: cardWidth)
                        }
                        if !approvalList.isEmpty && (!pinnedList.isEmpty || !normalList.isEmpty) {
                            Rectangle()
                                .fill(Color(red: 1.00, green: 0.78, blue: 0.20).opacity(0.45))
                                .frame(width: 1.5)
                                .padding(.vertical, 6)
                                .allowsHitTesting(false)
                        }
                        ForEach(pinnedList) { item in
                            taskCard(item)
                                .frame(width: cardWidth)
                        }
                        if !pinnedList.isEmpty && !normalList.isEmpty {
                            Rectangle()
                                .fill(Color(red: 0.98, green: 0.80, blue: 0.30).opacity(0.35))
                                .frame(width: 1.5)
                                .padding(.vertical, 6)
                                .allowsHitTesting(false)
                        }
                        ForEach(normalList) { item in
                            taskCard(item)
                                .frame(width: cardWidth)
                        }
                    }
                    .padding(10)
                }
            } else {
                let approvalList = list.filter { !$0.approvals.isEmpty }
                let pinnedList = list.filter { $0.approvals.isEmpty && model.isPinned($0) }
                let normalList = list.filter { $0.approvals.isEmpty && !model.isPinned($0) }
                let cols = gridColumns(for: geo.size.width)
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        if !approvalList.isEmpty {
                            HStack(spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: scaled(9.5), weight: .bold))
                                    .foregroundColor(Color(red: 1.00, green: 0.78, blue: 0.20))
                                Text("待审批 · \(approvalList.count)")
                                    .font(.system(size: scaled(10.5), weight: .bold))
                                    .foregroundColor(Color(red: 1.00, green: 0.78, blue: 0.20))
                                Rectangle()
                                    .fill(Color(red: 1.00, green: 0.78, blue: 0.20).opacity(0.32))
                                    .frame(height: 1)
                            }
                            .padding(.horizontal, 2)
                            LazyVGrid(columns: cols, spacing: 8) {
                                ForEach(approvalList) { item in
                                    taskCard(item)
                                }
                            }
                        }
                        if !pinnedList.isEmpty {
                            HStack(spacing: 5) {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: scaled(9.5), weight: .bold))
                                    .foregroundColor(Color(red: 0.98, green: 0.80, blue: 0.30))
                                Text("已置顶 · \(pinnedList.count)")
                                    .font(.system(size: scaled(10.5), weight: .semibold))
                                    .foregroundColor(Color(red: 0.98, green: 0.80, blue: 0.30).opacity(0.90))
                                Rectangle()
                                    .fill(Color(red: 0.98, green: 0.80, blue: 0.30).opacity(0.22))
                                    .frame(height: 1)
                            }
                            .padding(.horizontal, 2)
                            .padding(.top, approvalList.isEmpty ? 0 : 2)
                            LazyVGrid(columns: cols, spacing: 8) {
                                ForEach(pinnedList) { item in
                                    taskCard(item)
                                }
                            }
                        }
                        if (!approvalList.isEmpty || !pinnedList.isEmpty) && !normalList.isEmpty {
                            HStack(spacing: 6) {
                                Text("其他会话 · \(normalList.count)")
                                    .font(.system(size: scaled(10.5), weight: .medium))
                                    .foregroundColor(.white.opacity(0.45))
                                Rectangle()
                                    .fill(Color.white.opacity(0.12))
                                    .frame(height: 1)
                            }
                            .padding(.horizontal, 2)
                            .padding(.top, 2)
                        }
                        if !normalList.isEmpty {
                            LazyVGrid(columns: cols, spacing: 8) {
                                ForEach(normalList) { item in
                                    taskCard(item)
                                }
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func taskCard(_ item: AgentTaskItem) -> some View {
        let (accent, bgTop, bgBottom, borderAlpha): (Color, Color, Color, Double) = {
            switch item.displayedState {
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
            case .failed:
                return (Color(red: 1, green: 0.48, blue: 0.44), Color(red: 0.32, green: 0.10, blue: 0.09),
                        Color(red: 0.21, green: 0.07, blue: 0.06), 0.75)
            case .done:
                return (
                    Color(red: 0.62, green: 0.68, blue: 0.76),
                    Color(red: 0.16, green: 0.17, blue: 0.21),
                    Color(red: 0.12, green: 0.13, blue: 0.16),
                    0.24
                )
            }
        }()

        let isPinned = model.isPinned(item)
        let strokeColor: Color = (isPinned && item.displayedState != .waiting && item.displayedState != .failed)
            ? Color(red: 0.98, green: 0.80, blue: 0.30).opacity(0.48)
            : accent.opacity(borderAlpha)

        return HStack(spacing: 0) {
            // Left high-contrast state bar
            Rectangle()
                .fill(accent)
                .frame(width: scaled(4))
                .allowsHitTesting(false)

            if isBannerMode {
                bannerTaskCardContent(item, accent: accent)
            } else {
                VStack(alignment: .leading, spacing: scaled(6)) {
                    taskSummary(item, accent: accent)
                    workspaceLine(item)
                    if item.terminalApp == .iterm2, let targetId = item.terminalTargetId, !targetId.isEmpty {
                        quickReplySection(for: item, targetId: targetId, accent: accent)
                    }
                    ForEach(item.approvals) { request in
                        approvalDetails(request, item: item)
                    }
                }
                .padding(scaled(10))
            }
        }
        .background {
            LinearGradient(colors: [bgTop, bgBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
            if isPinned {
                // Subtle warm elevated surface for pinned cards, keeping status hues legible.
                Color(red: 0.98, green: 0.80, blue: 0.30)
                    .opacity(item.displayedState == .done ? 0.085 : 0.045)
                    .allowsHitTesting(false)
            }
            // Keep the jump target behind the content, never around the reply or approval controls.
            if terminalDestination(for: item) != nil {
                Button {
                    if pinMenuTaskID != item.id { jumpToTerminal(item) }
                } label: {
                    Color.clear
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 10))
                .disabled(jumpingTaskID != nil)
                .accessibilityLabel("跳转到 \(item.tabLabel)：\(item.title)")
                .help("点击跳转到对应标签页")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: item.displayedState == .waiting ? 1.5 : (isPinned ? 1.2 : 1))
                .allowsHitTesting(false)
        )
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
            if SessionPinning.key(for: item) != nil { pinMenuTaskID = item.id }
        })
        .contextMenu {
            if item.workingDirectory != nil {
                Button("查看工作目录变更") { showCenter(.workspace, task: item.id) }
            }
            if SessionPinning.key(for: item) != nil {
                Button(model.isPinned(item) ? "取消置顶" : "置顶会话") { togglePin(item) }
            }
        }
        .popover(
            isPresented: Binding(
                get: { pinMenuTaskID == item.id },
                set: { if !$0 { pinMenuTaskID = nil } }
            ),
            arrowEdge: .bottom
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text(item.tabLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Button(model.isPinned(item) ? "取消置顶" : "置顶会话") {
                    togglePin(item)
                    pinMenuTaskID = nil
                }
                .frame(minWidth: 120, minHeight: 28)
            }
            .padding(12)
        }
    }

    private func togglePin(_ item: AgentTaskItem) {
        guard let result = model.togglePin(item) else { return }
        if result.saved {
            showNotice(result.pinned ? "已置顶会话，结束后仍会保留" : "已取消置顶")
        } else {
            showNotice("置顶状态保存失败，请检查磁盘权限后重试", autoDismiss: false)
        }
    }

    private func pinToggleButton(for item: AgentTaskItem) -> some View {
        Button { togglePin(item) } label: {
            Image(systemName: model.isPinned(item) ? "pin.fill" : "pin")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundColor(model.isPinned(item) ? Color(red: 0.98, green: 0.80, blue: 0.30) : .white.opacity(0.48))
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(model.isPinned(item) ? Color.yellow.opacity(0.14) : Color.white.opacity(0.06))
                )
        }
        .buttonStyle(PanelPressStyle(cornerRadius: 5))
        .disabled(SessionPinning.key(for: item) == nil)
        .help(model.isPinned(item) ? "取消置顶（也可长按或右键卡片）" : "置顶会话（也可长按或右键卡片）")
        .accessibilityLabel(model.isPinned(item) ? "取消置顶" : "置顶会话")
    }

    private func terminalDestination(for item: AgentTaskItem) -> (app: TerminalApp, id: String)? {
        guard let app = item.terminalApp, let id = item.terminalTargetId, !id.isEmpty else { return nil }
        return (app, id)
    }

    @ViewBuilder
    private func taskSummary(_ item: AgentTaskItem, accent: Color) -> some View {
        let canJump = terminalDestination(for: item) != nil
        taskSummaryContent(item, accent: accent, canJump: canJump)
        if jumpingTaskID == item.id {
            Label("正在切换终端…", systemImage: "arrow.up.right.square")
                .font(.system(size: scaled(10)))
        } else if let notice = jumpNotice, notice.taskID == item.id, notice.sessionID == item.sessionId {
            Label(notice.text, systemImage: "exclamationmark.circle")
                .font(.system(size: scaled(10)))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func taskSummaryContent(_ item: AgentTaskItem, accent: Color, canJump: Bool) -> some View {
        VStack(alignment: .leading, spacing: scaled(6)) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: scaled(8), height: scaled(8))
                        .shadow(color: accent.opacity(0.9), radius: 3)
                        // 外框和下面一行的通道图标同宽（16，随显示大小放大），标题与通道名左对齐
                        .frame(width: scaled(16))
                        .allowsHitTesting(false)
                    Text(item.tabLabel)
                        .font(.system(size: scaled(11.5), weight: .bold))
                        .foregroundColor(.white.opacity(0.96))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                    Spacer()
                    pinToggleButton(for: item)
                    Text(item.displayedState.rawValue)
                        .font(.system(size: scaled(9.5), weight: .bold))
                        .foregroundColor(item.displayedState == .done ? .white : .black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(accent.opacity(item.displayedState == .done ? 0.32 : 0.85)))
                        .allowsHitTesting(false)
                }

                // Terminal badge + channel icon + model + reasoning effort
                HStack(spacing: 6) {
                    // 和顶栏终端选择项同一条件：只有一种终端活跃时，卡片不再显示终端标志
                    if let term = item.terminalApp, model.showTerminalFilter {
                        let termColor: Color = term == .ghostty
                            ? Color(red: 0.68, green: 0.56, blue: 1.0)
                            : Color(red: 0.24, green: 0.84, blue: 0.66)
                        // 和右侧通道一样：图标 + 名字；图标不在应用包里时只留名字
                        if let icon = Self.termIcons[term] {
                            termMark(icon, size: scaled(16))
                        }
                        Text(term.rawValue)
                            .font(.system(size: scaled(10), weight: .semibold))
                            .foregroundColor(termColor)
                    }
                    ChannelBadgeIcon(channel: item.channel, size: scaled(16))
                    Text(item.channel.rawValue)
                        .font(.system(size: scaled(10), weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                    Text(item.modelName)
                        .font(.system(size: scaled(10), weight: .medium, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.95))
                        .lineLimit(1)
                    if !item.reasoningEffort.isEmpty {
                        Text(item.reasoningEffort)
                            .font(.system(size: scaled(9.5), weight: .bold, design: .monospaced))
                            .foregroundColor(Color(red: 0.98, green: 0.84, blue: 0.42))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.28)))
                    }
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)

                Text(item.title)
                    .font(.system(size: scaled(11)))
                    .foregroundColor(.white.opacity(0.86))
                    .lineLimit(2)
                    .allowsHitTesting(false)

                HStack {
                    Text(item.detail)
                        .font(.system(size: scaled(10)))
                        .foregroundColor(.white.opacity(0.60))
                        .lineLimit(1)
                    Spacer()
                    if let pid = item.orphanPid, !canJump {
                        stopButton(for: item, pid: pid)
                    } else if canJump {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: scaled(10)))
                            .foregroundColor(.white.opacity(0.45))
                            .accessibilityHidden(true)
                    }
                }
                .allowsHitTesting(!canJump)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func quickReplySection(for item: AgentTaskItem, targetId: String, accent: Color) -> some View {
        let isExpanded = replyingTaskID == item.id
        let isSending = sendingTaskID == item.id
        let notice = (sendNotice?.taskID == item.id && sendNotice?.sessionID == item.sessionId) ? sendNotice : nil

        if isExpanded {
            VStack(alignment: .leading, spacing: scaled(6)) {
                Divider()
                HStack(spacing: 6) {
                    Label("最近回复（最多 3 轮）", systemImage: "text.bubble")
                        .font(.system(size: scaled(9.5), weight: .semibold))
                        .foregroundColor(.white.opacity(0.68))
                    Spacer(minLength: 0)
                    Button {
                        reloadRecentReplies(for: item)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: scaled(9.5), weight: .semibold))
                            .foregroundColor(.white.opacity(loadingReplies ? 0.35 : 0.72))
                            .frame(minWidth: 20, minHeight: 18)
                    }
                    .buttonStyle(PanelPressStyle(cornerRadius: 4))
                    .disabled(loadingReplies)
                    .help("刷新最近回复")
                    .accessibilityLabel("刷新最近回复")
                }

                if loadingReplies && recentReplies.isEmpty {
                    Text("正在读取最近回复…")
                        .font(.system(size: scaled(10)))
                        .foregroundColor(.white.opacity(0.55))
                        .padding(.vertical, 2)
                } else if recentReplies.isEmpty {
                    Text("暂无可展示的 Agent 回复")
                        .font(.system(size: scaled(10)))
                        .foregroundColor(.white.opacity(0.50))
                        .padding(.vertical, 2)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: scaled(5)) {
                            ForEach(Array(recentReplies.enumerated()), id: \.offset) { idx, reply in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(idx == 0 ? "最新回复" : "前第 \(idx + 1) 轮")
                                        .font(.system(size: scaled(8.5), weight: .bold))
                                        .foregroundColor(idx == 0 ? accent.opacity(0.95) : .white.opacity(0.50))
                                    Text(verbatim: reply)
                                        .font(.system(size: scaled(10)))
                                        .foregroundColor(.white.opacity(idx == 0 ? 0.92 : 0.74))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.black.opacity(idx == 0 ? 0.34 : 0.22))
                                )
                            }
                        }
                    }
                    .frame(maxHeight: scaled(160))
                }

                HStack(spacing: 6) {
                    TextField("发消息给 \(item.tabLabel)…", text: $replyDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: scaled(11)))
                        .foregroundColor(.white.opacity(0.95))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.black.opacity(0.38))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(accent.opacity(0.65), lineWidth: 1)
                                .allowsHitTesting(false)
                        )
                        .focused($replyFieldFocused)
                        .disabled(isSending)
                        .onSubmit {
                            sendQuickReply(to: item, targetId: targetId)
                        }
                        .onExitCommand {
                            closeQuickReply()
                        }

                    Button {
                        sendQuickReply(to: item, targetId: targetId)
                    } label: {
                        Image(systemName: isSending ? "hourglass" : "paperplane.fill")
                            .font(.system(size: scaled(10.5), weight: .semibold))
                            .foregroundColor(.black)
                            .frame(minWidth: 26, minHeight: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(accent.opacity(replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending ? 0.35 : 0.92)))
                    }
                    .buttonStyle(PanelPressStyle(cornerRadius: 6))
                    .disabled(isSending || replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("发送消息（Enter）")
                    .accessibilityLabel("发送消息")

                    Button {
                        closeQuickReply()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: scaled(9.5), weight: .bold))
                            .foregroundColor(.white.opacity(0.75))
                            .frame(minWidth: 22, minHeight: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.10)))
                    }
                    .buttonStyle(PanelPressStyle(cornerRadius: 6))
                    .disabled(isSending)
                    .help("取消（Esc）")
                    .accessibilityLabel("取消回复")
                }

                if isSending {
                    Label("正在发送到 iTerm2…", systemImage: "paperplane")
                        .font(.system(size: scaled(10)))
                        .foregroundColor(.white.opacity(0.72))
                } else if let notice {
                    Label(notice.text, systemImage: notice.isError ? "exclamationmark.circle" : "checkmark.circle.fill")
                        .font(.system(size: scaled(10)))
                        .foregroundColor(notice.isError ? Color(red: 1, green: 0.52, blue: 0.48) : Color(red: 0.35, green: 0.90, blue: 0.62))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
        } else {
            HStack(spacing: 6) {
                if let notice {
                    Label(notice.text, systemImage: notice.isError ? "exclamationmark.circle" : "checkmark.circle.fill")
                        .font(.system(size: scaled(10)))
                        .foregroundColor(notice.isError ? Color(red: 1, green: 0.52, blue: 0.48) : Color(red: 0.35, green: 0.90, blue: 0.62))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    openQuickReply(for: item)
                } label: {
                    Label("回复", systemImage: "bubble.left")
                        .font(.system(size: scaled(10), weight: .semibold))
                        .foregroundColor(.white.opacity(0.90))
                        .padding(.horizontal, 8)
                        .frame(minHeight: 22)
                        .background(Capsule().fill(Color.white.opacity(0.11)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8).allowsHitTesting(false))
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 11))
                .disabled(sendingTaskID != nil)
                .help("直接向该 iTerm2 会话发送消息（不切换窗口）")
            }
        }
    }

    private func openQuickReply(for item: AgentTaskItem) {
        if replyingTaskID != item.id {
            replyDraft = ""
            recentReplies = []
        }
        replyingTaskID = item.id
        onInputActiveChanged(true)
        reloadRecentReplies(for: item)
        DispatchQueue.main.async {
            replyFieldFocused = true
        }
    }

    private func reloadRecentReplies(for item: AgentTaskItem) {
        let taskID = item.id
        let sid = item.sessionId
        loadingReplies = true
        DataCollector.loadRecentAgentReplies(agentKind: item.agentKind, sessionId: sid, limit: 3) { replies in
            Task { @MainActor in
                guard replyingTaskID == taskID, model.snapshot.tasks.contains(where: {
                    $0.id == taskID && $0.sessionId == sid && $0.terminalTargetId != nil
                }) else { return }
                recentReplies = replies
                loadingReplies = false
            }
        }
    }

    private func closeQuickReply() {
        replyFieldFocused = false
        replyingTaskID = nil
        replyDraft = ""
        recentReplies = []
        loadingReplies = false
        onInputActiveChanged(false)
    }

    private func sendQuickReply(to item: AgentTaskItem, targetId: String) {
        let trimmed = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sendingTaskID == nil, !trimmed.isEmpty else { return }
        sendingTaskID = item.id
        if sendNotice?.taskID == item.id { sendNotice = nil }
        DataCollector.sendToITermSession(uniqueId: targetId, taskID: item.id, text: trimmed) { result in
            Task { @MainActor in
                sendingTaskID = nil
                let token = UUID()
                switch result {
                case .sent:
                    replyDraft = ""
                    replyFieldFocused = false
                    replyingTaskID = nil
                    onInputActiveChanged(false)
                    sendNotice = (item.id, item.sessionId, "已发送", false, token)
                    model.refresh()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                        if sendNotice?.token == token {
                            sendNotice = nil
                        }
                    }
                case .failed(let message):
                    sendNotice = (item.id, item.sessionId, message, true, token)
                }
            }
        }
    }

    private func jumpToTerminal(_ item: AgentTaskItem) {
        guard jumpingTaskID == nil, let target = terminalDestination(for: item) else { return }
        if replyingTaskID != nil { closeQuickReply() }
        jumpingTaskID = item.id
        jumpNotice = nil
        DataCollector.focusTerminal(app: target.app, targetId: target.id) { result in
            Task { @MainActor in
                jumpingTaskID = nil
                switch result {
                case .focused:
                    break // The selected terminal tab is the confirmation.
                case .failed:
                    jumpNotice = (item.id, item.sessionId, "切换失败，请在终端检查目标标签是否仍打开。")
                case .unconfirmed:
                    jumpNotice = (item.id, item.sessionId, "无法确认已切到目标标签，请在终端核对。")
                }
            }
        }
    }

    private func stopButton(for item: AgentTaskItem, pid: Int32) -> some View {
        let confirming = stopConfirmation?.taskID == item.id && stopConfirmation?.sessionID == item.sessionId
        let stopping = stoppingTasks.contains(item.id)
        return Button { stopTask(item, pid: pid) } label: {
            Text(stopping ? "已发信号" : (confirming ? "确认停止" : "停止后台"))
                .font(.system(size: scaled(9.5), weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .frame(minHeight: 20)
                .background(Capsule().fill(Color.red.opacity(confirming ? 1.0 : 0.75)))
        }
        .buttonStyle(PanelPressStyle(cornerRadius: 10))
        .disabled(stopping)
        .help(confirming ? "8 秒内再点一次，发送停止信号" : "停止后台进程需要点击两次确认")
    }

    private func stopTask(_ item: AgentTaskItem, pid: Int32) {
        guard !stoppingTasks.contains(item.id), model.snapshot.tasks.contains(where: {
            $0.id == item.id && $0.sessionId == item.sessionId && $0.orphanPid == pid
        }) else { return }
        guard stopConfirmation?.taskID == item.id, stopConfirmation?.sessionID == item.sessionId else {
            let token = UUID()
            stopConfirmation = (item.id, item.sessionId, token)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if stopConfirmation?.token == token { stopConfirmation = nil }
            }
            return
        }
        stopConfirmation = nil
        switch DataCollector.stopProcess(pid: pid) {
        case .alreadyExited:
            showNotice("PID \(pid)：后台进程已退出。")
            model.refresh()
        case .failed:
            showNotice("PID \(pid)：未能发送停止信号，请在终端检查进程。", autoDismiss: false)
        case .sent:
            stoppingTasks.insert(item.id)
            let noticeID = showNotice("PID \(pid)：已发送停止信号，正在确认是否退出…", autoDismiss: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                stoppingTasks.remove(item.id)
                let exited = DataCollector.hasProcessExited(pid: pid)
                if actionNotice?.id == noticeID {
                    showNotice(exited ? "PID \(pid)：后台进程已退出。"
                                     : "PID \(pid)：已发送停止信号，暂未确认退出。",
                               autoDismiss: exited)
                }
                model.refresh()
            }
        }
    }

    @ViewBuilder
    private func bannerTaskCardContent(_ item: AgentTaskItem, accent: Color) -> some View {
        let targetId = (item.terminalApp == .iterm2 && !(item.terminalTargetId ?? "").isEmpty) ? item.terminalTargetId : nil
        let canJump = terminalDestination(for: item) != nil
        let isReplying = replyingTaskID == item.id

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)
                        .shadow(color: accent.opacity(0.9), radius: 3)
                    Text(item.tabLabel)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.96))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)

                if targetId != nil {
                    Button {
                        if isReplying {
                            closeQuickReply()
                        } else {
                            openQuickReply(for: item)
                        }
                    } label: {
                        Image(systemName: isReplying ? "bubble.left.fill" : "bubble.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(isReplying ? .black : .white.opacity(0.86))
                            .frame(width: 22, height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isReplying ? accent.opacity(0.90) : Color.white.opacity(0.10))
                            )
                    }
                    .buttonStyle(PanelPressStyle(cornerRadius: 5))
                    .disabled(sendingTaskID != nil)
                    .help(isReplying ? "收起快捷回复" : "直接向该 iTerm2 会话发送消息")
                    .accessibilityLabel(isReplying ? "收起快捷回复" : "快捷回复")
                }

                pinToggleButton(for: item)

                Text(item.displayedState.rawValue)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(item.displayedState == .done ? .white : .black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(accent.opacity(item.displayedState == .done ? 0.32 : 0.85)))
                    .allowsHitTesting(false)
            }

            HStack(spacing: 6) {
                if let term = item.terminalApp, model.showTerminalFilter {
                    if let icon = Self.termIcons[term] {
                        termMark(icon, size: 14)
                    }
                }
                ChannelBadgeIcon(channel: item.channel, size: 14)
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
                Spacer(minLength: 4)
                if let pid = item.orphanPid, !canJump {
                    stopButton(for: item, pid: pid)
                } else if canJump {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.45))
                        .accessibilityHidden(true)
                }
            }
            .allowsHitTesting(!canJump)

            if let firstApproval = item.approvals.first {
                Button {
                    selectedApprovalID = firstApproval.id
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("待审批 \(item.approvals.count) 项 · \(firstApproval.tool)")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("查看")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundColor(.yellow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.yellow.opacity(0.14)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.yellow.opacity(0.42), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    )
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 5))
                .help("在横幅审批条中定位此任务的待审批请求")
            } else {
                Text(item.title)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .allowsHitTesting(false)
            }

            if let targetId, isReplying {
                quickReplySection(for: item, targetId: targetId, accent: accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var bannerQuotaPills: some View {
        HStack(spacing: 10) {
            ForEach(model.snapshot.quotas) { q in
                let isSelected = model.selectedChannel == q.channel
                let count = model.taskCount(for: q.channel)
                Button(action: { model.toggleChannelFilter(q.channel) }) {
                    HStack(spacing: 6) {
                        ChannelBadgeIcon(channel: q.channel, size: 16)
                        Text(q.channel.rawValue)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundColor(isSelected ? .white : .white.opacity(0.78))
                        if !q.statusText.isEmpty {
                            Text(q.statusText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.95))
                                .lineLimit(1)
                        }
                        Text("\(count)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(isSelected ? .black : .white.opacity(0.82))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(isSelected ? Color.cyan : Color.white.opacity(0.14)))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.cyan.opacity(0.22) : Color.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isSelected ? Color.cyan.opacity(0.85) : Color.white.opacity(0.12), lineWidth: 0.9)
                    )
                    .opacity(model.selectedChannel == nil || isSelected ? 1.0 : 0.75)
                }
                .buttonStyle(PanelPressStyle(cornerRadius: 7))
                .help(q.detailText.isEmpty
                      ? "\(q.channel.rawValue)（\(count) 个任务，点击\(isSelected ? "显示全部" : "仅看此通道任务")）"
                      : "\(q.channel.rawValue)（\(count) 个任务）：\(q.detailText)")
            }
        }
    }

    @ViewBuilder
    private var bannerApprovalBar: some View {
        let entries = model.pendingApprovals
        if !entries.isEmpty {
            let currentIndex = selectedApprovalID.flatMap { id in entries.firstIndex(where: { $0.request.id == id }) } ?? 0
            let current = entries[currentIndex]
            let request = current.request
            let item = current.task

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Label("申请执行：\(request.tool)", systemImage: "lock.shield.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.yellow)
                            .lineLimit(1)
                        Text(item.tabLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.white.opacity(0.10)))
                            .lineLimit(1)
                        Text(verbatim: request.cwd)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.62))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if entries.count > 1 {
                            HStack(spacing: 4) {
                                Button {
                                    let prev = (currentIndex - 1 + entries.count) % entries.count
                                    selectedApprovalID = entries[prev].request.id
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .frame(width: 20, height: 20)
                                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(PanelPressStyle(cornerRadius: 5))
                                .accessibilityLabel("上一条待审批")

                                Text("\(currentIndex + 1)/\(entries.count)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(.yellow.opacity(0.95))

                                Button {
                                    let next = (currentIndex + 1) % entries.count
                                    selectedApprovalID = entries[next].request.id
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .frame(width: 20, height: 20)
                                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(PanelPressStyle(cornerRadius: 5))
                                .accessibilityLabel("下一条待审批")
                            }
                        }
                    }

                    ScrollView(.vertical, showsIndicators: true) {
                        Text(verbatim: request.details)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(.white.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .textSelection(.enabled)
                    }
                    .frame(height: 68)
                    .background(Color.black.opacity(0.30), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if let summary = request.allowSimilarSummary, !summary.isEmpty {
                        Text(verbatim: "同类规则：\(summary)")
                            .font(.system(size: 9.5))
                            .foregroundColor(.white.opacity(0.70))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                let isSubmitting = submittingApprovals.contains(request.id)
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        if !request.terminalOnly {
                            bannerApprovalButton("仅允许本次", role: .primary) {
                                respond(.allow, to: request, item: item)
                            }
                            .disabled(isSubmitting)
                        }
                        if request.canAllowSimilar {
                            bannerApprovalButton(
                                request.canAllowDirectory ? "本轮仅此文件" : (request.session.client == .pi ? "本任务允许同类" : "同类全部允许"),
                                role: .secondary
                            ) {
                                respond(.allowSimilar, to: request, item: item)
                            }
                            .disabled(isSubmitting)
                        }
                    }
                    if request.canAllowDirectory {
                        bannerApprovalButton("本轮允许目录编辑", role: .secondary) {
                            respond(.allowDirectory, to: request, item: item)
                        }
                        .disabled(isSubmitting)
                        .help(directoryHint(request))
                        .accessibilityHint(Text(directoryHint(request)))
                    }
                    HStack(spacing: 6) {
                        bannerApprovalButton("拒绝", role: .destructive) {
                            respond(.deny, to: request, item: item)
                        }
                        .disabled(isSubmitting)
                        if terminalDestination(for: item) != nil {
                            bannerApprovalButton("去终端处理", role: .secondary) {
                                respond(.terminal, to: request, item: item)
                            }
                            .disabled(isSubmitting || jumpingTaskID != nil)
                        }
                    }
                }
                .opacity(isSubmitting ? 0.6 : 1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.28, green: 0.20, blue: 0.05), Color(red: 0.18, green: 0.13, blue: 0.04)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
    }

    private enum BannerButtonRole {
        case primary, secondary, destructive
    }

    private func bannerApprovalButton(_ title: String, role: BannerButtonRole, action: @escaping () -> Void) -> some View {
        let bg: Color
        let fg: Color
        let border: Color
        switch role {
        case .primary:
            bg = Color(red: 0.18, green: 0.72, blue: 0.42)
            fg = .black
            border = Color(red: 0.34, green: 0.90, blue: 0.56).opacity(0.9)
        case .secondary:
            bg = Color.white.opacity(0.12)
            fg = .white.opacity(0.94)
            border = Color.white.opacity(0.22)
        case .destructive:
            bg = Color(red: 0.72, green: 0.20, blue: 0.20).opacity(0.85)
            fg = .white
            border = Color(red: 0.96, green: 0.42, blue: 0.42).opacity(0.75)
        }
        return Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(fg)
                .padding(.horizontal, 10)
                .frame(minHeight: 26)
                .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(border, lineWidth: 0.8)
                        .allowsHitTesting(false)
                )
        }
        .buttonStyle(PanelPressStyle(cornerRadius: 6))
    }

    private func approvalDetails(_ request: PendingApproval, item: AgentTaskItem) -> some View {
        VStack(alignment: .leading, spacing: scaled(5)) {
            Divider()
            HStack(spacing: 6) {
                Label("申请执行：\(request.tool)", systemImage: "lock.shield")
                    .font(.system(size: scaled(11), weight: .semibold))
                    .foregroundColor(.yellow)
                Spacer(minLength: 4)
                Text("等待审批")
                    .font(.system(size: scaled(10), weight: .bold))
                    .foregroundColor(.yellow.opacity(0.88))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.black.opacity(0.28)))
            }
            Text(verbatim: "目录：\(request.cwd)")
                .font(.system(size: scaled(10)))
                .foregroundColor(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(verbatim: request.details)
                    .font(.system(size: scaled(10), design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(height: scaled(92))
            .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 5))
            if let summary = request.allowSimilarSummary, !summary.isEmpty {
                Text(verbatim: "同类规则：\(summary)")
                    .font(.system(size: scaled(10)))
                    .foregroundColor(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack { approvalButtons(request, item: item) }
                VStack(alignment: .leading) { approvalButtons(request, item: item) }
            }
            .font(.system(size: scaled(10), weight: .medium))
        }
    }

    private func directoryHint(_ request: PendingApproval) -> String {
        "仅本轮编辑以下目录直属已有普通源码，不含新建、覆盖、删除或执行：\n" +
            (request.piEditDirectories ?? []).joined(separator: "\n")
    }

    @ViewBuilder
    private func approvalButtons(_ request: PendingApproval, item: AgentTaskItem) -> some View {
        let isSubmitting = submittingApprovals.contains(request.id)
        if !request.terminalOnly {
            approvalButton("仅允许本次") { respond(.allow, to: request, item: item) }
                .disabled(isSubmitting)
        }
        if request.canAllowSimilar {
            approvalButton(request.canAllowDirectory ? "本轮仅此文件" : (request.session.client == .pi ? "本任务允许同文件同操作" : "同类全部允许")) {
                respond(.allowSimilar, to: request, item: item)
            }.disabled(isSubmitting)
        }
        if request.canAllowDirectory {
            approvalButton("本轮允许目录编辑") { respond(.allowDirectory, to: request, item: item) }
                .disabled(isSubmitting)
                .help(directoryHint(request))
                .accessibilityHint(Text(directoryHint(request)))
        }
        approvalButton("拒绝") { respond(.deny, to: request, item: item) }
            .disabled(isSubmitting)
        if terminalDestination(for: item) != nil {
            approvalButton("去终端处理") { respond(.terminal, to: request, item: item) }
                .disabled(isSubmitting || jumpingTaskID != nil)
        }
    }

    private func approvalButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 8)
                .frame(minHeight: scaled(22))
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(PanelPressStyle())
    }

    private func respond(_ choice: ApprovalChoice, to request: PendingApproval, item: AgentTaskItem) {
        guard !submittingApprovals.contains(request.id) else { return }
        if choice == .terminal {
            guard jumpingTaskID == nil, terminalDestination(for: item) != nil else { return }
        }
        guard model.snapshot.tasks.contains(where: {
            $0.id == item.id && $0.approvalSession == request.session && $0.approvals.contains(request)
        }) else { return }
        submittingApprovals.insert(request.id)
        Task { @MainActor in
            defer { submittingApprovals.remove(request.id) }
            let sent = await Task.detached(priority: .userInitiated) {
                PermissionBridge.live.submit(choice, for: request)
            }.value
            finishApproval(sent, choice: choice, request: request, item: item)
        }
    }

    private func finishApproval(_ sent: Bool, choice: ApprovalChoice, request: PendingApproval, item: AgentTaskItem) {
        guard let index = model.snapshot.tasks.firstIndex(where: {
            $0.id == item.id && $0.approvalSession == request.session
        }) else { model.refresh(); return }
        if sent {
            switch choice {
            case .allow: showNotice("已发送「仅允许本次」的决定。")
            case .allowSimilar: showNotice(request.session.client == .pi ? "本任务已允许该文件的同一操作。" : "已发送「同类全部允许」的决定。")
            case .allowDirectory: showNotice("已提交本轮目录编辑授权；换轮后失效。")
            case .deny: showNotice("已发送「拒绝」的决定。")
            case .terminal: showNotice("已交回终端，请在终端完成授权。")
            }
        } else {
            showNotice("审批已变化或无法核实会话，未提交。", autoDismiss: false)
            model.refresh()
            return
        }

        // Remove the handled request immediately, even if a periodic refresh is in flight.
        let snapshot = model.snapshot
        var tasks = snapshot.tasks
        tasks[index].approvals.removeAll { $0.id == request.id }
        let resume = sent && choice != .terminal && tasks[index].approvals.isEmpty
        // OpenCode publishes its actual state after reply, including any remaining questions.
        if resume, request.session.client != .opencode {
            tasks[index].state = .running
        }
        model.snapshot = DashboardSnapshot(quotas: snapshot.quotas, tasks: tasks, updatedAt: snapshot.updatedAt)
        // Codex's title hook also sees requests handed back to the terminal. Only it can resume the light.
        if resume, request.session.client == .claude, item.terminalApp == .iterm2, let target = item.terminalTargetId {
            DataCollector.markITermWorking(uniqueId: target)
        }
        if choice == .terminal { jumpToTerminal(item) }
        model.refresh()
    }

    // MARK: - Docked Edge Strip (100% on-screen 26x138)

    private var dockedStrip: some View {
        dockHandle(chevron: model.dockEdge == .left ? "chevron.right" : "chevron.left")
            .frame(width: ObserverLayout.peekWidth, height: ObserverLayout.dockHeight)
            .contentShape(Rectangle())
    }

    private func dockHandle(chevron: String) -> some View {
        let refresh = model.manualRefresh
        let icon = refresh == .running ? "arrow.clockwise" : (refresh == .complete ? "checkmark" : chevron)
        let hint = refresh == .running ? "正在刷新… " : (refresh == .complete ? "已刷新。" : "")
        return VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.88))
            dockCountDot(color: Color(red: 0.22, green: 0.86, blue: 0.48), count: runningCount)
            dockCountDot(color: Color(red: 0.98, green: 0.78, blue: 0.20), count: waitingCount)
            dockCountDot(color: Color.gray.opacity(0.75), count: doneCount)
            if failedCount > 0 { dockCountDot(color: .red, count: failedCount) }
        }
        .frame(width: ObserverLayout.peekWidth, height: ObserverLayout.dockHeight)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.22, green: 0.24, blue: 0.30), Color(red: 0.12, green: 0.13, blue: 0.17)], startPoint: .leading, endPoint: .trailing))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.white.opacity(model.isDockPressed ? 0.23 : 0))
                .allowsHitTesting(false)
        }
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.cyan.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
        .help("\(hint)点击展开 AgentTaskObserver（运行 \(runningCount) / 等待 \(waitingCount) / 完成 \(doneCount) / 失败 \(failedCount)）")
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

struct SessionHistoryBrowser: View {
    var initial: DataCollector.HistoryEntry? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [DataCollector.HistoryEntry] = []
    @State private var selected: DataCollector.HistoryEntry?
    @State private var query = ""
    @State private var client = ""
    @State private var days = 0
    @State private var loading = false
    @State private var page: DataCollector.SessionHistoryPage?
    @State private var request = UUID()

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if selected != nil {
                    Button("返回") { if initial != nil { dismiss(); return }; selected = nil; request = UUID(); page = nil; loading = false }
                }
                Text(selected?.title ?? "全部历史会话").font(.headline).lineLimit(1)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("刷新") { reload() }.disabled(loading)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let selected {
                Text("\(selected.kind) · \(selected.project) · 仅查看历史")
                    .foregroundStyle(.secondary).lineLimit(1)
                ScrollViewReader { reader in
                    ScrollView {
                        if page?.hasMore == true {
                            Button("加载更早消息") { reload(earlier: true) }.disabled(loading)
                        }
                        if let messages = page?.messages {
                            if messages.isEmpty { Text("暂无可读消息").foregroundStyle(.secondary) }
                            ForEach(messages.indices, id: \.self) { i in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(messages[i].role == "user" ? "我" : selected.kind)
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: messages[i].text).textSelection(.enabled)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                Divider()
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }.onChange(of: page == nil) { wasEmpty, empty in
                        if wasEmpty && !empty { reader.scrollTo("end", anchor: .bottom) }
                    }
                }
            } else {
                filters
                results
            }
        }
        .padding(16).frame(width: 580, height: 480)
        .onAppear { selected = initial; reload(item: initial) }
    }

    private var filters: some View {
        HStack {
            TextField("搜索项目、标题或会话 ID", text: $query)
            Picker("客户端", selection: $client) {
                Text("全部客户端").tag("")
                Text("Codex").tag("codex")
                Text("Claude").tag("claude")
                Text("Pi").tag("pi")
                Text("OpenCode").tag("opencode")
            }.labelsHidden().fixedSize()
            Picker("更新时间", selection: $days) {
                Text("全部时间").tag(0)
                Text("近 24 小时").tag(1)
                Text("近 7 天").tag(7)
                Text("近 30 天").tag(30)
                Text("近 90 天").tag(90)
            }.labelsHidden().fixedSize()
        }
    }

    private var results: some View {
        let since = days == 0 ? Int64(0) : Int64((Date().timeIntervalSince1970 - Double(days * 86400)) * 1000)
        let items = entries.filter { $0.matches(kind: client, query: query.trimmingCharacters(in: .whitespaces), since: since) }
        return List(items) { item in
            Button {
                selected = item
                reload(item: item)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.title).lineLimit(1)
                    HStack {
                        Text("\(item.kind) · \(item.project) · \(item.sessionId.prefix(8))").lineLimit(1)
                        if item.archived { Text("已归档") }
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(item.updated) / 1000), style: .date)
                        Text(Date(timeIntervalSince1970: Double(item.updated) / 1000), style: .time)
                    }.font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.overlay {
            if items.isEmpty && !loading { Text("暂无匹配会话，请刷新或调整筛选条件").foregroundStyle(.secondary) }
        }
    }

    private func reload(item: DataCollector.HistoryEntry? = nil, earlier: Bool = false) {
        let token = UUID()
        request = token
        loading = true
        if let item = item ?? selected {
            let before = earlier ? (page?.nextBefore ?? 0) : 0
            DataCollector.loadSessionHistory(agentKind: item.kind, sessionId: item.sessionId, before: before) { result in
                Task { @MainActor in
                    guard request == token, selected?.id == item.id else { return }
                    let previous = earlier ? (page?.messages ?? []) : []
                    page = .init(messages: result.messages + previous, nextBefore: result.nextBefore, hasMore: result.hasMore)
                    loading = false
                }
            }
        } else {
            DataCollector.loadHistoryIndex { result in
                Task { @MainActor in
                    guard request == token else { return }
                    entries = result
                    loading = false
                }
            }
        }
    }
}


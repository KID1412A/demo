import AppKit
import SwiftUI

// Only the bridge can create an approval. A text match is a navigation hint, never a grant.
enum AttentionKind: String, CaseIterable {
    case approval = "待审批", blocked = "已阻塞", failure = "执行失败", answer = "待回复", confirm = "待确认", verify = "待验收"
    var color: Color {
        switch self {
        case .approval, .confirm: return .orange
        case .blocked, .failure: return .red
        case .answer: return .blue
        case .verify: return .purple
        }
    }
    static func classify(_ item: AgentTaskItem, reply: String?) -> Self? {
        if !item.approvals.isEmpty { return .approval }
        guard item.terminalTargetId != nil || item.approvalSession != nil || item.orphanPid != nil else { return nil }
        if item.state == .failed { return .failure }
        if item.state == .running { return nil }
        let text = String((reply ?? "").suffix(350)).trimmingCharacters(in: .whitespacesAndNewlines)
        if ["无法继续", "当前阻塞", "已阻塞", "因权限不足", "卡在"].contains(where: text.contains) { return .blocked }
        if ["请补充", "请提供", "需要你提供", "请告诉我"].contains(where: text.contains) { return .answer }
        if ["等待验收", "请验收", "请你验收", "待验收", "待验证"].contains(where: text.contains) { return .verify }
        if item.state == .waiting || ["需要你做：", "请确认", "等待确认", "请你确认", "确认后我"].contains(where: text.contains) { return .confirm }
        if text.hasSuffix("？") || text.hasSuffix("?") { return .answer }
        return nil
    }
}

@MainActor
final class TaskCenter: NSObject, ObservableObject, NSWindowDelegate {
    enum Tab: String, CaseIterable { case inbox = "需要我处理", workspace = "工作空间" }
    @Published var tab = Tab.inbox
    @Published var selected: String?
    @Published var kind: AttentionKind?
    @Published private(set) var scan = WorkspaceScan()
    @Published private(set) var replies = [String: String]()
    @Published private(set) var scanning = false
    private(set) var window: NSWindow?
    private var scanJob: Task<Void,Never>?
    private var paths = Set<String>()
    private var scannedAt = Date.distantPast
    private var reads = [String: UUID]()
    private var observed = [String: AgentTaskItem]()

    func update(_ tasks: [AgentTaskItem], force: Bool = false) {
        let current = Set(tasks.compactMap(\.workingDirectory).filter { $0.hasPrefix("/") })
        if force || current != paths || (!scanning && Date().timeIntervalSince(scannedAt) >= 20) {
            paths = current
            scanJob?.cancel()
            scanning = true
            scanJob = Task { [weak self] in
                let work = Task.detached(priority: .utility) { WorkspaceScan.collect(current) }
                let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                guard let self, !Task.isCancelled else { return }
                self.scan = result
                self.scannedAt = Date()
                self.scanning = false
            }
        }
        var next = [String: AgentTaskItem]()
        for task in tasks where task.approvals.isEmpty && (task.state == .done || task.state == .waiting) {
            guard task.terminalTargetId != nil || task.approvalSession != nil || task.orphanPid != nil,
                  DataCollector.validHistoryKey(task.agentKind, task.sessionId) else { continue }
            next[task.id] = task
            if !force && observed[task.id] == task { continue }
            let ticket = UUID(), id = task.id
            reads[id] = ticket
            if observed[id] != task { replies.removeValue(forKey: id) }
            DataCollector.loadSessionHistory(agentKind: task.agentKind, sessionId: task.sessionId, limit: 1) { [weak self] page in
                let last = page.messages.last
                Task { @MainActor in
                    guard let self, self.reads[id] == ticket else { return }
                    self.reads.removeValue(forKey: id)
                    self.replies[id] = last?.role == "assistant" ? String((last?.text ?? "").suffix(1200)) : nil
                }
            }
        }
        for key in observed.keys where next[key] == nil {
            reads.removeValue(forKey: key)
            replies.removeValue(forKey: key)
        }
        observed = next
    }

    func attention(_ task: AgentTaskItem) -> AttentionKind? {
        AttentionKind.classify(task, reply: replies[task.id])
    }

    func show(_ tab: Tab, task: String? = nil, model: ObserverModel,
              approval: @escaping (PendingApproval, AgentTaskItem) -> AnyView,
              jump: @escaping (AgentTaskItem) -> Void) {
        self.tab = tab
        kind = nil
        selected = task
        update(model.snapshot.tasks, force: true)
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 680),
                               styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            win.title = "任务中心"
            win.isReleasedWhenClosed = false
            win.collectionBehavior = [.fullScreenNone]
            win.delegate = self
            let host = NSHostingView(rootView: TaskCenterView(model: model, center: self, approval: approval, jump: jump))
            host.sizingOptions = []
            win.contentView = host
            win.contentMinSize = NSSize(width: 790, height: 460)
            win.center()
            win.setFrameAutosaveName("AgentTaskObserver.TaskCenter")
            window = win
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ note: Notification) {
        window?.contentView = nil
        window = nil
    }
}

private struct TaskCenterView: View {
    @ObservedObject var model: ObserverModel
    @ObservedObject var center: TaskCenter
    let approval: (PendingApproval, AgentTaskItem) -> AnyView
    let jump: (AgentTaskItem) -> Void
    private var tasks: [AgentTaskItem] { model.snapshot.tasks }
    private var inbox: [AgentTaskItem] {
        AttentionKind.allCases.flatMap { kind in tasks.filter { center.attention($0) == kind } }
    }
    private var items: [AgentTaskItem] {
        if center.tab == .workspace { return tasks.filter { $0.workingDirectory != nil || $0.terminalTargetId != nil || $0.approvalSession != nil } }
        return inbox.filter { center.kind == nil || center.attention($0) == center.kind }
    }
    var body: some View {
        let results = items
        let chosen = results.first { $0.id == center.selected } ?? results.first
        VStack(spacing: 0) {
            HStack {
                Picker("视图", selection: $center.tab) {
                    Text("需要我处理 · \(inbox.count)").tag(TaskCenter.Tab.inbox)
                    Text("工作空间").tag(TaskCenter.Tab.workspace)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                if center.tab == .inbox {
                    Picker("类型", selection: $center.kind) {
                        Text("全部类型").tag(AttentionKind?.none)
                        ForEach(AttentionKind.allCases, id: \.self) { kind in
                            Text("\(kind.rawValue) · \(inbox.filter { center.attention($0) == kind }.count)").tag(Optional(kind))
                        }
                    }.frame(width: 155)
                }
                Spacer()
                if center.scanning { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise") {
                    center.update(tasks, force: true)
                    model.refresh()
                }
            }.padding(12)
            Divider()
            HSplitView {
                List(results, selection: Binding(get: { chosen?.id }, set: { center.selected = $0 })) { task in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(task.agentKind).font(.caption.weight(.semibold))
                            Spacer()
                            if let state = center.attention(task) {
                                Text(state.rawValue).foregroundStyle(state.color).font(.callout)
                            }
                        }
                        Text(verbatim: task.title).font(.headline).lineLimit(2)
                        if let repo = center.scan.workspace(task.workingDirectory) {
                            Label("\(repo.name) · \(repo.branch)", systemImage: "arrow.triangle.branch").lineLimit(1)
                            if let risk = center.scan.risk(repo.root, tasks: tasks) {
                                Label(risk, systemImage: "exclamationmark.triangle").foregroundStyle(repo.hasConflict ? Color.red : .orange)
                            }
                        } else { Text(task.tabLabel).lineLimit(1) }
                    }.font(.caption).padding(.vertical, 5).tag(task.id)
                }.listStyle(.sidebar).frame(minWidth: 205, idealWidth: 265, maxWidth: 380)
                if let task = chosen {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(verbatim: task.title).font(.title3.bold()).lineLimit(2)
                            Spacer()
                            if task.terminalTargetId != nil {
                                Button("跳转终端", systemImage: "terminal") {
                                    if let live = tasks.first(where: { $0.id == task.id && $0.sessionId == task.sessionId && $0.terminalTargetId == task.terminalTargetId }) { jump(live) }
                                }.fixedSize()
                            }
                        }
                        Text("\(task.tabLabel) · \(task.sessionId.prefix(12))").foregroundStyle(.secondary).lineLimit(1)
                        Divider()
                        if center.tab == .workspace {
                            WorkspaceDetail(task: task, scan: center.scan, peers: tasks, scanning: center.scanning)
                        } else { attentionDetail(task) }
                    }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).id(task.id)
                } else {
                    Text(center.tab == .inbox ? "当前没有匹配的待处理会话" : "暂无已连接的工作空间")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func attentionDetail(_ task: AgentTaskItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let state = center.attention(task) {
                    Text(state.rawValue).foregroundStyle(state.color).font(.headline)
                }
                if !task.approvals.isEmpty {
                    ForEach(task.approvals) { request in
                        VStack(alignment: .leading) {
                            Text(request.createdAt, style: .relative).foregroundStyle(.secondary)
                            approval(request, task).padding(10).background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                } else {
                    if let reply = center.replies[task.id], !reply.isEmpty {
                        Text("最近回复 · 分类仅供参考，不是权限请求").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: reply).textSelection(.enabled)
                    } else { Text(verbatim: task.detail).textSelection(.enabled) }
                    if task.terminalApp == .iterm2, let target = task.terminalTargetId {
                        CenterReply(model: model, item: task, target: target)
                    }
                }
                if task.workingDirectory != nil {
                    Button("查看工作目录变更", systemImage: "doc.text.magnifyingglass") {
                        center.selected = task.id
                        center.tab = .workspace
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct CenterReply: View {
    @ObservedObject var model: ObserverModel
    let item: AgentTaskItem
    let target: String
    @State private var text = ""
    @State private var sending = false
    @State private var notice = ""
    var body: some View {
        VStack(alignment: .leading) {
            TextField("回复这个会话", text: $text, axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
            HStack {
                Text(notice).foregroundStyle(.secondary)
                Spacer()
                Button("发送回复") {
                    guard !sending, model.snapshot.tasks.contains(where: {
                        $0.id == item.id && $0.sessionId == item.sessionId && $0.terminalTargetId == target && $0.approvals.isEmpty
                    }) else { notice = "会话已变化，未发送"; return }
                    sending = true
                    DataCollector.sendToITermSession(uniqueId: target, taskID: item.id, text: text) { result in
                        Task { @MainActor in
                            sending = false
                            switch result {
                            case .sent: text = ""; notice = "已发送"; model.refresh()
                            case .failed(let message): notice = message
                            }
                        }
                    }
                }.disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

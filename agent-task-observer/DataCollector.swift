import AppKit
import SQLite3
import Foundation

enum AgentChannel: String, Codable {
    case friday = "Friday"
    case catpaw = "CatPaw"
    case codex  = "Codex"
    case pi = "Pi" // Provider not reported or not one of the three quota channels.
}

enum TerminalApp: String, CaseIterable, Identifiable {
    case iterm2  = "iTerm2"
    case ghostty = "Ghostty"

    var id: String { rawValue }
}

enum TaskRunState: String {
    case running = "运行中"
    case waiting = "等待确认"
    case done    = "已完成"
    case failed  = "执行失败"
}

struct QuotaInfo: Identifiable, Equatable {
    let id: String
    let channel: AgentChannel
    let statusText: String
    let detailText: String
}

struct OpenCodeSource: Equatable {
    let pid: pid_t
    let backgroundPrefix: String
    let statusDetail: String?

    func detail(for state: TaskRunState) -> String {
        if state == .waiting { return backgroundPrefix + "等待确认 / 回答" }
        if let statusDetail, !statusDetail.isEmpty { return backgroundPrefix + statusDetail }
        return backgroundPrefix + (state == .running ? "OpenCode 执行中" : "空闲待命")
    }
}

struct AgentTaskItem: Identifiable, Equatable {
    let id: String
    let sessionId: String
    let channel: AgentChannel
    let modelName: String
    let reasoningEffort: String
    let tabLabel: String
    let title: String
    var detail: String
    var state: TaskRunState
    var openCode: OpenCodeSource? = nil
    let terminalApp: TerminalApp?
    let terminalTargetId: String?
    let orphanPid: Int32?
    var approvalSession: ApprovalSession?
    var agentKind: String = ""

    var displayedState: TaskRunState { approvals.isEmpty ? state : .waiting }
    var approvals: [PendingApproval] = []
}

struct DashboardSnapshot {
    let quotas: [QuotaInfo]
    let tasks: [AgentTaskItem]
    let updatedAt: Date
}

enum DataCollector {
    private static let collectionLock = NSLock()
    private static var previousTasks: [AgentTaskItem] = []

    private static var previousQuotas: [QuotaInfo] = []
    private static var fileCache: [URL: (stamp: FileStamp, value: Any)] = [:]
    private static var usedFiles: Set<URL> = []

    private struct FileStamp: Equatable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
    }

    private static func cached<T>(_ file: URL, load: () -> T?) -> T? {
        usedFiles.insert(file)
        var sb = stat()
        guard stat(file.path, &sb) == 0 else { return nil }
        let stamp = FileStamp(inode: sb.st_ino, size: sb.st_size, seconds: sb.st_mtimespec.tv_sec, nanos: sb.st_mtimespec.tv_nsec)
        let old = fileCache[file]
        if old?.stamp == stamp, let value = old?.value as? T { return value }
        guard let value = load() else { return old?.value as? T }
        fileCache[file] = (stamp, value)
        return value
    }

    private static func json(_ url: URL) -> [String: Any]? {
        cached(url) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    static func collect(detailed: Bool = true) -> DashboardSnapshot {
        collectionLock.withLock {
            usedFiles.removeAll(keepingCapacity: true)
            if detailed || previousQuotas.isEmpty { previousQuotas = loadQuotas() }
            if let processes = ProcessTable.capture() {
                previousTasks = loadTasks(processes: processes, detailed: detailed)
            } else {
                previousTasks = previousTasks.filter { $0.orphanPid == nil }.map(displayOnly)
            }
            fileCache = fileCache.filter { usedFiles.contains($0.key) }
            return DashboardSnapshot(quotas: previousQuotas, tasks: previousTasks, updatedAt: Date())
        }
    }

    // Preserve visible information on a read failure without routing new approvals to stale sessions.
    private static func displayOnly(_ task: AgentTaskItem) -> AgentTaskItem {
        var item = task
        item.approvalSession = nil
        return item
    }

    // MARK: - 1. Three-Platform Quotas (reuse OneAboveAllAI cache)

    private static func loadQuotas() -> [QuotaInfo] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent("Library/Caches/com.litengfei.aiusagemonitor/last-snapshot.json")
        var map: [AgentChannel: QuotaInfo] = [:]

        if let root = json(path),
           let platforms = root["platforms"] as? [[String: Any]] {
            for p in platforms {
                guard let name = p["name"] as? String else { continue }
                let status = (p["quota_status"] as? String) ?? "未知"
                let detail = (p["quota_detail"] as? String) ?? ""
                let ch: AgentChannel?
                switch name.lowercased() {
                case "friday": ch = .friday
                case "catpaw": ch = .catpaw
                case "codex":  ch = .codex
                default:       ch = nil
                }
                if let ch {
                    let shortStatus = status
                        .replacingOccurrences(of: "已登录 · 本周期", with: "")
                        .replacingOccurrences(of: "已登录 · ", with: "")
                    map[ch] = QuotaInfo(id: ch.rawValue, channel: ch, statusText: shortStatus, detailText: detail)
                }
            }
        }
        return [AgentChannel.friday, .catpaw, .codex].map { ch in
            map[ch] ?? QuotaInfo(id: ch.rawValue, channel: ch, statusText: "", detailText: "")
        }
    }

    // MARK: - 2. Active Terminal & Background Daemon Agent Tasks

    private struct ITermTab {
        let winIdx: Int
        let tabIdx: Int
        let uniqueId: String
        let tty: String
        let name: String
        var status: ITermSessionStatus?
        var hasStatusResponse = false
    }

    struct GhosttyTab {
        let winIdx: Int
        let tabIdx: Int
        let terminalId: String
        let name: String
        let workingDirectory: String
    }

    struct GhosttyTTYAgent {
        let pid: pid_t
        let tty: String
        let agentKind: String
        let sessionId: String
        let baseTitle: String
        let cwd: String
        let runState: TaskRunState?
    }

    struct GhosttyMatcher {
        private var bindings: [pid_t: (tty: String, terminalID: String)] = [:]

        mutating func match(_ agents: [GhosttyTTYAgent], to tabs: [GhosttyTab]) -> [pid_t: GhosttyTab] {
            let byID = Dictionary(grouping: tabs, by: \.terminalId)
            var available = tabs.filter { !$0.terminalId.isEmpty && byID[$0.terminalId]?.count == 1 }
            var matches: [pid_t: GhosttyTab] = [:]

            // Once established, the process/TTY and terminal ID survive renames and tab reordering.
            for agent in agents {
                guard let old = bindings[agent.pid], old.tty == agent.tty,
                      let i = available.firstIndex(where: { $0.terminalId == old.terminalID }) else { continue }
                matches[agent.pid] = available.remove(at: i)
            }

            func titleMatches(_ agent: GhosttyTTYAgent, _ tab: GhosttyTab) -> Bool {
                guard !agent.baseTitle.isEmpty else { return false }
                let name = tab.name.trimmingCharacters(in: .whitespaces)
                if name == agent.baseTitle { return true }
                guard inferStateFromTitle(name) != nil, let space = name.firstIndex(of: " ") else { return false }
                return name[name.index(after: space)...] == agent.baseTitle
            }

            // Check both directions before consuming a candidate. A status icon alone is not an identity.
            for requireTitle in [true, false] {
                let remaining = agents.filter { matches[$0.pid] == nil }
                func agrees(_ agent: GhosttyTTYAgent, _ tab: GhosttyTab) -> Bool {
                    !agent.cwd.isEmpty && agent.cwd == tab.workingDirectory && (!requireTitle || titleMatches(agent, tab))
                }
                for agent in remaining {
                    let candidates = available.filter { agrees(agent, $0) }
                    guard candidates.count == 1, let tab = candidates.first,
                          remaining.filter({ agrees($0, tab) }).count == 1 else { continue }
                    if !requireTitle && !agent.baseTitle.isEmpty && inferStateFromTitle(tab.name) != nil { continue }
                    matches[agent.pid] = tab
                    available.removeAll { $0.terminalId == tab.terminalId }
                }
            }
            bindings.removeAll(keepingCapacity: true)
            for agent in agents {
                if let tab = matches[agent.pid] { bindings[agent.pid] = (agent.tty, tab.terminalId) }
            }
            return matches
        }
    }

    private static var ghosttyMatcher = GhosttyMatcher()

    private struct RouteInfo {
        let channel: AgentChannel
        let model: String
        let effort: String
    }

    private struct ITermSessionStatus {
        let state: TaskRunState?
        let detail: String?
        let backgroundTasks: Int
        let isError: Bool
    }

    private static var it2BinaryPath: String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/iterm2/it2").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    private static func loadTasks(processes: ProcessTable, detailed: Bool) -> [AgentTaskItem] {
        let tmpDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp")
        let home = FileManager.default.homeDirectoryForCurrentUser

        let itermResult = fetchITermTabs()
        let itermTabs = itermResult ?? []
        let ghosttyPids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.mitchellh.ghostty").map(\.processIdentifier))
        let ghosttyResult = ghosttyPids.isEmpty ? [] : fetchGhosttyTabs()
        let ghosttyTabs = ghosttyResult ?? []
        let routes = loadSessionRoutes(home: home)
        let (defaultClaudeModel, topClaudeEffort, claudeModelEfforts) = loadClaudeDefaults(home: home)
        func fallbackClaudeEffort(model: String, channel: AgentChannel) -> String {
            let base = String(model.prefix(while: { $0 != "[" })).trimmingCharacters(in: .whitespaces)
            if !base.contains("/") {
                let prefix = channel == .codex ? "codex/" : (channel == .friday ? "friday/" : "")
                if !prefix.isEmpty, let e = claudeModelEfforts[prefix + base], !e.isEmpty { return e }
            }
            if let e = claudeModelEfforts[base], !e.isEmpty { return e }
            return topClaudeEffort
        }
        let (defaultCodexModel, defaultCodexEffort) = loadCodexDefaults(home: home)
        let claudeSessions = loadClaudeSessions(home: home)
        func jobForID(_ id: String) -> ClaudeJobMeta? {
            guard detailed, !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
            let file = home.appendingPathComponent(".claude/jobs").appendingPathComponent(id).appendingPathComponent("state.json")
            guard let d = json(file) else { return nil }
            return ClaudeJobMeta(name: (d["name"] as? String) ?? (d["intent"] as? String) ?? "",
                                 detail: (d["detail"] as? String) ?? (d["needs"] as? String))
        }

        func topicForSession(_ sid: String, path: @autoclosure () -> String?, isCodex: Bool) -> String? {
            guard detailed else { return previousTasks.first { $0.sessionId == sid }?.title }
            return resolveTaskTopic(sid: sid, path: path(), isCodex: isCodex, home: home)
        }
        var runtimes: [pid_t: AgentRuntime] = [:]
        for agent in processes.agents.values where agent.kind == "opencode" || agent.kind == "pi" {
            runtimes[agent.pid] = AgentRuntime.read(pid: agent.pid, home: home, pi: agent.kind == "pi")
        }
        let ghosttyAgents = ghosttyTabs.isEmpty ? [] : fetchGhosttyAgentTTYs(
            tmpDir: tmpDir, claudeSessions: claudeSessions, processes: processes, ghosttyPids: ghosttyPids, runtimes: runtimes
        )
        func owner(of tab: ITermTab) -> String {
            let shortTTY = tab.tty.replacingOccurrences(of: "/dev/", with: "")
            let sidCandidates = [
                tmpDir.appendingPathComponent("claude-title-owner-\(tab.uniqueId)"),
                shortTTY.isEmpty ? nil : tmpDir.appendingPathComponent("claude-title-tty-\(shortTTY)"),
            ].compactMap { url -> (sid: String, mtime: Date)? in
                guard let url,
                      let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return nil }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return (value, mtime)
            }
            return sidCandidates.max(by: { $0.mtime < $1.mtime })?.sid ?? ""
        }
        let activeTabs = itermTabs.compactMap { tab -> (ITermTab, String, pid_t, String)? in
            guard let (kind, pid) = processes.agent(on: tab.tty) else { return nil }
            return (tab, kind, pid, (kind == "opencode" || kind == "pi") ? (runtimes[pid]?.sessionID ?? "") : owner(of: tab))
        }
        let codexIDs = activeTabs.filter { $0.1 == "codex" }.map { $0.3 }
            + ghosttyAgents.filter { $0.agentKind == "codex" }.map { $0.sessionId }
        let codexThreads = codexIDs.isEmpty ? [:] : loadCodexThreads(home: home, ids: codexIDs)
        let openCodeIDs = activeTabs.filter { $0.1 == "opencode" }.map { $0.3 }
            + ghosttyAgents.filter { $0.agentKind == "opencode" }.map { $0.sessionId }
        let opencodeSessions = openCodeIDs.isEmpty ? [] : loadOpenCodeSessions(home: home, ids: openCodeIDs)
        let opencodeById = Dictionary(uniqueKeysWithValues: opencodeSessions.map { ($0.id, $0) })

        var items = previousTasks.filter { task in
            (task.terminalApp == .iterm2 && itermResult == nil) || (task.terminalApp == .ghostty && ghosttyResult == nil)
        }.map(displayOnly)
        var seenSessionIds = Set(items.map(\.sessionId))
        var attachedJobIds: Set<String> = []

        for s in claudeSessions where processes.parents[s.pid] != nil {
            if let pj = s.parkedJobId, !pj.isEmpty { attachedJobIds.insert(pj) }
        }

        func buildTerminalItem(
            itemId: String,
            terminalApp: TerminalApp,
            targetId: String,
            tabIdx: Int?,
            rawName: String,
            agentKind: String,
            agentPID: pid_t,
            sid: String,
            baseTitle: String,
            runState: TaskRunState,
            runtime: AgentRuntime? = nil,
            statusDetail: String? = nil,
            backgroundTasks: Int = 0
        ) -> AgentTaskItem {
            if !sid.isEmpty { seenSessionIds.insert(sid) }
            let displayTitle = !baseTitle.isEmpty ? baseTitle : cleanTabName(rawName)
            let destination = tabIdx == nil ? nil : targetId
            let label = tabIdx.map { "Tab \($0)" } ?? targetId
            let tabLabel = "\(label) · \(displayTitle)"
            let bgPrefix = backgroundTasks > 0 ? "[后台 \(backgroundTasks)] " : ""

            if agentKind == "pi" {
                let name = runtime?.title ?? ""
                let summary = runtime?.summary ?? ""
                let topic = !name.isEmpty ? name : (!summary.isEmpty ? summary : displayTitle)
                let detail = !name.isEmpty && !summary.isEmpty ? summary : (runtime?.cwd ?? statusDetail ?? "")
                return AgentTaskItem(
                    id: itemId, sessionId: sid.isEmpty ? targetId : sid,
                    channel: runtime?.piChannel ?? .pi, modelName: runtime?.model ?? "",
                    reasoningEffort: runtime?.effort ?? "", tabLabel: "Pi · \(tabLabel)",
                    title: topic, detail: detail.isEmpty ? "Pi · \(runState.rawValue)" : detail,
                    state: runState, terminalApp: terminalApp, terminalTargetId: destination, orphanPid: nil,
                    approvalSession: runtime?.sessionID == sid && !sid.isEmpty && destination != nil ? .pi(sid, pid: agentPID) : nil,
                    agentKind: "pi"
                )
            } else if agentKind == "codex" {
                let th = codexThreads[sid]
                let model = th?.model.isEmpty == false ? th!.model : defaultCodexModel
                let effort = th?.effort.isEmpty == false ? th!.effort : defaultCodexEffort
                let fallbackTopic = th?.title.isEmpty == false ? th!.title : displayTitle
                let topic = topicForSession(sid, path: th?.rolloutPath, isCodex: true) ?? fallbackTopic
                let baseDetail: String = {
                    if let d = statusDetail, !d.isEmpty { return d }
                    return runState == .waiting ? "等待审批授权" : (runState == .running ? "Codex 执行中" : "空闲待命")
                }()
                return AgentTaskItem(
                    id: itemId,
                    sessionId: sid.isEmpty ? targetId : sid,
                    channel: .codex,
                    modelName: model,
                    reasoningEffort: effort,
                    tabLabel: tabLabel,
                    title: topic,
                    detail: bgPrefix + baseDetail,
                    state: runState,
                    terminalApp: terminalApp,
                    terminalTargetId: destination,
                    orphanPid: nil,
                    approvalSession: sid.isEmpty ? nil : ApprovalSession(client: .codex, id: sid),
                    agentKind: "codex"
                )
            } else if agentKind == "opencode" {
                let oc = opencodeById[sid]
                let channel = oc?.channel ?? .friday
                let model = oc?.model.isEmpty == false ? oc!.model : "kimi-k3.1-pro"
                let effort = oc?.effort ?? ""
                let topic = (oc?.title.isEmpty == false ? oc!.title : nil) ?? displayTitle
                let source = OpenCodeSource(pid: agentPID, backgroundPrefix: bgPrefix, statusDetail: statusDetail)
                return AgentTaskItem(
                    id: itemId,
                    sessionId: sid.isEmpty ? targetId : sid,
                    channel: channel,
                    modelName: model,
                    reasoningEffort: effort,
                    tabLabel: tabLabel,
                    title: topic,
                    detail: source.detail(for: runState),
                    state: runState,
                    openCode: source,
                    terminalApp: terminalApp,
                    terminalTargetId: destination,
                    orphanPid: nil,
                    approvalSession: runtime?.sessionID == sid && !sid.isEmpty ? .openCode(sid, pid: agentPID) : nil,
                    agentKind: "opencode"
                )
            } else {
                let route = routes[sid]
                let channel = route?.channel ?? .catpaw
                let model = route?.model.isEmpty == false ? route!.model : defaultClaudeModel
                let effort = route?.effort.isEmpty == false ? route!.effort : fallbackClaudeEffort(model: model, channel: channel)
                let sess = claudeSessions.first(where: { $0.sessionId == sid })
                let job = jobForID(String(sid.prefix(8))) ?? sess?.jobId.flatMap(jobForID)
                let topic = topicForSession(sid, path: findClaudeTranscript(sid: sid, cwd: sess?.cwd, home: home), isCodex: false)
                    ?? job?.name ?? sess?.name ?? displayTitle
                let baseDetail: String = {
                    if let d = statusDetail, !d.isEmpty { return d }
                    if runState == .waiting { return "等待确认 / 授权" }
                    if let d = job?.detail, !d.isEmpty { return d }
                    return runState == .running ? "Claude 执行中" : "空闲待命"
                }()
                return AgentTaskItem(
                    id: itemId,
                    sessionId: sid.isEmpty ? targetId : sid,
                    channel: channel,
                    modelName: model,
                    reasoningEffort: effort,
                    tabLabel: tabLabel,
                    title: topic,
                    detail: bgPrefix + baseDetail,
                    state: runState,
                    terminalApp: terminalApp,
                    terminalTargetId: destination,
                    orphanPid: nil,
                    approvalSession: sid.isEmpty ? nil : ApprovalSession(client: .claude, id: sid),
                    agentKind: "claude"
                )
            }
        }

        // A. iTerm2 tabs hosting live claude / codex agents
        let it2Path = it2BinaryPath
        let fallbackDeadline = DispatchTime.now() + 1
        for (tab, agentKind, agentPid, owner) in activeTabs {
            var sid = owner
            if sid.isEmpty {
                if agentKind == "claude" {
                    if let front = claudeSessions.first(where: { $0.pid == agentPid }) {
                        if let pj = front.parkedJobId, !pj.isEmpty,
                           let bg = claudeSessions.first(where: { $0.kind == "bg" && $0.jobId == pj && processes.parents[$0.pid] != nil }),
                           findClaudeTranscript(sid: bg.sessionId, cwd: bg.cwd, home: home) != nil {
                            sid = bg.sessionId
                        } else {
                            sid = front.sessionId
                        }
                    }
                } else if agentKind == "codex" {
                    let cleaned = cleanTabName(tab.name)
                    if !cleaned.isEmpty,
                       let matched = codexThreads.first(where: { !seenSessionIds.contains($0.key) && $0.value.title == cleaned }) {
                        sid = matched.key
                    }
                } else if agentKind == "opencode", runtimes[agentPid] == nil {
                    let cwd = processCwd(pid: agentPid) ?? ""
                    if !cwd.isEmpty {
                        let matched = opencodeSessions.first(where: { !seenSessionIds.contains($0.id) && $0.directory == cwd })
                            ?? opencodeSessions.first(where: { $0.directory == cwd })
                        if let matched { sid = matched.id }
                    }
                }
            }
            let (rtState, baseTitle) = readTitleRuntime(sid: agentKind == "pi" ? "" : sid, tmpDir: tmpDir)
            let useITermNative: Bool = {
                if sid.isEmpty { return true }
                let nsPath = tmpDir.appendingPathComponent("claude-title-\(sid)/native_status").path
                return FileManager.default.fileExists(atPath: nsPath)
            }()
            var it2Status: ITermSessionStatus?
            if useITermNative || rtState == nil || agentKind == "opencode" {
                it2Status = tab.status
                if !tab.hasStatusResponse, agentKind != "opencode", runtimes[agentPid] == nil, let it2Path, DispatchTime.now() < fallbackDeadline {
                    it2Status = fetchITermSessionStatus(it2Path: it2Path, uniqueId: tab.uniqueId)
                }
            }
            let runtime = runtimes[agentPid]
            let ocState = agentKind == "opencode" ? opencodeById[sid].map { $0.isBusy ? TaskRunState.running : .done } : nil
            let lastState = previousTasks.first { $0.terminalTargetId == tab.uniqueId && $0.sessionId == sid }?.state
            let native = agentKind == "pi" && it2Status?.isError == true ? TaskRunState.failed : it2Status?.state
            let finalState = runtime?.taskState ?? ocState ?? native ?? rtState ?? (tab.hasStatusResponse ? nil : lastState) ?? .done
            items.append(buildTerminalItem(
                itemId: "iterm-\(tab.uniqueId)",
                terminalApp: .iterm2,
                targetId: tab.uniqueId,
                tabIdx: tab.tabIdx,
                rawName: tab.name,
                agentKind: agentKind,
                agentPID: agentPid,
                sid: sid,
                baseTitle: baseTitle,
                runState: finalState,
                runtime: runtime,
                statusDetail: it2Status?.detail,
                backgroundTasks: it2Status?.backgroundTasks ?? 0
            ))
        }

        // B. Keep unmatched tasks visible by TTY, without a guessed jump or approval destination.
        if let ghosttyResult {
            let matches = ghosttyMatcher.match(ghosttyAgents, to: ghosttyResult)
            for agent in ghosttyAgents {
                let tab = matches[agent.pid]
                let target = tab?.terminalId ?? agent.tty
                let state = agent.runState ?? tab.flatMap { inferStateFromTitle($0.name) } ?? .done
                let item = buildTerminalItem(
                    itemId: "ghostty-\(target)",
                    terminalApp: .ghostty,
                    targetId: target,
                    tabIdx: tab?.tabIdx,
                    rawName: tab?.name ?? agent.tty,
                    agentKind: agent.agentKind,
                    agentPID: agent.pid,
                    sid: agent.sessionId,
                    baseTitle: agent.baseTitle,
                    runState: state,
                    runtime: runtimes[agent.pid]
                )
                items.append(item)
            }
        }

        // C. Background Claude daemon sessions without a live frontend terminal (including orphaned bg tasks)
        // 父进程还活着说明有上级会话管着，结束后会被它重新拉起，不算孤儿，不显示
        for s in claudeSessions where s.kind == "bg" {
            guard processes.parents[s.pid] == 1 else { continue }
            if seenSessionIds.contains(s.sessionId) { continue }
            if let jid = s.jobId, attachedJobIds.contains(jid) { continue }
            seenSessionIds.insert(s.sessionId)

            let route = routes[s.sessionId]
            let channel = route?.channel ?? .catpaw
            let model = route?.model.isEmpty == false ? route!.model : defaultClaudeModel
            let effort = route?.effort.isEmpty == false ? route!.effort : fallbackClaudeEffort(model: model, channel: channel)
            let job = s.jobId.flatMap(jobForID)
            let runState: TaskRunState = (s.status == "busy") ? .running : .done
            let cwdBase = URL(fileURLWithPath: s.cwd).lastPathComponent
            let title = topicForSession(s.sessionId, path: findClaudeTranscript(sid: s.sessionId, cwd: s.cwd, home: home), isCodex: false)
                ?? (s.name.isEmpty ? (job?.name ?? cwdBase) : s.name)
            let detail = job?.detail ?? (runState == .running ? "后台运行中（无前台终端）" : "后台空闲（无前台终端）")

            items.append(AgentTaskItem(
                id: "bg-\(s.pid)",
                sessionId: s.sessionId,
                channel: channel,
                modelName: model,
                reasoningEffort: effort,
                tabLabel: "后台 PID \(s.pid) · \(cwdBase)",
                title: title,
                detail: detail,
                state: runState,
                terminalApp: nil,
                terminalTargetId: nil,
                orphanPid: s.pid,
                approvalSession: s.sessionId.isEmpty ? nil : ApprovalSession(client: .claude, id: s.sessionId)
            ))
        }

        transcripts = transcripts.filter { seenSessionIds.contains($0.key) }
        claudePathCache = claudePathCache.filter { seenSessionIds.contains($0.key) }
        return items
    }

    static func uniqueApprovalSessions(in tasks: [AgentTaskItem]) -> Set<ApprovalSession> {
        let counts = Dictionary(grouping: tasks.compactMap(\.approvalSession), by: { $0 })
        let openCode = Dictionary(grouping: tasks.filter { $0.openCode != nil }, by: \.sessionId)
        return Set(tasks.compactMap { item in
            guard let session = item.approvalSession, counts[session]?.count == 1,
                  session.client != .opencode || openCode[item.sessionId]?.count == 1,
                  item.terminalApp != .ghostty || item.terminalTargetId != nil else { return nil }
            return session
        })
    }

    static func applyingApprovals(_ pending: [PendingApproval], to tasks: [AgentTaskItem]) -> [AgentTaskItem] {
        var items = tasks
        let routable = uniqueApprovalSessions(in: items)
        let approvalsBySession = Dictionary(grouping: pending, by: \.session)
        for i in items.indices {
            items[i].approvals = []
            guard let session = items[i].approvalSession, routable.contains(session) else { continue }
            items[i].approvals = approvalsBySession[session] ?? []
        }
        let order: [TaskRunState: Int] = [.waiting: 0, .failed: 1, .running: 2, .done: 3]
        return items.sorted { order[$0.displayedState, default: 9] < order[$1.displayedState, default: 9] }
    }

    // MARK: - Helpers

    private struct ProcessTable {
        var parents: [pid_t: pid_t] = [:]
        var terminals: [pid_t: Set<dev_t>] = [:]
        var agents: [dev_t: (kind: String, pid: pid_t, foreground: Bool)] = [:]

        static func capture() -> ProcessTable? {
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
            let stride = MemoryLayout<kinfo_proc>.stride
            var rows = Array(repeating: kinfo_proc(), count: size / stride + 128)
            size = rows.count * stride
            guard rows.withUnsafeMutableBytes({ sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
            var table = ProcessTable()
            let uid = geteuid()
            for i in 0..<(size / stride) {
                let proc = rows[i].kp_proc
                let info = rows[i].kp_eproc
                guard proc.p_stat != SZOMB else { continue }
                table.parents[proc.p_pid] = info.e_ppid
                let dev = info.e_tdev
                guard dev != -1, proc.p_flag & P_CONTROLT != 0 else { continue }
                table.terminals[info.e_ppid, default: []].insert(dev)
                guard info.e_ucred.cr_uid == uid else { continue }
                var name = withUnsafeBytes(of: proc.p_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }.lowercased()
                let fg = info.e_pgid == info.e_tpgid
                // Node's p_comm stays 'node' even after Pi sets its process title to 'pi'.
                if name == "node", fg, isPiProcess(proc.p_pid) { name = "pi" }
                guard ["claude", "claude.exe", "codex", "opencode", "pi"].contains(name) else { continue }
                if let old = table.agents[dev] {
                    if old.foreground && !fg { continue }
                    if old.foreground == fg && old.pid < proc.p_pid { continue }
                }
                table.agents[dev] = (name == "claude.exe" ? "claude" : name, proc.p_pid, fg)
            }
            return table
        }

        private static func isPiProcess(_ pid: pid_t) -> Bool {
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1_048_576 else { return false }
            var bytes = [UInt8](repeating: 0, count: size)
            guard bytes.withUnsafeMutableBytes({ sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }) == 0 else { return false }
            // argc, executable path, NUL padding, argv[0]. Never match a later argument.
            let path = bytes.prefix(size).dropFirst(MemoryLayout<Int32>.size)
            return path.drop(while: { $0 != 0 }).drop(while: { $0 == 0 }).starts(with: [112, 105, 0])
        }

        func agent(on tty: String) -> (String, pid_t)? {
            let name = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
            var device = stat()
            guard name.hasPrefix("tty"), !name.contains("/"), stat("/dev/" + name, &device) == 0,
                  let agent = agents[device.st_rdev] else { return nil }
            return (agent.kind, agent.pid)
        }
    }

    private static func readTitleRuntime(sid: String, tmpDir: URL) -> (TaskRunState?, String) {
        guard !sid.isEmpty else { return (nil, "") }
        let rtDir = tmpDir.appendingPathComponent("claude-title-\(sid)")
        let rawState = (try? String(contentsOf: rtDir.appendingPathComponent("state"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseTitle = (try? String(contentsOf: rtDir.appendingPathComponent("base"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pending = (try? String(contentsOf: rtDir.appendingPathComponent("pending"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let state: TaskRunState? = {
            if rawState == "⏸️" || !pending.isEmpty { return .waiting }
            if rawState == "♻️" { return .running }
            if rawState == "done" { return .done }
            return nil
        }()
        return (state, baseTitle)
    }

    private static func inferStateFromTitle(_ name: String) -> TaskRunState? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return nil }
        if trimmed.hasPrefix("⏸") || trimmed.hasPrefix("⮱") { return .waiting }
        if trimmed.hasPrefix("⮰") { return .done }
        let spinnerChars: Set<Character> = ["♻", "⮤", "⮥", "⮦", "⮧", "⮨", "⮩", "⮪", "⮫", "⮬", "⮭", "⮮", "⮯", "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        if spinnerChars.contains(first) { return .running }
        return nil
    }

    private static func fetchITermTabs() -> [ITermTab]? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").isEmpty else { return [] }
        if let it2 = it2BinaryPath,
           let out = runIT2(it2, ["session", "list", "--json", "--format", #"\(iterm2.get_session_status(session_id: session.id))"#]),
           let data = out.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            if arr.isEmpty { return [] }
            var winIndexMap: [String: Int] = [:]
            var winTabMap: [String: [String: Int]] = [:]
            var tabs: [ITermTab] = []
            for row in arr {
                guard let id = row["id"] as? String, !id.isEmpty else { continue }
                let winKey = (row["window_id"] as? String) ?? ""
                let wi: Int
                if let existing = winIndexMap[winKey] {
                    wi = existing
                } else {
                    wi = winIndexMap.count + 1
                    winIndexMap[winKey] = wi
                }
                let tabKey = (row["tab_id"] as? String) ?? id
                var tabMap = winTabMap[winKey] ?? [:]
                let ti: Int
                if let existing = tabMap[tabKey] {
                    ti = existing
                } else {
                    ti = tabMap.count + 1
                    tabMap[tabKey] = ti
                    winTabMap[winKey] = tabMap
                }
                let tty = (row["tty"] as? String) ?? ""
                let name = (row["name"] as? String) ?? (row["title"] as? String) ?? ""
                var tab = ITermTab(winIdx: wi, tabIdx: ti, uniqueId: id, tty: tty, name: name)
                if let formatted = row["formatted"] as? String, let status = statusDictionary(formatted) {
                    tab.hasStatusResponse = true
                    tab.status = parseStatus(status)
                }
                tabs.append(tab)
            }
            if !tabs.isEmpty { return tabs }
        }
        return fetchITermTabsViaAppleScript()
    }

    private static func fetchITermSessionStatus(it2Path: String, uniqueId: String) -> ITermSessionStatus? {
        guard let out = runIT2(it2Path, ["session", "get-status", "-s", uniqueId]),
              let dict = statusDictionary(out) else { return nil }
        return parseStatus(dict)
    }

    private static func statusDictionary(_ text: String) -> [String: Any]? {
        guard let dict = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              dict["status"] != nil else { return nil }
        return dict
    }

    private static func parseStatus(_ dict: [String: Any]) -> ITermSessionStatus? {
        let rawStatus = (dict["status"] as? String)?.lowercased()
        let state: TaskRunState? = {
            switch rawStatus {
            case "working", "background": return .running
            case "waiting", "error": return .waiting
            case "done", "idle": return .done
            default: return nil
            }
        }()
        let rawDetail = (dict["detail"] as? String)?
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail: String? = {
            if let d = rawDetail, !d.isEmpty { return d }
            if rawStatus == "error" { return "执行出错" }
            return nil
        }()
        let bgTasks = (dict["background_tasks"] as? NSNumber)?.intValue ?? 0
        if state == nil && detail == nil && bgTasks == 0 { return nil }
        return ITermSessionStatus(state: state, detail: detail, backgroundTasks: max(0, bgTasks), isError: rawStatus == "error")
    }

    private static func fetchITermTabsViaAppleScript() -> [ITermTab]? {
        let script = """
        tell application "iTerm2"
            set out to ""
            set wi to 0
            repeat with w in windows
                set wi to wi + 1
                set ti to 0
                repeat with t in tabs of w
                    set ti to ti + 1
                    repeat with s in sessions of t
                        set out to out & wi & "\t" & ti & "\t" & (unique id of s) & "\t" & (tty of s) & "\t" & (name of s) & linefeed
                    end repeat
                end repeat
            end repeat
            return out
        end tell
        """
        guard let output = runAppleScript(script) else { return nil }
        var tabs: [ITermTab] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count >= 5,
                  let wi = Int(parts[0]),
                  let ti = Int(parts[1]) else { continue }
            tabs.append(ITermTab(
                winIdx: wi, tabIdx: ti,
                uniqueId: String(parts[2]),
                tty: String(parts[3]),
                name: String(parts[4])
            ))
        }
        return tabs
    }

    private static func fetchGhosttyTabs() -> [GhosttyTab]? {
        let script = """
        tell application "Ghostty"
            set out to ""
            set wi to 0
            repeat with w in windows
                set wi to wi + 1
                repeat with t in tabs of w
                    set ti to index of t
                    repeat with trm in terminals of t
                        set out to out & wi & "\t" & ti & "\t" & (id of trm) & "\t" & (name of trm) & "\t" & (working directory of trm) & linefeed
                    end repeat
                end repeat
            end repeat
            return out
        end tell
        """
        guard let output = runAppleScript(script) else { return nil }
        var tabs: [GhosttyTab] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count >= 5,
                  let wi = Int(parts[0]),
                  let ti = Int(parts[1]) else { continue }
            tabs.append(GhosttyTab(
                winIdx: wi, tabIdx: ti,
                terminalId: String(parts[2]),
                name: String(parts[3]),
                workingDirectory: String(parts[4])
            ))
        }
        return tabs
    }

    // A closed terminal's owner file can survive the kernel reusing its TTY.
    static func ghosttySession(_ sid: String, tty: String, pid: pid_t, tmpDir: URL) -> String? {
        guard !sid.isEmpty, sid.utf8.count <= 256,
              sid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let dir = tmpDir.appendingPathComponent("claude-title-\(sid)")
        let owner = dir.appendingPathComponent("tty")
        guard currentFile(owner, pid: pid),
              let text = try? String(contentsOf: owner, encoding: .utf8) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value == tty || value == "/dev/" + tty else { return nil }
        if let recorded = try? String(contentsOf: dir.appendingPathComponent("codex_pid"), encoding: .utf8),
           pid_t(recorded.trimmingCharacters(in: .whitespacesAndNewlines)) != pid { return nil }
        return sid
    }

    private static func fetchGhosttyAgentTTYs(tmpDir: URL, claudeSessions: [ClaudeSessionMeta], processes: ProcessTable, ghosttyPids: Set<pid_t>, runtimes: [pid_t: AgentRuntime]) -> [GhosttyTTYAgent] {
        let devices = Set(ghosttyPids.flatMap { processes.terminals[$0] ?? [] })
        let ttys = devices.compactMap { dev -> String? in
            guard processes.agents[dev] != nil, let path = devname(dev, S_IFCHR) else { return nil }
            return String(cString: path)
        }.sorted()
        guard !ttys.isEmpty else { return [] }

        // Fallback index: scan existing claude-title-*/tty files for sessions started before title-status.sh update
        var fallbackByTTY: [String: [String]] = [:]
        var direct: [String: String] = [:]
        var needsFallback = false
        for tty in ttys where !["opencode", "pi"].contains(processes.agent(on: tty)?.0 ?? "") {
            let file = tmpDir.appendingPathComponent("claude-title-tty-" + tty)
            let sid = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if sid.isEmpty { needsFallback = true } else { direct[tty] = sid }
        }
        if needsFallback,
           let dirs = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
            for d in dirs where d.lastPathComponent.hasPrefix("claude-title-") && !d.lastPathComponent.hasPrefix("claude-title-owner-") && !d.lastPathComponent.hasPrefix("claude-title-tty-") {
                let ttyFile = d.appendingPathComponent("tty")
                guard let raw = try? String(contentsOf: ttyFile, encoding: .utf8) else { continue }
                let shortTTY = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/dev/", with: "")
                guard !shortTTY.isEmpty else { continue }
                let sid = String(d.lastPathComponent.dropFirst("claude-title-".count))
                guard direct[shortTTY] == nil, ttys.contains(shortTTY),
                      let (_, pid) = processes.agent(on: shortTTY),
                      let valid = ghosttySession(sid, tty: shortTTY, pid: pid, tmpDir: tmpDir) else { continue }
                fallbackByTTY[shortTTY, default: []].append(valid)
            }
        }

        var result: [GhosttyTTYAgent] = []
        for shortTTY in ttys {
            guard let (agentKind, agentPid) = processes.agent(on: shortTTY) else { continue }
            if agentKind == "opencode" || agentKind == "pi" {
                let runtime = runtimes[agentPid]
                let cwd = runtime?.cwd ?? processCwd(pid: agentPid) ?? ""
                result.append(GhosttyTTYAgent(pid: agentPid, tty: shortTTY, agentKind: agentKind, sessionId: runtime?.sessionID ?? "",
                                              baseTitle: URL(fileURLWithPath: cwd).lastPathComponent, cwd: cwd, runState: runtime?.taskState))
                continue
            }
            let sid: String
            if let owner = direct[shortTTY] {
                sid = ghosttySession(owner, tty: shortTTY, pid: agentPid, tmpDir: tmpDir) ?? ""
            } else {
                let owners = fallbackByTTY[shortTTY] ?? []
                sid = owners.count == 1 ? owners[0] : ""
            }
            let (runState, baseTitle) = readTitleRuntime(sid: sid, tmpDir: tmpDir)
            var cwd = claudeSessions.first(where: { $0.sessionId == sid })?.cwd ?? ""
            if cwd.isEmpty {
                cwd = processCwd(pid: agentPid) ?? ""
            }
            result.append(GhosttyTTYAgent(
                pid: agentPid,
                tty: shortTTY,
                agentKind: agentKind,
                sessionId: sid,
                baseTitle: baseTitle,
                cwd: cwd,
                runState: runState
            ))
        }
        return result
    }

    private static func processCwd(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
        }
    }

    enum TerminalFocusResult: Sendable {
        case focused, failed, unconfirmed
    }

    static func focusTerminal(app: TerminalApp, targetId: String, completion: @escaping @Sendable (TerminalFocusResult) -> Void) {
        switch app {
        case .iterm2:
            focusITermSession(uniqueId: targetId, completion: completion)
        case .ghostty:
            DispatchQueue.global(qos: .userInitiated).async {
                completion(focusGhosttyTerminal(terminalId: targetId))
            }
        }
    }

    private static func focusITermSession(uniqueId: String, completion: @escaping @Sendable (TerminalFocusResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let appURL = NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").first?.bundleURL,
                  let it2 = it2BinaryPath,
                  let sessions = it2List(it2, "session"),
                  let session = sessions.first(where: { ($0["id"] as? String) == uniqueId }),
                  let windowID = session["window_id"] as? String, !windowID.isEmpty,
                  let tabID = session["tab_id"] as? String, !tabID.isEmpty,
                  let tabs = it2List(it2, "tab"),
                  let tab = tabs.first(where: { ($0["id"] as? String) == tabID && ($0["window_id"] as? String) == windowID }),
                  let tabIndex = tab["index"] as? Int, tabIndex >= 0,
                  runIT2(it2, ["window", "focus", windowID]) != nil,
                  runIT2(it2, ["tab", "goto", String(tabIndex), "--window", windowID]) != nil,
                  runIT2(it2, ["session", "focus", uniqueId]) != nil else {
                completion(focusITermSessionViaAppleScript(uniqueId: uniqueId))
                return
            }

            // Focusing a session through it2 does not reliably bring the app forward.
            DispatchQueue.main.async {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                    DispatchQueue.global(qos: .userInitiated).async {
                        if error != nil {
                            completion(focusITermSessionViaAppleScript(uniqueId: uniqueId))
                            return
                        }
                        // The reported current session can disagree with the selected tab.
                        // Check the window, the active tab and the foreground app instead.
                        let focus = runIT2(it2, ["app", "get-focus"])?.split(whereSeparator: \.isNewline)
                        let selectedTab = it2List(it2, "tab")?.contains {
                            ($0["id"] as? String) == tabID && ($0["window_id"] as? String) == windowID &&
                                ($0["is_active"] as? Bool) == true
                        }
                        let tabIsFront = focus?.contains("Current window: \(windowID)") == true &&
                            focus?.contains("Current tab: \(tabID)") == true && selectedTab == true
                        completion(tabIsFront && isFrontmost("com.googlecode.iterm2") ? .focused : .unconfirmed)
                    }
                }
            }
        }
    }

    private static func it2List(_ it2: String, _ entity: String) -> [[String: Any]]? {
        guard let output = runIT2(it2, [entity, "list", "--json"]) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]]
    }

    private static func focusITermSessionViaAppleScript(uniqueId: String) -> TerminalFocusResult {
        let safe = appleScriptString(uniqueId)
        let script = """
        tell application "iTerm2"
            activate
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in sessions of t
                        if unique id of s is "\(safe)" then
                            select s
                            select t
                            select w
                            if unique id of current session of current window is "\(safe)" then return "focused"
                            return "unconfirmed"
                        end if
                    end repeat
                end repeat
            end repeat
            return "not-found"
        end tell
        """
        return scriptFocusResult(script, bundleIdentifier: "com.googlecode.iterm2")
    }

    enum TerminalSendResult: Equatable, Sendable {
        case sent
        case failed(String)
    }

    static func buildITermSendArgs(sessionId: String, text: String) -> [[String]] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionId.isEmpty, !normalized.isEmpty else { return [] }
        return [
            ["session", "send", "--session", sessionId, "--", normalized],
            ["session", "send", "--session", sessionId, "--", "\r"]
        ]
    }

    static func sendToITermSession(uniqueId: String, text: String, completion: @escaping @Sendable (TerminalSendResult) -> Void) {
        let payloads = buildITermSendArgs(sessionId: uniqueId, text: text)
        guard payloads.count == 2 else {
            completion(.failed("消息内容为空"))
            return
        }
        let cleaned = payloads[0].last ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").isEmpty else {
                completion(.failed("iTerm2 未运行"))
                return
            }
            if let it2 = it2BinaryPath,
               runIT2(it2, payloads[0]) != nil {
                // Wait past TUI paste-burst suppression windows (e.g. Codex paste_burst.rs) before sending CR to submit.
                Thread.sleep(forTimeInterval: 0.30)
                if runIT2(it2, payloads[1]) != nil {
                    completion(.sent)
                    return
                }
            }
            completion(sendToITermSessionViaAppleScript(uniqueId: uniqueId, text: cleaned))
        }
    }

    private static func sendToITermSessionViaAppleScript(uniqueId: String, text: String) -> TerminalSendResult {
        let safeID = appleScriptString(uniqueId)
        let safeText = appleScriptString(text)
        let script = """
        tell application "iTerm2"
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in sessions of t
                        if unique id of s is "\(safeID)" then
                            tell s
                                write text "\(safeText)" without newline
                                delay 0.30
                                write text ""
                            end tell
                            return "sent"
                        end if
                    end repeat
                end repeat
            end repeat
            return "not-found"
        end tell
        """
        guard let out = runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .failed("发送失败，请检查 iTerm2 权限或会话状态")
        }
        return out == "sent" ? .sent : .failed("未找到对应 iTerm2 会话，请确认标签页仍打开")
    }

    // MARK: - Recent Agent Replies (Claude / Codex / OpenCode / Pi)

    static func loadRecentAgentReplies(agentKind: String, sessionId: String, limit: Int = 3,
                                       completion: @escaping @Sendable ([String]) -> Void) {
        guard !sessionId.isEmpty, limit > 0 else {
            completion([])
            return
        }
        let kind = agentKind.lowercased()
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let replies: [String]
            switch kind {
            case "opencode":
                let db = home.appendingPathComponent(".local/share/opencode/opencode.db")
                replies = extractOpenCodeAssistantReplies(dbURL: db, sessionId: sessionId, limit: limit)
            case "codex":
                let path = loadCodexThreads(home: home, ids: [sessionId])[sessionId]?.rolloutPath
                replies = path.map { extractRecentAssistantReplies(fromJSONL: $0, kind: "codex", limit: limit) } ?? []
            case "pi":
                let path = findPiTranscript(sid: sessionId, home: home)
                replies = path.map { extractRecentAssistantReplies(fromJSONL: $0, kind: "pi", limit: limit) } ?? []
            default:
                let path = findClaudeTranscript(sid: sessionId, cwd: nil, home: home)
                replies = path.map { extractRecentAssistantReplies(fromJSONL: $0, kind: "claude", limit: limit) } ?? []
            }
            completion(replies)
        }
    }

    private static func findPiTranscript(sid: String, home: URL) -> String? {
        guard !sid.isEmpty else { return nil }
        let root = home.appendingPathComponent(".pi/agent/sessions")
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        let suffix1 = "_\(sid).jsonl"
        let suffix2 = "\(sid).jsonl"
        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            if let hit = files.first(where: { $0.lastPathComponent.hasSuffix(suffix1) || $0.lastPathComponent == suffix2 }) {
                return hit.path
            }
        }
        return nil
    }

    static func extractRecentAssistantReplies(fromJSONL path: String, kind: String, limit: Int = 3) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        // Read only the tail (up to 512KB) so multi-megabyte session logs stay instant.
        let tailBytes: UInt64 = 512 * 1024
        let end = (try? fh.seekToEnd()) ?? 0
        let start = end > tailBytes ? end - tailBytes : 0
        try? fh.seek(toOffset: start)
        let data = fh.readDataToEndOfFile()
        guard !data.isEmpty else { return [] }
        var lines = data.split(separator: 10)
        if start > 0, !lines.isEmpty { lines.removeFirst() }

        var newestFirst: [String] = []
        var seenClaudeMsgIDs = Set<String>()
        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            var extracted: String?
            switch kind {
            case "codex":
                let type = obj["type"] as? String
                if type == "response_item",
                   let payload = obj["payload"] as? [String: Any],
                   (payload["type"] as? String) == "message",
                   (payload["role"] as? String) == "assistant" {
                    if let arr = payload["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { part -> String? in
                            let pt = part["type"] as? String
                            guard pt == "output_text" || pt == "text" else { return nil }
                            return part["text"] as? String
                        }
                        if !texts.isEmpty { extracted = texts.joined(separator: "\n") }
                    } else if let s = payload["content"] as? String {
                        extracted = s
                    }
                } else if type == "event_msg",
                          let payload = obj["payload"] as? [String: Any],
                          (payload["type"] as? String) == "agent_message" {
                    extracted = payload["message"] as? String
                }
            case "pi":
                if (obj["type"] as? String) == "message",
                   let msg = obj["message"] as? [String: Any],
                   (msg["role"] as? String) == "assistant" {
                    if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { extracted = texts.joined(separator: "\n") }
                    } else if let s = msg["content"] as? String {
                        extracted = s
                    }
                }
            default: // claude
                if (obj["type"] as? String) == "assistant",
                   let msg = obj["message"] as? [String: Any] {
                    if let mid = msg["id"] as? String, !mid.isEmpty {
                        if seenClaudeMsgIDs.contains(mid) { continue }
                    }
                    if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { extracted = texts.joined(separator: "\n") }
                    } else if let s = msg["content"] as? String {
                        extracted = s
                    }
                    if extracted != nil, let mid = msg["id"] as? String, !mid.isEmpty {
                        seenClaudeMsgIDs.insert(mid)
                    }
                }
            }
            guard let raw = extracted else { continue }
            let cleaned = formatReplyPreview(raw)
            guard !cleaned.isEmpty else { continue }
            if newestFirst.last == cleaned { continue }
            newestFirst.append(cleaned)
            if newestFirst.count >= limit { break }
        }
        return newestFirst
    }

    static func extractOpenCodeAssistantReplies(dbURL: URL, sessionId: String, limit: Int = 3) -> [String] {
        guard !sessionId.isEmpty, FileManager.default.fileExists(atPath: dbURL.path) else { return [] }
        let sql = """
            SELECT m.id, p.data
            FROM session_message m
            JOIN session_part p ON p.message_id = m.id
            WHERE m.session_id = ? AND m.type = 'assistant' AND p.type = 'text'
            ORDER BY m.seq DESC, p.ordinal ASC
            LIMIT 40
            """
        let rows = SessionDatabase().rows(at: dbURL, sql: sql, ids: [sessionId])
        var order: [String] = []
        var grouped: [String: [String]] = [:]
        for row in rows where row.count >= 2 {
            let mid = row[0]
            guard let data = row[1].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String else { continue }
            if grouped[mid] == nil { order.append(mid) }
            grouped[mid, default: []].append(text)
        }
        var newestFirst: [String] = []
        for mid in order {
            let merged = formatReplyPreview((grouped[mid] ?? []).joined(separator: "\n"))
            guard !merged.isEmpty else { continue }
            newestFirst.append(merged)
            if newestFirst.count >= limit { break }
        }
        return newestFirst
    }

    private static func formatReplyPreview(_ raw: String, maxChars: Int = 600) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count <= maxChars { return trimmed }
        return String(trimmed.prefix(maxChars)) + "…"
    }

    // MARK: - Paginated Session History (Terminal-style: oldest -> newest, lazy load upward)

    struct SessionHistoryMessage: Equatable, Sendable {
        let role: String // "user" or "assistant"
        let text: String
    }

    struct SessionHistoryPage: Equatable, Sendable {
        let messages: [SessionHistoryMessage] // chronological (oldest -> newest)
        let nextBefore: Int
        let hasMore: Bool
    }

    static func loadSessionHistory(agentKind: String, sessionId: String, before: Int = 0, limit: Int = 12,
                                   completion: @escaping @Sendable (SessionHistoryPage) -> Void) {
        let safeBefore = max(0, before)
        let safeLimit = min(max(1, limit), 40)
        guard !sessionId.isEmpty else {
            completion(SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false))
            return
        }
        let kind = agentKind.lowercased()
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let page: SessionHistoryPage
            switch kind {
            case "opencode":
                let db = home.appendingPathComponent(".local/share/opencode/opencode.db")
                page = extractOpenCodeSessionHistory(dbURL: db, sessionId: sessionId, before: safeBefore, limit: safeLimit)
            case "codex":
                let path = loadCodexThreads(home: home, ids: [sessionId])[sessionId]?.rolloutPath
                page = path.map { extractJSONLSessionHistory(from: $0, kind: "codex", before: safeBefore, limit: safeLimit) }
                    ?? SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
            case "pi":
                let path = findPiTranscript(sid: sessionId, home: home)
                page = path.map { extractJSONLSessionHistory(from: $0, kind: "pi", before: safeBefore, limit: safeLimit) }
                    ?? SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
            default:
                let path = findClaudeTranscript(sid: sessionId, cwd: nil, home: home)
                page = path.map { extractJSONLSessionHistory(from: $0, kind: "claude", before: safeBefore, limit: safeLimit) }
                    ?? SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
            }
            completion(page)
        }
    }

    static func extractJSONLSessionHistory(from path: String, kind: String, before: Int = 0, limit: Int = 12) -> SessionHistoryPage {
        let safeBefore = max(0, before)
        let safeLimit = min(max(1, limit), 40)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }
        let lines = data.split(separator: 10)
        let needed = safeBefore + safeLimit + 1 // +1 to detect hasMore accurately
        var newestFirst: [SessionHistoryMessage] = []
        var seenClaudeAssistantIDs = Set<String>()

        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            var parsed: SessionHistoryMessage?

            switch kind {
            case "codex":
                let type = obj["type"] as? String
                if type == "response_item",
                   let payload = obj["payload"] as? [String: Any],
                   (payload["type"] as? String) == "message",
                   let role = payload["role"] as? String,
                   (role == "user" || role == "assistant") {
                    var raw: String?
                    if let arr = payload["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { part -> String? in
                            let pt = part["type"] as? String
                            guard pt == "output_text" || pt == "input_text" || pt == "text" else { return nil }
                            return part["text"] as? String
                        }
                        if !texts.isEmpty { raw = texts.joined(separator: "\n") }
                    } else if let s = payload["content"] as? String {
                        raw = s
                    }
                    if let raw {
                        let text = role == "user" ? (cleanUserMessage(raw) ?? "") : formatReplyPreview(raw, maxChars: 8000)
                        if !text.isEmpty { parsed = SessionHistoryMessage(role: role, text: text) }
                    }
                } else if type == "event_msg",
                          let payload = obj["payload"] as? [String: Any],
                          let ptype = payload["type"] as? String,
                          (ptype == "user_message" || ptype == "agent_message"),
                          let raw = payload["message"] as? String {
                    let role = ptype == "user_message" ? "user" : "assistant"
                    let text = role == "user" ? (cleanUserMessage(raw) ?? "") : formatReplyPreview(raw, maxChars: 8000)
                    if !text.isEmpty { parsed = SessionHistoryMessage(role: role, text: text) }
                }

            case "pi":
                if (obj["type"] as? String) == "message",
                   let msg = obj["message"] as? [String: Any],
                   let role = msg["role"] as? String,
                   (role == "user" || role == "assistant") {
                    var raw: String?
                    if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { raw = texts.joined(separator: "\n") }
                    } else if let s = msg["content"] as? String {
                        raw = s
                    }
                    if let raw {
                        let text = formatReplyPreview(raw, maxChars: 8000)
                        if !text.isEmpty { parsed = SessionHistoryMessage(role: role, text: text) }
                    }
                }

            default: // claude
                let type = obj["type"] as? String
                if type == "assistant", let msg = obj["message"] as? [String: Any] {
                    if let mid = msg["id"] as? String, !mid.isEmpty, seenClaudeAssistantIDs.contains(mid) { continue }
                    var raw: String?
                    if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { raw = texts.joined(separator: "\n") }
                    } else if let s = msg["content"] as? String {
                        raw = s
                    }
                    if let raw {
                        let text = formatReplyPreview(raw, maxChars: 8000)
                        if !text.isEmpty {
                            if let mid = msg["id"] as? String, !mid.isEmpty { seenClaudeAssistantIDs.insert(mid) }
                            parsed = SessionHistoryMessage(role: "assistant", text: text)
                        }
                    }
                } else if type == "user", (obj["isMeta"] as? Bool) != true, let msg = obj["message"] as? [String: Any] {
                    var raw: String?
                    if let s = msg["content"] as? String {
                        raw = s
                    } else if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { raw = texts.joined(separator: "\n") }
                    }
                    if let raw, let cleaned = cleanUserMessage(raw), !cleaned.isEmpty {
                        parsed = SessionHistoryMessage(role: "user", text: formatReplyPreview(cleaned, maxChars: 4000))
                    }
                }
            }

            guard let msg = parsed else { continue }
            if newestFirst.last == msg { continue }
            newestFirst.append(msg)
            if newestFirst.count >= needed { break }
        }

        guard safeBefore < newestFirst.count else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }
        let endIdx = min(newestFirst.count, safeBefore + safeLimit)
        let slice = Array(newestFirst[safeBefore..<endIdx].reversed())
        let hasMore = newestFirst.count > endIdx
        return SessionHistoryPage(messages: slice, nextBefore: endIdx, hasMore: hasMore)
    }

    static func extractOpenCodeSessionHistory(dbURL: URL, sessionId: String, before: Int = 0, limit: Int = 12) -> SessionHistoryPage {
        let safeBefore = max(0, before)
        let safeLimit = min(max(1, limit), 40)
        guard !sessionId.isEmpty, FileManager.default.fileExists(atPath: dbURL.path) else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }
        let db = SessionDatabase()
        let msgSQL = """
            SELECT m.id, m.type
            FROM session_message m
            WHERE m.session_id = ?
              AND m.type IN ('user', 'assistant')
              AND EXISTS (SELECT 1 FROM session_part p WHERE p.message_id = m.id AND p.type = 'text')
            ORDER BY m.seq DESC
            LIMIT \(safeLimit + 1) OFFSET \(safeBefore)
            """
        let msgRows = db.rows(at: dbURL, sql: msgSQL, ids: [sessionId])
        let hasMore = msgRows.count > safeLimit
        let pageRows = Array(msgRows.prefix(safeLimit))
        guard !pageRows.isEmpty else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }

        let ids = pageRows.map { $0[0] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let partSQL = """
            SELECT message_id, data
            FROM session_part
            WHERE message_id IN (\(placeholders)) AND type = 'text'
            ORDER BY ordinal ASC
            """
        let partRows = db.rows(at: dbURL, sql: partSQL, ids: ids)
        var grouped: [String: [String]] = [:]
        for row in partRows where row.count >= 2 {
            guard let data = row[1].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String else { continue }
            grouped[row[0], default: []].append(text)
        }

        var newestFirst: [SessionHistoryMessage] = []
        for row in pageRows where row.count >= 2 {
            let mid = row[0]
            let role = row[1]
            let merged = formatReplyPreview((grouped[mid] ?? []).joined(separator: "\n"), maxChars: 8000)
            if !merged.isEmpty {
                newestFirst.append(SessionHistoryMessage(role: role, text: merged))
            }
        }
        return SessionHistoryPage(messages: newestFirst.reversed(), nextBefore: safeBefore + pageRows.count, hasMore: hasMore)
    }

    private static func focusGhosttyTerminal(terminalId: String) -> TerminalFocusResult {
        let safe = appleScriptString(terminalId)
        let script = """
        tell application "Ghostty"
            activate
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with trm in terminals of t
                        if id of trm is "\(safe)" then
                            select tab t
                            focus trm
                            activate window w
                            if id of focused terminal of selected tab of front window is "\(safe)" then return "focused"
                            return "unconfirmed"
                        end if
                    end repeat
                end repeat
            end repeat
            return "not-found"
        end tell
        """
        return scriptFocusResult(script, bundleIdentifier: "com.mitchellh.ghostty")
    }

    private static func appleScriptString(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func scriptFocusResult(_ script: String, bundleIdentifier: String) -> TerminalFocusResult {
        guard let output = runAppleScript(script)?.trimmingCharacters(in: .whitespacesAndNewlines),
              output != "not-found" else { return .failed }
        return output == "focused" && isFrontmost(bundleIdentifier) ? .focused : .unconfirmed
    }

    private static func isFrontmost(_ bundleIdentifier: String) -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier
    }

    enum StopSignalResult {
        case sent, alreadyExited, failed
    }

    static func stopProcess(pid: Int32) -> StopSignalResult {
        guard pid > 0 else { return .failed }
        if kill(pid, SIGTERM) == 0 { return .sent }
        return errno == ESRCH ? .alreadyExited : .failed
    }

    static func hasProcessExited(pid: Int32) -> Bool {
        pid > 0 && kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func cleanTabName(_ name: String) -> String {
        var s = name
        if let range = s.range(of: " (", options: .backwards), s.hasSuffix(")") {
            s = String(s[..<range.lowerBound])
        }
        let parts = s.split(separator: " ", maxSplits: 1)
        if parts.count == 2, parts[0].count <= 2 {
            return String(parts[1])
        }
        return s
    }

    private static func loadSessionRoutes(home: URL) -> [String: RouteInfo] {
        let url = home.appendingPathComponent(".claude/friday_gateway/session_routes.json")
        guard let dict = json(url) as? [String: [String: Any]] else { return [:] }
        var out: [String: RouteInfo] = [:]
        for (sid, val) in dict {
            // effective_backend is what the gateway actually used (quota fallback, /model prefix); prefer it over the explicit route.
            let effective = (val["effective_backend"] as? String ?? "").lowercased()
            let backend = effective.isEmpty ? (val["backend"] as? String ?? "catpaw").lowercased() : effective
            // effective_model is what the gateway actually sent; the explicit model may be empty (e.g. quota fallback).
            let effectiveModel = (val["effective_model"] as? String) ?? ""
            let model = effectiveModel.isEmpty ? ((val["model"] as? String) ?? "") : effectiveModel
            let effectiveEffort = (val["effective_effort"] as? String) ?? ""
            let effort = effectiveEffort.isEmpty ? ((val["reasoning_effort"] as? String) ?? "") : effectiveEffort
            let ch: AgentChannel = backend.contains("friday") ? .friday : (backend.contains("codex") ? .codex : .catpaw)
            out[sid] = RouteInfo(channel: ch, model: model, effort: effort)
        }
        return out
    }

    private static func loadClaudeDefaults(home: URL) -> (String, String, [String: String]) {
        let url = home.appendingPathComponent(".claude/settings.json")
        var model = "gemini-4-neon"
        var effort = "medium"
        var modelEfforts: [String: String] = [:]
        return cached(url) {
            guard let data = try? Data(contentsOf: url),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let m = dict["model"] as? String, !m.isEmpty { model = m }
            if let e = dict["effortLevel"] as? String, !e.isEmpty { effort = e }
            if let env = dict["env"] as? [String: Any], let m = env["ANTHROPIC_MODEL"] as? String, !m.isEmpty {
                model = m
            }
            if let ms = dict["modelSettings"] as? [String: Any] {
                for (k, v) in ms {
                    if let perModel = v as? [String: Any],
                       let e = perModel["effortLevel"] as? String, !e.isEmpty {
                        modelEfforts[k] = e
                    }
                }
            }
            return (model, effort, modelEfforts)
        } ?? (model, effort, modelEfforts)
    }

    private static func loadCodexDefaults(home: URL) -> (String, String) {
        let url = home.appendingPathComponent(".codex/config.toml")
        var model = "gpt-5.4"
        var effort = "high"
        return cached(url) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            for line in text.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("model =") {
                    model = s.replacingOccurrences(of: "model =", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                } else if s.hasPrefix("model_reasoning_effort =") {
                    effort = s.replacingOccurrences(of: "model_reasoning_effort =", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                }
            }
            return (model, effort)
        } ?? (model, effort)
    }

    // Access is serialized by collectionLock. data_version only compares reads on the same connection.
    final class SessionDatabase {
        private var db: OpaquePointer?
        private var inode: ino_t?
        private var version: Int64?
        private var lastSQL = ""
        private var lastIDs: [String] = []
        private var cached: [[String]] = []

        deinit { sqlite3_close(db) }

        func rows(at url: URL, sql: String, ids: [String] = []) -> [[String]] {
            var sb = stat()
            guard stat(url.path, &sb) == 0 else { return [] }
            if inode != sb.st_ino || db == nil {
                sqlite3_close(db)
                db = nil
                version = nil
                cached = []
                guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                    sqlite3_close(db)
                    db = nil
                    return []
                }
                sqlite3_busy_timeout(db, 50)
                inode = sb.st_ino
            }
            let sameQuery = sql == lastSQL && ids == lastIDs
            let fallback = sameQuery ? cached : []
            var check: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &check, nil) == SQLITE_OK else { return fallback }
            let current = sqlite3_step(check) == SQLITE_ROW ? sqlite3_column_int64(check, 0) : nil
            sqlite3_finalize(check)
            if sameQuery, current != nil, current == version { return cached }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return fallback }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, id) in ids.enumerated() {
                guard sqlite3_bind_text(stmt, Int32(index + 1), id, -1, transient) == SQLITE_OK else { return fallback }
            }
            var result: [[String]] = []
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                result.append((0..<sqlite3_column_count(stmt)).map { column in
                    sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
                })
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { return fallback }
            version = current
            lastSQL = sql
            lastIDs = ids
            cached = result
            return result
        }
    }

    private static let codexDB = SessionDatabase()
    private static let openCodeDB = SessionDatabase()

    struct OpenCodeChange {
        let pid: pid_t
        let runtime: AgentRuntime?

        // A new process or a different session needs a full scan for its terminal and metadata.
        func apply(to tasks: inout [AgentTaskItem]) -> Bool {
            guard let runtime, !runtime.sessionID.isEmpty,
                  let index = tasks.firstIndex(where: { $0.openCode?.pid == pid && $0.sessionId == runtime.sessionID }),
                  let source = tasks[index].openCode else { return false }
            tasks[index].state = runtime.taskState
            tasks[index].detail = source.detail(for: runtime.taskState)
            return true
        }
    }

    // The plugin replaces each JSON file atomically. Observe the directory, not the old inode.
    final class OpenCodeWatcher {
        private let source: DispatchSourceFileSystemObject
        private var previous: [pid_t: AgentRuntime]
        var isCancelled: Bool { source.isCancelled }

        init?(home: URL, onChange: @escaping @Sendable (OpenCodeChange) -> Void) {
            let folder = AgentRuntime.directory(home: home)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let fd = open(folder.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke],
                                                               queue: DispatchQueue(label: "observer.opencode", qos: .userInitiated))
            previous = Self.read(home: home) ?? [:]
            let update = { [weak self] in
                guard let self, let next = Self.read(home: home) else { return }
                for pid in Set(self.previous.keys).union(next.keys) where self.previous[pid] != next[pid] {
                    onChange(OpenCodeChange(pid: pid, runtime: next[pid]))
                }
                self.previous = next
            }
            source.setRegistrationHandler(handler: update)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if !self.source.data.isDisjoint(with: [.delete, .rename, .revoke]) { self.source.cancel() }
                update()
            }
            source.setCancelHandler { close(fd) }
            source.resume()
        }

        deinit { source.cancel() }

        private static func read(home: URL) -> [pid_t: AgentRuntime]? {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: AgentRuntime.directory(home: home).path) else { return nil }
            var result: [pid_t: AgentRuntime] = [:]
            for name in names where name.hasPrefix("opencode-") && name.hasSuffix(".json") {
                guard let pid = pid_t(name.dropFirst(9).dropLast(5)), pid > 0 else { continue }
                result[pid] = AgentRuntime.read(pid: pid, home: home)
            }
            return result
        }
    }

    private static func currentFile(_ file: URL, pid: pid_t) -> Bool {
        var sb = stat()
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout.size(ofValue: info))
        guard lstat(file.path, &sb) == 0, sb.st_mode & S_IFMT == S_IFREG, sb.st_uid == geteuid(),
              sb.st_size <= 4096, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes else { return false }
        return (sb.st_mtimespec.tv_sec, sb.st_mtimespec.tv_nsec / 1000) >= (Int(info.pbi_start_tvsec), Int(info.pbi_start_tvusec))
    }

    struct AgentRuntime: Decodable, Equatable {
        enum State: String, Decodable { case waiting, running, done, idle, error }
        let sessionID: String
        let state: State
        let cwd, title, summary, provider, model, effort: String?

        var piChannel: AgentChannel {
            switch provider {
            case "openai-codex", "codex": return .codex
            case "friday": return .friday
            case "catpaw": return .catpaw
            default: return .pi
            }
        }

        var taskState: TaskRunState {
            switch state {
            case .waiting: return .waiting
            case .running: return .running
            case .done, .idle: return .done
            case .error: return .failed
            }
        }

        static func directory(home: URL) -> URL {
            home.appendingPathComponent("Library/Caches/com.local.AgentTaskObserver", isDirectory: true)
        }

        static func read(pid: pid_t, home: URL, pi: Bool = false) -> AgentRuntime? {
            let prefix = pi ? "pi" : "opencode"
            let file = directory(home: home).appendingPathComponent("\(prefix)-\(pid).json")
            guard currentFile(file, pid: pid),
                  let data = try? Data(contentsOf: file),
                  let runtime = try? JSONDecoder().decode(Self.self, from: data),
                  !pi || !runtime.sessionID.isEmpty,
                  runtime.sessionID.utf8.count <= 256,
                  runtime.sessionID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
            return runtime
        }
    }

    private struct OpenCodeSession {
        let id: String
        let title: String
        let directory: String
        let channel: AgentChannel
        let model: String
        let effort: String
        let isBusy: Bool
    }

    private static func sessionFilter(ids: [String], recent: String) -> (String, [String]) {
        let known = Set(ids.filter { !$0.isEmpty }).sorted()
        let placeholders = Array(repeating: "?", count: known.count).joined(separator: ",")
        var conditions = known.isEmpty ? [] : ["id IN (\(placeholders))"]
        if ids.contains("") { conditions.append("id IN (\(recent))") }
        return (conditions.joined(separator: " OR "), known)
    }

    private static func loadOpenCodeSessions(home: URL, ids: [String]) -> [OpenCodeSession] {
        let db = home.appendingPathComponent(".local/share/opencode/opencode.db")
        let (filter, known) = sessionFilter(ids: ids, recent: "SELECT id FROM session_v2 WHERE time_archived IS NULL AND parent_id IS NULL ORDER BY time_updated DESC LIMIT 40")
        let sql = """
            SELECT id, TRIM(title), directory, model, time_busy, time_idle FROM session_v2
            WHERE time_archived IS NULL AND (\(filter)) ORDER BY time_updated DESC
            """
        var list: [OpenCodeSession] = []
        for p in openCodeDB.rows(at: db, sql: sql, ids: known) {
            let id = p[0]
            let title = p[1]
            let dir = p[2]
            let modelJson = p[3]
            let busy = Int64(p[4]) ?? 0
            let idle = Int64(p[5]) ?? 0
            var provider = "friday"
            var modelId = ""
            var effort = ""
            if let data = modelJson.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let prov = obj["providerID"] as? String, !prov.isEmpty { provider = prov.lowercased() }
                if let mid = obj["id"] as? String { modelId = mid }
                if let v = obj["variant"] as? String, !v.isEmpty, v != "default" { effort = v }
            }
            let ch: AgentChannel = (provider.contains("openai") || provider.contains("codex"))
                ? .codex
                : (provider.contains("catpaw") || provider.contains("claude") ? .catpaw : .friday)
            list.append(OpenCodeSession(
                id: id,
                title: title,
                directory: dir,
                channel: ch,
                model: modelId,
                effort: effort,
                isBusy: busy > 0 && busy > idle
            ))
        }
        return list
    }

    private struct CodexThread {
        let model: String
        let effort: String
        let title: String
        let rolloutPath: String
    }

    private static func loadCodexThreads(home: URL, ids: [String]) -> [String: CodexThread] {
        let db = home.appendingPathComponent(".codex/state_5.sqlite")
        let (filter, known) = sessionFilter(ids: ids, recent: "SELECT id FROM threads ORDER BY updated_at DESC LIMIT 80")
        let sql = """
            SELECT id, model, reasoning_effort, COALESCE(NULLIF(TRIM(name),''), TRIM(title)), rollout_path
            FROM threads WHERE \(filter)
            """
        var map: [String: CodexThread] = [:]
        for p in codexDB.rows(at: db, sql: sql, ids: known) {
            map[p[0]] = CodexThread(model: p[1], effort: p[2], title: p[3], rolloutPath: p[4])
        }
        return map
    }

    private struct ClaudeSessionMeta {
        let pid: Int32
        let sessionId: String
        let cwd: String
        let name: String
        let kind: String
        let status: String
        let jobId: String?
        let parkedJobId: String?
    }

    private static func loadClaudeSessions(home: URL) -> [ClaudeSessionMeta] {
        let dir = home.appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var out: [ClaudeSessionMeta] = []
        for f in files where f.pathExtension == "json" {
            guard let d = json(f),
                  let pidNum = d["pid"] as? NSNumber,
                  let sid = d["sessionId"] as? String else { continue }
            out.append(ClaudeSessionMeta(
                pid: pidNum.int32Value,
                sessionId: sid,
                cwd: (d["cwd"] as? String) ?? "",
                name: (d["name"] as? String) ?? "",
                kind: (d["kind"] as? String) ?? "interactive",
                status: (d["status"] as? String) ?? "idle",
                jobId: d["jobId"] as? String,
                parkedJobId: d["parkedJobId"] as? String
            ))
        }
        return out
    }

    private struct ClaudeJobMeta {
        let name: String
        let detail: String?
    }

    // MARK: - Latest User Task Topic (Local Fallback + Async deepseek-v4.1-flash)

    private struct TopicCacheEntry: Codable {
        var inode: UInt64?
        var mtime: Double
        var size: UInt64
        var msgHash: String
        var topic: String
    }

    // Topic requests complete off the collection queue.
    private static let topicLock = NSLock()
    private static var topicCacheLoaded = false
    private static var topicCache: [String: TopicCacheEntry] = [:]
    private static var topicInFlight: Set<String> = []
    private static var claudePathCache: [String: String] = [:]

    private static let shortAckSet: Set<String> = [
        "确认", "好的", "好", "行", "可以", "继续", "执行", "按你推荐来", "按推荐来",
        "按方案1", "按方案2", "方案1", "方案2", "方案a", "方案b", "a", "b", "1", "2", "3", "4",
        "ok", "okay", "yes", "y", "go", "sure", "done", "算了", "取消", "不用了", "继续吧", "开始吧"
    ]

    private static func findClaudeTranscript(sid: String, cwd: String?, home: URL) -> String? {
        guard !sid.isEmpty else { return nil }
        if let p = claudePathCache[sid], FileManager.default.fileExists(atPath: p) { return p }

        let projectsDir = home.appendingPathComponent(".claude/projects")
        if let cwd = cwd, !cwd.isEmpty {
            let encoded = cwd.map { ($0 == "/" || $0 == "_" || $0 == "." || $0 == " ") ? "-" : String($0) }.joined()
            let direct = projectsDir.appendingPathComponent(encoded).appendingPathComponent("\(sid).jsonl").path
            if FileManager.default.fileExists(atPath: direct) {
                claudePathCache[sid] = direct
                return direct
            }
        }
        if let dirs = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) {
            for dir in dirs {
                let cand = dir.appendingPathComponent("\(sid).jsonl").path
                if FileManager.default.fileExists(atPath: cand) {
                    claudePathCache[sid] = cand
                    return cand
                }
            }
        }
        return nil
    }

    private static func topicCacheURL(home: URL) -> URL {
        home.appendingPathComponent("Library/Caches/AgentTaskObserver-topics.json")
    }

    private static func ensureTopicCacheLoaded(home: URL) {
        guard !topicCacheLoaded else { return }
        topicCacheLoaded = true
        if let data = try? Data(contentsOf: topicCacheURL(home: home)),
           let decoded = try? JSONDecoder().decode([String: TopicCacheEntry].self, from: data) {
            topicCache = decoded
        }
    }

    private static func saveTopicCacheLocked(home: URL) {
        if let data = try? JSONEncoder().encode(topicCache) {
            try? data.write(to: topicCacheURL(home: home), options: .atomic)
        }
    }

    private static func fnv1aHex(_ text: String) -> String {
        var h: UInt64 = 14695981039346656037
        for b in text.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return String(format: "%016llx", h)
    }

    static func cleanUserMessage(_ raw: String) -> String? {
        var s = raw
        for pattern in [
            "<pasted_content[^>]*>[\\s\\S]*?</pasted_content[^>]*>",
            "<system-reminder>[\\s\\S]*?</system-reminder>",
            "<task-notification>[\\s\\S]*?</task-notification>"
        ] {
            if let re = try? NSRegularExpression(pattern: pattern, options: []) {
                s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
            }
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        for prefix in [
            "# AGENTS.md", "<INSTRUCTIONS>", "<environment_context>", "<command-message>",
            "<local-command-", "<turn_aborted>", "This session is being continued from",
            "The user sent a new message while you were working:"
        ] {
            if s.hasPrefix(prefix) { return nil }
        }
        if s.hasPrefix("/") && !s.contains(" ") { return nil }
        if s.count > 300 {
            s = String(s.prefix(300))
        }
        return s
    }

    static func fallbackTopic(from messages: [String]) -> String? {
        for msg in messages.reversed() {
            let norm = msg.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " 。，！？!?.,~"))
            if shortAckSet.contains(norm) { continue }
            return msg.count > 60 ? String(msg.prefix(60)) + "…" : msg
        }
        guard let last = messages.last else { return nil }
        return last.count > 60 ? String(last.prefix(60)) + "…" : last
    }

    private struct Transcript {
        let path: String
        let inode: ino_t
        let size: UInt64
        let modified: timespec
        let offset: UInt64
        let messages: [String]
    }
    private static var transcripts: [String: Transcript] = [:]

    static func extractRecentUserMessages(from path: String, isCodex: Bool, sid: String, maxMessages: Int = 8) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        var sb = stat()
        guard fstat(fh.fileDescriptor, &sb) == 0, sb.st_size >= 0 else { return [] }
        let size = UInt64(sb.st_size)
        let old = transcripts[sid]
        let sameFile = old?.path == path && old?.inode == sb.st_ino
        if sameFile, let old, old.size == size,
           old.modified.tv_sec == sb.st_mtimespec.tv_sec, old.modified.tv_nsec == sb.st_mtimespec.tv_nsec {
            return old.messages
        }

        let limit: UInt64 = 4 * 1024 * 1024
        var previous: [String] = []
        var start: UInt64 = 0
        if sameFile, let old, size > old.size {
            previous = old.messages
            start = old.offset
        }
        let clipped = size - start > limit
        if clipped { start = size - limit }
        guard (try? fh.seek(toOffset: start)) != nil else { return [] }
        let bytes = Int(size - start)
        let data = bytes == 0 ? Data() : (try? fh.read(upToCount: bytes)) ?? Data()
        guard data.count == bytes else { return [] }
        // Split on bytes first. The tail may start mid-character or end mid-record.
        let first = clipped ? (data.firstIndex(of: 10).map { $0 + 1 } ?? data.endIndex) : data.startIndex
        let end = data.lastIndex(of: 10).map { $0 + 1 } ?? 0
        let offset = start + UInt64(end)
        var collected: [String] = []
        if first < end {
            let newline = Data([10])
            let user = Data(#""user""#.utf8)
            let event = Data(#""user_message""#.utf8)
            var cursor = end
            while cursor > first && collected.count < maxMessages {
                let last = cursor - 1
                cursor = data.range(of: newline, options: .backwards, in: first..<last)?.upperBound ?? first
                let lineData = data[cursor..<last]
                guard lineData.range(of: user) != nil || (isCodex && lineData.range(of: event) != nil),
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }

                var rawText: String?
                if isCodex {
                    let type = obj["type"] as? String
                    if type == "event_msg",
                       let payload = obj["payload"] as? [String: Any],
                       (payload["type"] as? String) == "user_message" {
                        rawText = payload["message"] as? String
                    } else if type == "response_item",
                              let payload = obj["payload"] as? [String: Any],
                              (payload["type"] as? String) == "message",
                              (payload["role"] as? String) == "user" {
                        if let arr = payload["content"] as? [[String: Any]] {
                            let texts = arr.compactMap { $0["text"] as? String }
                            if !texts.isEmpty { rawText = texts.joined(separator: "\n") }
                        } else if let s = payload["content"] as? String {
                            rawText = s
                        }
                    }
                } else {
                    guard (obj["type"] as? String) == "user",
                          (obj["isMeta"] as? Bool) != true,
                          let msg = obj["message"] as? [String: Any] else { continue }
                    if let s = msg["content"] as? String {
                        rawText = s
                    } else if let arr = msg["content"] as? [[String: Any]] {
                        let texts = arr.compactMap { item -> String? in
                            guard (item["type"] as? String) == "text" else { return nil }
                            return item["text"] as? String
                        }
                        if !texts.isEmpty { rawText = texts.joined(separator: "\n") }
                    }
                }
                if let rt = rawText, let cleaned = cleanUserMessage(rt) {
                    collected.append(cleaned)
                }
            }
        }
        let messages = Array((previous + collected.reversed()).suffix(maxMessages))
        transcripts[sid] = Transcript(path: path, inode: sb.st_ino, size: size, modified: sb.st_mtimespec,
                                      offset: offset, messages: messages)
        return messages
    }

    private static func loadFridayConfig(home: URL) -> (URL, [String])? {
        let url = home.appendingPathComponent(".claude/friday.json")
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = dict["api_url"] as? String,
              let endpoint = URL(string: address),
              endpoint.scheme?.lowercased() == "https",
              endpoint.host?.isEmpty == false else { return nil }
        var keys: [String] = []
        if let primary = dict["app_id"] as? String, !primary.isEmpty { keys.append(primary) }
        if let fb = dict["app_id_fallback"] as? [String] {
            keys.append(contentsOf: fb.filter { !$0.isEmpty && !keys.contains($0) })
        } else if let fb = dict["app_id_fallback"] as? String, !fb.isEmpty, !keys.contains(fb) {
            keys.append(fb)
        }
        return keys.isEmpty ? nil : (endpoint, keys)
    }

    private static func fetchTopicFromFriday(
        messages: [String],
        prevTopic: String?,
        home: URL
    ) -> String? {
        guard let (url, keys) = loadFridayConfig(home: home) else { return nil }

        let numbered = messages.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        var userPrompt = ""
        if let prev = prevTopic, !prev.isEmpty {
            userPrompt += "上一轮识别的任务主题：\(prev)\n"
        }
        userPrompt += "最近的用户消息（按时间从旧到新）：\n\(numbered)\n\n请只输出当前正在进行的最新用户任务主题（10-28字，不要引号、序号或解释）。"

        let sysPrompt = "你是会话任务主题提取器。根据按时间顺序排列的用户消息，判断用户当前正在处理的最新主任务。如果末尾消息只是对前面某个任务的追问、确认（如“确认”“按你推荐来”“为什么这样设计”）、补充或验收，请保持前面那个主任务的主题；如果用户明显开启了新任务，则输出新任务主题（尽量保留用户原话关键词，10-28字）。只输出主题本身。"
        let body: [String: Any] = [
            "model": "deepseek-v4.1-flash",
            "temperature": 0,
            "max_tokens": 512,
            "reasoning_effort": "low",
            "messages": [
                ["role": "system", "content": sysPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 12
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        for key in keys {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.httpBody = bodyData

            let sem = DispatchSemaphore(value: 0)
            var result: String?
            session.dataTask(with: req) { data, resp, _ in
                defer { sem.signal() }
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let msg = choices.first?["message"] as? [String: Any],
                      let content = msg["content"] as? String else { return }
                let cleaned = content
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \n\r\t\"'“”‘’「」"))
                if !cleaned.isEmpty { result = cleaned }
            }.resume()
            _ = sem.wait(timeout: .now() + 13)
            if let r = result { return r }
        }
        return nil
    }

    private static func resolveTaskTopic(sid: String, path: String?, isCodex: Bool, home: URL) -> String? {
        guard !sid.isEmpty, let path = path, !path.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mdate = attrs[.modificationDate] as? Date,
              let fsize = attrs[.size] as? NSNumber else { return nil }

        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        let mtime = mdate.timeIntervalSince1970
        let size = fsize.uint64Value

        topicLock.lock()
        ensureTopicCacheLoaded(home: home)
        let existing = topicCache[sid]
        if let e = existing, e.inode == inode, e.mtime == mtime && e.size == size && !e.topic.isEmpty {
            topicLock.unlock()
            return e.topic
        }
        topicLock.unlock()

        let messages = extractRecentUserMessages(from: path, isCodex: isCodex, sid: sid)
        guard !messages.isEmpty else { return existing?.topic }
        let msgHash = fnv1aHex(messages.joined(separator: "\u{1f}"))

        topicLock.lock()
        if var e = topicCache[sid], e.msgHash == msgHash && !e.topic.isEmpty {
            e.inode = inode
            e.mtime = mtime
            e.size = size
            topicCache[sid] = e
            topicLock.unlock()
            return e.topic
        }
        let fallback = fallbackTopic(from: messages)
        let immediate = existing?.topic.isEmpty == false ? existing!.topic : fallback
        let shouldDispatch = !topicInFlight.contains(sid)
        if shouldDispatch { topicInFlight.insert(sid) }
        topicLock.unlock()

        if shouldDispatch {
            let prevTopic = existing?.topic
            DispatchQueue.global(qos: .utility).async {
                let resolved = fetchTopicFromFriday(messages: messages, prevTopic: prevTopic, home: home) ?? fallback ?? ""
                topicLock.lock()
                topicInFlight.remove(sid)
                if !resolved.isEmpty {
                    topicCache[sid] = TopicCacheEntry(inode: inode, mtime: mtime, size: size, msgHash: msgHash, topic: resolved)
                    saveTopicCacheLocked(home: home)
                }
                topicLock.unlock()
            }
        }
        return immediate
    }

    static func markITermWorking(uniqueId: String) {
        guard !uniqueId.isEmpty, let it2Path = it2BinaryPath else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = runIT2(it2Path, [
                "session", "set-status", "-s", uniqueId,
                "--status", "working", "--dot-color", "#ff9500", "--text-color", "#ff9500",
                "--progress", "running", "--turn-open", "true", "--if-turn-open", "true"
            ])
        }
    }

    private static let appleScriptQueue = DispatchQueue(label: "com.local.AgentTaskObserver.applescript")

    private static func runAppleScript(_ source: String) -> String? {
        appleScriptQueue.sync {
            var error: NSDictionary?
            guard let script = NSAppleScript(source: "with timeout of 3 seconds\n" + source + "\nend timeout") else { return nil }
            let result = script.executeAndReturnError(&error)
            guard error == nil else { return nil }
            return result.stringValue ?? ""
        }
    }

    // Pre-fetch iTerm2's single-use auth cookie in-process via NSAppleScript so `it2`
    // skips spawning `/usr/bin/osascript` (which otherwise burns LaunchServices ASNs).
    private static func runIT2(_ path: String, _ args: [String]) -> String? {
        if let raw = runAppleScript(#"tell application "iTerm2" to request cookie and key for app named "it2""#) {
            let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                return runCmd(path, args, extraEnv: ["ITERM2_COOKIE": parts[0], "ITERM2_KEY": parts[1]])
            }
        }
        return runCmd(path, args)
    }

    static func runCmd(_ path: String, _ args: [String], extraEnv: [String: String]? = nil, timeout: TimeInterval = 3) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        if let extraEnv, !extraEnv.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in extraEnv { env[k] = v }
            proc.environment = env
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        do { try proc.run() } catch { return nil }
        defer {
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }

        // A child may close stdout before exiting or leave it open in a descendant.
        let deadline = DispatchTime.now() + timeout
        var fd = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16384)
        var data = Data()
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let ready = poll(&fd, 1, Int32(remaining + 1))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = read(fd.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, data.count + count <= 8 * 1024 * 1024 else { return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard exited.wait(timeout: deadline) == .success, proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

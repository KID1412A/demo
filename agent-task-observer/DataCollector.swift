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

struct ModelOption: Equatable {
    let id: String
    let label: String
    let reasoningLevels: [String]

    init(id: String, label: String, reasoningLevels: [String] = []) {
        self.id = id
        self.label = label
        self.reasoningLevels = reasoningLevels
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
    var terminalTargetId: String?
    let orphanPid: Int32?
    var approvalSession: ApprovalSession?
    var agentKind: String = ""

    var displayedState: TaskRunState { approvals.isEmpty ? state : .waiting }
    var approvals: [PendingApproval] = []
    var workingDirectory: String? = nil
}

struct DashboardSnapshot {
    let quotas: [QuotaInfo]
    let tasks: [AgentTaskItem]
    let updatedAt: Date
}

enum DataCollector {
    private static let collectionLock = NSLock()
    private static var previousTasks: [AgentTaskItem] = []

    private static let quotaDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/com.litengfei.aiusagemonitor")
    private static var fileCache: [URL: (stamp: FileStamp, value: Any)] = [:]
    private static var usedFiles: Set<URL> = []

    private struct FileStamp: Equatable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
    }

    private static func cached<T>(_ file: URL, reuseOnFailure: Bool = true, load: () -> T?) -> T? {
        usedFiles.insert(file)
        var sb = stat()
        guard stat(file.path, &sb) == 0 else { return nil }
        let stamp = FileStamp(inode: sb.st_ino, size: sb.st_size, seconds: sb.st_mtimespec.tv_sec, nanos: sb.st_mtimespec.tv_nsec)
        let old = fileCache[file]
        if old?.stamp == stamp, let value = old?.value as? T { return value }
        guard let value = load() else { return reuseOnFailure ? old?.value as? T : nil }
        fileCache[file] = (stamp, value)
        return value
    }

    private static func json(_ url: URL, reuseOnFailure: Bool = true) -> [String: Any]? {
        cached(url, reuseOnFailure: reuseOnFailure) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    static func collect(detailed: Bool = true) -> DashboardSnapshot {
        collectionLock.withLock {
            usedFiles.removeAll(keepingCapacity: true)
            let quotas = loadQuotas(in: quotaDirectory, now: Date().timeIntervalSince1970)
            if let processes = ProcessTable.capture() {
                previousTasks = loadTasks(processes: processes, detailed: detailed)
            } else {
                previousTasks = previousTasks.filter { $0.orphanPid == nil }.map(displayOnly)
            }
            fileCache = fileCache.filter { usedFiles.contains($0.key) }
            return DashboardSnapshot(quotas: quotas, tasks: previousTasks, updatedAt: Date())
        }
    }

    // Preserve visible information on a read failure without routing new approvals to stale sessions.
    private static func displayOnly(_ task: AgentTaskItem) -> AgentTaskItem {
        var item = task
        item.approvalSession = nil
        item.terminalTargetId = nil
        item.approvals = []
        item.workingDirectory = nil
        item.detail = "暂时无法核实终端，仅保留上次状态"
        return item
    }

    static let codexSyncInterruptedDetail = "状态同步中断，保留上次会话信息；远程发送和审批暂停"

    // A stale statusline registration must not split one foreground into an archived pin and
    // an unidentified live card. Carry display metadata only while the exact process and
    // terminal instance remain unchanged; never restore an action or approval route.
    static func codexDisplayOnly(_ fallback: AgentTaskItem, previousTasks: [AgentTaskItem],
                                 processStem: String, targetId: String) -> AgentTaskItem {
        guard fallback.agentKind == "codex", fallback.sessionId.isEmpty,
              fallback.terminalTargetId == nil, fallback.approvalSession == nil else { return fallback }
        let candidates = previousTasks.filter { previous in
            guard previous.agentKind == "codex", previous.terminalApp == .iterm2,
                  validHistoryKey("codex", previous.sessionId), previous.id.hasPrefix(processStem + ":") else { return false }
            let verified = previous.terminalTargetId == targetId
                && previous.approvalSession == ApprovalSession(client: .codex, id: previous.sessionId)
            let carriedDisplay = previous.id == processStem + "::"
                && previous.terminalTargetId == nil && previous.approvalSession == nil
                && previous.detail == codexSyncInterruptedDetail
            return verified || carriedDisplay
        }
        guard candidates.count == 1, let previous = candidates.first else { return fallback }
        return AgentTaskItem(
            id: fallback.id, sessionId: previous.sessionId, channel: previous.channel,
            modelName: previous.modelName, reasoningEffort: previous.reasoningEffort,
            tabLabel: fallback.tabLabel, title: previous.title, detail: codexSyncInterruptedDetail,
            state: fallback.state, terminalApp: fallback.terminalApp, terminalTargetId: nil,
            orphanPid: nil, approvalSession: nil, agentKind: "codex"
        )
    }

    // MARK: - 1. Three-Platform Quotas

    // Called under collectionLock. Reuse parsed files, but recheck age even on a compact scan.
    static func loadQuotas(in directory: URL, now: TimeInterval) -> [QuotaInfo] {
        let snapshot = json(directory.appendingPathComponent("last-snapshot.json"), reuseOnFailure: false)
        let pi = json(directory.appendingPathComponent("pi-codex-quota.json"), reuseOnFailure: false)
        func number(_ value: Any?) -> Double? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        func fresh(_ timestamp: Double?) -> Bool {
            guard let timestamp, timestamp > 0 else { return false }
            return timestamp <= now + 60 && now - timestamp < 300
        }
        let platforms = snapshot?["platforms"] as? [[String: Any]] ?? []
        let snapshotFresh = fresh(number(snapshot?["refreshed_at"]))
        return [AgentChannel.friday, .catpaw, .codex].map { channel in
            func quota(_ status: String, _ detail: String) -> QuotaInfo {
                QuotaInfo(id: channel.rawValue, channel: channel, statusText: status, detailText: detail)
            }
            let expired = quota("已过期", "暂无 5 分钟内的有效额度记录")
            if channel == .codex, fresh(number(pi?["fetched_at"])),
               let used = number(pi?["used_percent"]), (0...100).contains(used),
               let reset = number(pi?["reset_at"]), reset > now {
                let resetText = Date(timeIntervalSince1970: reset).formatted(date: .numeric, time: .shortened)
                return quota(String(format: "剩余 %.1f%%", 100 - used),
                             String(format: "Pi · 已用 %.1f%%，重置：%@", used, resetText))
            }
            guard snapshotFresh,
                  let row = platforms.first(where: { ($0["name"] as? String)?.lowercased() == channel.rawValue.lowercased() }),
                  let raw = row["quota_status"] as? String, !raw.isEmpty else { return expired }
            let detail = row["quota_detail"] as? String ?? ""
            let status = raw.replacingOccurrences(of: "已登录 · 本周期", with: "")
                            .replacingOccurrences(of: "已登录 · ", with: "")
            if status.hasPrefix("剩余") || status.contains("%") {
                guard status.hasPrefix("剩余 "), status.hasSuffix("%"),
                      let pct = Double(status.dropFirst(3).dropLast()), (0...100).contains(pct) else { return expired }
                // A newly generated snapshot can still contain an old Codex event.
                if channel == .codex && !fresh(codexRecordTime(detail, now: now)) { return expired }
            } else if channel == .codex {
                return expired
            }
            return quota(status, detail)
        }
    }

    private static func codexRecordTime(_ detail: String, now: TimeInterval) -> TimeInterval? {
        // The monitor writes local reset time (minute precision) and UTC event time.
        guard let start = detail.range(of: "重置："), let separator = detail.range(of: "；记录："),
              start.upperBound < separator.lowerBound, detail.hasSuffix(" UTC") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/M/d HH:mm"
        guard let reset = formatter.date(from: String(detail[start.upperBound..<separator.lowerBound])),
              reset.timeIntervalSince1970 > now else { return nil }
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let record = String(detail[separator.upperBound...].dropLast(4))
        return formatter.date(from: record)?.timeIntervalSince1970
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

    // Ghostty surfaces expose names and working directories, not a verified PTY.
    // Show the task by device; do not route actions using display text.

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

    static var it2BinaryPath: String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/iterm2/it2").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    struct SessionLaunch: Decodable {
        enum Agent: String, Decodable { case claude, codex, pi, opencode }
        let agentKind: Agent
        let cwd: String
        let prompt: String
        let launchITerm: Bool
        let requestID: UUID

        enum Outcome: Equatable {
            case invalid(String), needsConfirmation, unknown, created(String)
        }

        // iTerm parses the command into argv before zsh sees it. Keep all user data
        // out of both parsers and decode each value as one quoted shell argument.
        func command(directory: String, message: String) -> String {
            func argument(_ text: String) -> String {
                let encoded = Data(text.utf8).base64EncodedString()
                return #""$(/bin/echo \#(encoded) | /usr/bin/base64 -D)""#
            }
            var invocation = agentKind.rawValue
            if !message.isEmpty {
                // A leading space prevents a CLI option, subcommand or Pi @file.
                invocation += agentKind == .opencode
                    ? " --prompt=" + argument(message)
                    : " " + argument(" " + message)
            }
            return "builtin cd -- \(argument(directory)) && \(invocation)"
        }

        func start(running: Bool, execute: (String) -> String?) -> Outcome {
            let message = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard prompt.utf8.count <= 8192, !prompt.utf8.contains(0) else {
                return .invalid("首条消息不能包含空字符或超过 8 KB")
            }
            guard agentKind != .opencode || !message.isEmpty else {
                return .invalid("请填写首条消息，以便 OpenCode 建立会话")
            }
            guard cwd.utf8.count <= 4096, cwd.rangeOfCharacter(from: .controlCharacters) == nil,
                  cwd == "~" || cwd.hasPrefix("~/") || cwd.hasPrefix("/") else {
                return .invalid("请使用 Mac 绝对路径、~ 或 ~/ 开头的目录")
            }
            let directory = (cwd as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: directory) else {
                return .invalid("Mac 上的工作目录不存在或无法进入")
            }
            guard running || launchITerm else { return .needsConfirmation }
            // Bind the command at creation, never type into a possibly switched tab.
            // Login + interactive zsh loads PATH and the Codex observer function.
            let shell = command(directory: directory, message: message)
            let cmd = "/bin/zsh -lic \"\(DataCollector.appleScriptString(shell))\""
            let check = launchITerm ? "launch" : "if not running then return \"stopped\""
            let script = """
            tell application "iTerm2"
                \(check)
                set agentCommand to "\(DataCollector.appleScriptString(cmd))"
                if \(launchITerm ? "true" : "false") or (count of windows) is 0 then
                    set newWindow to (create window with default profile command agentCommand)
                    set newTerminal to first session of first tab of newWindow
                else
                    tell current window
                        set newTab to (create tab with default profile command agentCommand)
                    end tell
                    set newTerminal to first session of newTab
                end if
                return unique ID of newTerminal
            end tell
            """
            guard let result = execute(script), !result.isEmpty else { return .unknown }
            return result == "stopped" ? .needsConfirmation : .created(result)
        }
    }

    static func startSession(_ launch: SessionLaunch) -> SessionLaunch.Outcome {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").isEmpty
        return launch.start(running: running) { runAppleScript($0, timeout: 12) }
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
        // If a split/restore produced two records for a terminal or TTY, neither
        // record may acquire the foreground session until the next clean sample.
        let targets = Dictionary(grouping: itermTabs, by: \.uniqueId)
        let devices = Dictionary(grouping: itermTabs, by: { URL(fileURLWithPath: $0.tty).lastPathComponent })
        var epochs: [pid_t: String] = [:]
        let activeTabs = itermTabs.compactMap { tab -> (ITermTab, String, pid_t, String)? in
            guard let (kind, pid) = processes.agent(on: tab.tty) else { return nil }
            guard !tab.uniqueId.isEmpty, targets[tab.uniqueId]?.count == 1,
                  devices[URL(fileURLWithPath: tab.tty).lastPathComponent]?.count == 1 else { return nil }
            if kind == "codex" {
                let view = CodexRecovery.live.owns(tab.uniqueId) ? nil
                    : CodexRegistration.current(home: home, pid: pid, tty: tab.tty, target: tab.uniqueId)
                if let view, let epoch = view.epoch { epochs[pid] = "\(view.instance):\(epoch)" }
                return (tab, kind, pid, view?.sessionID ?? "")
            }
            epochs[pid] = runtimes[pid]?.epoch
            let sid = nativeSession(kind: kind, pid: pid, target: tab.uniqueId,
                                    runtime: runtimes[pid], claude: claudeSessions)
            return (tab, kind, pid, sid ?? "")
        }
        let codexIDs = activeTabs.filter { $0.1 == "codex" && !$0.3.isEmpty }.map { $0.3 }
        let codexThreads = codexIDs.isEmpty ? [:] : loadCodexThreads(home: home, ids: codexIDs)
        let openCodeIDs = (activeTabs.filter { $0.1 == "opencode" }.map { $0.3 }
            + ghosttyAgents.filter { $0.agentKind == "opencode" }.map { $0.sessionId }).filter { !$0.isEmpty }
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
            let identity = "\(itemId):\(agentKind):\(agentPID):\(processes.startedAt[agentPID] ?? 0):\(sid):\(epochs[agentPID] ?? "")"
            guard validHistoryKey(agentKind, sid), let start = processes.startedAt[agentPID],
                  processStart(agentPID) == start else {
                let fallback: AgentChannel = agentKind == "codex" ? .codex : agentKind == "pi" ? .pi : agentKind == "opencode" ? .friday : .catpaw
                let unidentified = AgentTaskItem(id: identity, sessionId: "", channel: fallback, modelName: "", reasoningEffort: "",
                    tabLabel: tabIdx.map { "Tab \($0) · \(agentKind)" } ?? targetId,
                    title: "未确认当前会话", detail: "远程操作暂停。可从全部历史会话中查找记录。",
                    state: runState, terminalApp: terminalApp, terminalTargetId: nil, orphanPid: nil, agentKind: agentKind)
                if agentKind == "codex", sid.isEmpty, let start = processes.startedAt[agentPID],
                   processStart(agentPID) == start {
                    let stem = "\(itemId):codex:\(agentPID):\(start)"
                    return codexDisplayOnly(unidentified, previousTasks: previousTasks, processStem: stem, targetId: targetId)
                }
                return unidentified
            }
            seenSessionIds.insert(sid)
            let reported = runtime?.sessionID == sid ? runtime?.cwd : nil
            let cwd = reported.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? processCwd(pid: agentPID)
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
                    id: identity, sessionId: sid,
                    channel: runtime?.piChannel ?? .pi, modelName: runtime?.model ?? "",
                    reasoningEffort: runtime?.effort ?? "", tabLabel: "Pi · \(tabLabel)",
                    title: topic, detail: detail.isEmpty ? "Pi · \(runState.rawValue)" : detail,
                    state: runState, terminalApp: terminalApp, terminalTargetId: destination, orphanPid: nil,
                    approvalSession: runtime?.sessionID == sid && !sid.isEmpty && destination != nil ? .pi(sid, pid: agentPID) : nil,
                    agentKind: "pi", workingDirectory: cwd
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
                    id: identity,
                    sessionId: sid,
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
                    agentKind: "codex", workingDirectory: cwd
                )
            } else if agentKind == "opencode" {
                let oc = opencodeById[sid]
                let channel = oc?.channel ?? .friday
                let model = oc?.model.isEmpty == false ? oc!.model : "kimi-k3.1-pro"
                let effort = oc?.effort ?? ""
                let topic = (oc?.title.isEmpty == false ? oc!.title : nil) ?? displayTitle
                let source = OpenCodeSource(pid: agentPID, backgroundPrefix: bgPrefix, statusDetail: statusDetail)
                return AgentTaskItem(
                    id: identity,
                    sessionId: sid,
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
                    agentKind: "opencode", workingDirectory: cwd ?? oc?.directory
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
                    id: identity,
                    sessionId: sid,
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
                    agentKind: "claude", workingDirectory: cwd ?? sess?.cwd
                )
            }
        }

        // A. iTerm2 tabs hosting live claude / codex agents
        let it2Path = it2BinaryPath
        let fallbackDeadline = DispatchTime.now() + 1
        for (tab, agentKind, agentPid, owner) in activeTabs {
            let sid = owner
            let (rtState, baseTitle) = readTitleRuntime(sid: agentKind == "claude" ? sid : "", tmpDir: tmpDir)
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
        if ghosttyResult != nil {
            for agent in ghosttyAgents {
                let target = agent.tty
                let state = agent.runState ?? .done
                let item = buildTerminalItem(
                    itemId: "ghostty-\(target)",
                    terminalApp: .ghostty,
                    targetId: target,
                    tabIdx: nil,
                    rawName: agent.tty,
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
                id: "bg-\(s.pid):\(processStart(s.pid) ?? 0):\(s.sessionId)",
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
                approvalSession: ApprovalSession(client: .claude, id: s.sessionId), agentKind: "claude",
                workingDirectory: processCwd(pid: s.pid) ?? s.cwd
            ))
        }

        transcripts = transcripts.filter { seenSessionIds.contains($0.key) }
        claudePathCache = claudePathCache.filter { seenSessionIds.contains($0.key) }
        return items
    }

    // A shared Codex thread may have several independent frontends, but a duplicate
    // terminal identity is not a second route. Other clients retain their own checks.
    static func uniqueApprovalSessions(in tasks: [AgentTaskItem]) -> Set<ApprovalSession> {
        let groups = Dictionary(grouping: tasks.filter { $0.approvalSession != nil }, by: { $0.approvalSession! })
        let openCode = Dictionary(grouping: tasks.filter { $0.openCode != nil }, by: \.sessionId)
        return Set(groups.compactMap { session, group in
            guard group.allSatisfy({ $0.terminalApp != .ghostty || $0.terminalTargetId != nil }) else { return nil }
            if group.count > 1 {
                guard session.client == .codex, Set(group.compactMap(\.terminalTargetId)).count == group.count,
                      Set(group.map(\.id)).count == group.count else { return nil }
            }
            if session.client == .opencode, let item = group.first, openCode[item.sessionId]?.count != 1 { return nil }
            return session
        })
    }

    static func applyingApprovals(_ pending: [PendingApproval], to tasks: [AgentTaskItem]) -> [AgentTaskItem] {
        var items = tasks
        let routable = uniqueApprovalSessions(in: items)
        var approvalsBySession = Dictionary(grouping: pending, by: \.session)
        for i in items.indices {
            items[i].approvals = []
            guard let session = items[i].approvalSession, routable.contains(session) else { continue }
            items[i].approvals = approvalsBySession.removeValue(forKey: session) ?? []
        }
        let order: [TaskRunState: Int] = [.waiting: 0, .failed: 1, .running: 2, .done: 3]
        return items.enumerated().sorted { lhs, rhs in
            let left = order[lhs.element.displayedState, default: 9]
            let right = order[rhs.element.displayedState, default: 9]
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    // MARK: - Helpers

    struct ForegroundProcess {
        let kind: String
        let pid, parent, group: pid_t
        let start: UInt64
    }

    // Collapse only verified headless descendants. A second interactive Pi is ambiguous.
    static func foregroundOwner(_ candidates: [ForegroundProcess], relays: [pid_t: ForegroundProcess],
                                verifyChild: (ForegroundProcess, ForegroundProcess) -> Bool = { _, _ in false },
                                verify: (ForegroundProcess, ForegroundProcess, ForegroundProcess) -> Bool) -> ForegroundProcess? {
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            let only = candidates[0]
            // A partially observed Pi -> mc chain is not a standalone Claude session.
            if only.kind == "claude", let mc = relays[only.parent],
               mc.group == only.group, mc.parent == mc.group { return nil }
            return only
        }
        let pis = candidates.filter { $0.kind == "pi" }
        let leaders = pis.filter { $0.group == $0.pid }
        guard leaders.count == 1, let pi = leaders.first else { return nil }
        for helper in pis where helper.pid != pi.pid {
            guard helper.parent == pi.pid, helper.group == pi.pid, helper.start > pi.start,
                  verifyChild(pi, helper) else { return nil }
        }
        for child in candidates where child.kind != "pi" {
            guard child.kind == "claude", let mc = relays[child.parent], mc.kind == "mc",
                  mc.pid == child.parent, let launcher = pis.first(where: { $0.pid == mc.parent }),
                  mc.group == pi.pid, child.group == pi.pid,
                  launcher.start < mc.start, mc.start < child.start, verify(launcher, mc, child) else { return nil }
        }
        return pi
    }

    // Match positional argv fields, not substrings in a prompt or environment.
    static func catPawArguments(_ args: [String]) -> Bool {
        guard args.count == 12, (args[0] == "-p" || args[0] == "--print"),
              args[1] == "--model", !args[2].isEmpty else { return false }
        return args.dropFirst(3).elementsEqual([
            "--no-session-persistence", "--tools", "", "--setting-sources", "",
            "--strict-mcp-config", "--disable-slash-commands", "--output-format", "stream-json"
        ])
    }

    static func piFallbackReady(pid: pid_t, home: URL) -> Bool {
        let file = AgentRuntime.directory(home: home).appendingPathComponent("fallback-\(pid)")
        return currentFile(file, pid: pid) && (try? Data(contentsOf: file)) == Data("terminal-v1".utf8)
    }

    // Deployment must not drop a live foreground just because a registration
    // is missing. Compare against the process table, not only visible cards.
    static func checkBindings() -> Bool {
        guard let processes = ProcessTable.capture() else { return false }
        let tasks = loadTasks(processes: processes, detailed: false)
        let approvals = uniqueApprovalSessions(in: tasks)
        let foreground = tasks.filter { $0.terminalApp == .iterm2 }
        let ready = foreground.filter { task in
            guard let session = task.approvalSession, approvals.contains(session),
                  let target = task.terminalTargetId, !target.isEmpty else { return false }
            return verifiedTask(in: foreground, id: task.id, target: target) != nil
        }
        let counts = processes.agents.values.reduce(into: [String:Int]()) { $0[$1.kind,default:0] += 1 }
        let verified = ready.reduce(into: [String:Int]()) { $0[$1.agentKind,default:0] += 1 }
        for kind in counts.keys.sorted() {
            print("Foreground \(kind): active=\(counts[kind]!) verified=\(verified[kind,default:0])")
        }
        guard let after = ProcessTable.capture(), after.startedAt == processes.startedAt else { return false }
        return counts == verified && ready.count == foreground.count && !counts.keys.contains("unknown")
    }

    static func checkPiClients() -> Bool {
        guard let processes = ProcessTable.capture() else { return false }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let missing = processes.piFronts.filter { !piFallbackReady(pid: $0, home: home) }
        print("Pi approval fallback: active=\(processes.piFronts.count) unverified=\(missing.count)")
        return missing.isEmpty
    }

    private struct ProcessTable {
        var piFronts = Set<pid_t>()
        var parents: [pid_t: pid_t] = [:]
        var startedAt: [pid_t: UInt64] = [:]
        var terminals: [pid_t: Set<dev_t>] = [:]
        var agents: [dev_t: (kind: String, pid: pid_t)] = [:]

        static func capture() -> ProcessTable? {
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
            let stride = MemoryLayout<kinfo_proc>.stride
            var rows = Array(repeating: kinfo_proc(), count: size / stride + 128)
            size = rows.count * stride
            guard rows.withUnsafeMutableBytes({ sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
            var table = ProcessTable()
            var candidates: [dev_t: [ForegroundProcess]] = [:]
            var relays: [pid_t: ForegroundProcess] = [:]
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
                if fg && name == "pi" { table.piFronts.insert(proc.p_pid) }
                guard fg, ["claude", "claude.exe", "codex", "opencode", "pi", "mc"].contains(name) else { continue }
                let start = UInt64(proc.p_starttime.tv_sec) * 1_000_000 + UInt64(proc.p_starttime.tv_usec)
                let entry = ForegroundProcess(kind: name == "claude.exe" ? "claude" : name,
                                              pid: proc.p_pid, parent: info.e_ppid, group: info.e_pgid, start: start)
                if name == "mc" { relays[entry.pid] = entry; continue }
                table.startedAt[entry.pid] = start
                candidates[dev, default: []].append(entry)
            }
            for (dev, group) in candidates {
                let owner = foregroundOwner(group, relays: relays, verifyChild: { leader, helper in
                    verifiedPiChild(leader, helper, dev: dev)
                }) { launcher, mc, child in
                    verifiedHelper(launcher, mc, child, dev: dev)
                }
                if let owner, owner.kind == "pi" {
                    for helper in group where helper.kind == "pi" && helper.pid != owner.pid {
                        table.piFronts.remove(helper.pid)
                    }
                }
                table.agents[dev] = owner.map { ($0.kind, $0.pid) } ?? ("unknown", 0)
            }
            return table
        }

        static func processArgs(_ pid: pid_t) -> (argc: Int, bytes: ArraySlice<UInt8>)? {
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1_048_576 else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard bytes.withUnsafeMutableBytes({ sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }) == 0,
                  size > 4 else { return nil }
            let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            let path = bytes.prefix(size).dropFirst(MemoryLayout<Int32>.size)
            return (Int(argc), path.drop(while: { $0 != 0 }).drop(while: { $0 == 0 }))
        }

        private static func isPiProcess(_ pid: pid_t) -> Bool {
            processArgs(pid)?.bytes.starts(with: [112, 105, 0]) == true
        }

        private static func sameFront(_ entry: ForegroundProcess, dev: dev_t) -> Bool {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            return proc_pidinfo(entry.pid, PROC_PIDTBSDINFO, 0, &info, size) == size &&
                info.pbi_status != UInt32(SZOMB) && info.pbi_ppid == entry.parent &&
                info.e_tdev == UInt32(bitPattern: dev) && info.pbi_pgid == entry.group && info.e_tpgid == entry.group &&
                info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec == entry.start
        }

        private static func characterDevice(_ pid: pid_t, _ fd: Int32, _ device: dev_t) -> Bool {
            var v = vnode_fdinfowithpath()
            let length = Int32(MemoryLayout.size(ofValue: v))
            return proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &v, length) == length &&
                v.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFCHR &&
                v.pvip.vip_vi.vi_stat.vst_rdev == UInt32(bitPattern: device)
        }

        private static func unixSocket(_ pid: pid_t, _ fd: Int32) -> Bool {
            var s = socket_fdinfo()
            let size = Int32(MemoryLayout.size(ofValue: s))
            return proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &s, size) == size && s.psi.soi_family == AF_UNIX
        }

        // Pi's subagent uses spawn(..., stdio: ["ignore","pipe","pipe"]).
        // process.title overwrites argv, so arguments alone cannot establish this relationship.
        private static func verifiedPiChild(_ leader: ForegroundProcess, _ child: ForegroundProcess, dev: dev_t) -> Bool {
            var parentPath = [UInt8](repeating: 0, count: 4096)
            var childPath = parentPath
            var null = stat()
            let n = proc_pidpath(leader.pid, &parentPath, UInt32(parentPath.count))
            guard n > 0, proc_pidpath(child.pid, &childPath, UInt32(childPath.count)) == n,
                  parentPath.prefix(Int(n)).elementsEqual(childPath.prefix(Int(n))),
                  isPiProcess(leader.pid), isPiProcess(child.pid),
                  stat("/dev/null", &null) == 0, characterDevice(child.pid, 0, null.st_rdev),
                  unixSocket(child.pid, 1), unixSocket(child.pid, 2),
                  (0...2).allSatisfy({ characterDevice(leader.pid, Int32($0), dev) }) else { return false }
            return sameFront(leader, dev: dev) && sameFront(child, dev: dev)
        }

        // Only the known CatPaw launcher is eligible; never infer ownership from a PID ordering.
        private static func verifiedHelper(_ pi: ForegroundProcess, _ mc: ForegroundProcess,
                                           _ child: ForegroundProcess, dev: dev_t) -> Bool {
            var path = [UInt8](repeating: 0, count: 4096)
            let n = proc_pidpath(mc.pid, &path, UInt32(path.count))
            guard n > 0, path.prefix(Int(n)).elementsEqual("/usr/local/bin/mc".utf8),
                  let raw = processArgs(child.pid), raw.argc >= 13 else { return false }
            // Stop before the system prompt; preserve empty option values.
            let argv = raw.bytes.split(separator: 0, maxSplits: 13, omittingEmptySubsequences: false)
            guard argv.count == 14, catPawArguments(argv.dropFirst().prefix(12).map { String(decoding: $0, as: UTF8.self) }) else { return false }

            for fd: Int32 in 0...2 {
                // Headless Pi launchers were verified against their own leader above.
                if pi.group == pi.pid && !characterDevice(pi.pid, fd, dev) { return false }
                guard unixSocket(mc.pid, fd), unixSocket(child.pid, fd) else { return false }
            }
            return [pi, mc, child].allSatisfy { sameFront($0, dev: dev) }
        }

        func agent(on tty: String) -> (String, pid_t)? {
            let name = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
            var device = stat()
            guard name.hasPrefix("tty"), !name.contains("/"), stat("/dev/" + name, &device) == 0,
                  let agent = agents[device.st_rdev] else { return nil }
            return agent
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
            let sid = nativeSession(kind: agentKind, pid: agentPid, target: "-", runtime: nil, claude: claudeSessions) ?? ""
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

    static func it2List(_ it2: String, _ entity: String) -> [[String: Any]]? {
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

    static func buildITermSendArgs(sessionId: String, text: String, bracketedPaste: Bool = false) -> [[String]] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionId.isEmpty, !normalized.isEmpty else { return [] }
        let payload = bracketedPaste ? "\u{1B}[200~\(normalized)\u{1B}[201~" : normalized
        return [
            ["session", "send", "--session", sessionId, "--", payload],
            ["session", "send", "--session", sessionId, "--", "\r"]
        ]
    }

    // Never reuse a card for another process/session, even if the iTerm identifier survived.
    static func currentTask(id: String, target: String? = nil, kind: String? = nil, sid: String? = nil) -> AgentTaskItem? {
        verifiedTask(in: collect(detailed: false).tasks, id: id, target: target, kind: kind, sid: sid)
    }

    static func verifiedTask(in tasks: [AgentTaskItem], id: String, target: String? = nil,
                             kind: String? = nil, sid: String? = nil) -> AgentTaskItem? {
        guard let task = tasks.first(where: { $0.id == id }),
              !task.sessionId.isEmpty, task.terminalTargetId != nil,
              target == nil || task.terminalTargetId == target,
              kind == nil || task.agentKind == kind, sid == nil || task.sessionId == sid,
              tasks.filter({ $0.terminalTargetId == task.terminalTargetId && $0.terminalApp == task.terminalApp }).count == 1 else { return nil }
        return task
    }

    static func sendToITermSession(uniqueId: String, taskID: String, text: String, bracketedPaste: Bool = false, completion: @escaping @Sendable (TerminalSendResult) -> Void) {
        sendCommandsToITermSession(uniqueId: uniqueId, taskID: taskID, commands: [text], bracketedPaste: bracketedPaste, completion: completion)
    }

    static func sendCommandsToITermSession(uniqueId: String, taskID: String, commands: [String], bracketedPaste: Bool = false, completion: @escaping @Sendable (TerminalSendResult) -> Void) {
        let batches = commands.map { buildITermSendArgs(sessionId: uniqueId, text: $0, bracketedPaste: bracketedPaste) }
        guard !batches.isEmpty, batches.allSatisfy({ $0.count == 2 }) else {
            completion(.failed("消息内容为空"))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").isEmpty else {
                completion(.failed("iTerm2 未运行"))
                return
            }
            guard let it2 = it2BinaryPath else {
                completion(.failed("无法安全确认发送目标：it2 不可用"))
                return
            }
            guard CodexRecovery.live.beginSend(uniqueId) else {
                completion(.failed("正在核验终端，未发送"))
                return
            }
            defer { CodexRecovery.live.endSend(uniqueId) }
            for (index, payloads) in batches.enumerated() {
                if index > 0 {
                    Thread.sleep(forTimeInterval: 0.35)
                }
                guard currentTask(id: taskID, target: uniqueId) != nil else {
                    completion(.failed("会话已切换或未绑定，未发送"))
                    return
                }
                guard runIT2(it2, payloads[0]) != nil else {
                    completion(.failed("写入结果未知，请检查终端；未自动重发"))
                    return
                }
                Thread.sleep(forTimeInterval: 0.30)
                guard currentTask(id: taskID, target: uniqueId) != nil,
                      runIT2(it2, payloads[1]) != nil else {
                    completion(.failed("文字可能已写入，但无法确认提交，请检查终端"))
                    return
                }
            }
            completion(.sent)
        }
    }

    // MARK: - Recent Agent Replies (Claude / Codex / OpenCode / Pi)

    static func loadRecentAgentReplies(agentKind: String, sessionId: String, limit: Int = 3,
                                       completion: @escaping @Sendable ([String]) -> Void) {
        guard validHistoryKey(agentKind.lowercased(), sessionId), limit > 0 else {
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
                replies = codexHistory(home: home, sessionId: sessionId, limit: limit, repliesOnly: true)
                    .messages.reversed().map(\.text)
            case "pi":
                let path = findPiTranscript(sid: sessionId, home: home)
                replies = path.map { extractRecentAssistantReplies(fromJSONL: $0, kind: "pi", limit: limit) } ?? []
            default:
                let path = collectionLock.withLock { findClaudeTranscript(sid: sessionId, cwd: nil, home: home) }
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

    // Read-only catalog. No dependency on terminal snapshots, runtime leases or approval state.
    struct HistoryEntry: Identifiable, Equatable, Sendable {
        let kind: String
        let sessionId: String
        let project: String
        let title: String
        let updated: Int64 // Unix milliseconds
        let archived: Bool
        var id: String { kind + ":" + sessionId }

        func matches(kind filter: String, query: String, since: Int64) -> Bool {
            (filter.isEmpty || kind == filter) && updated >= since &&
                (query.isEmpty || [project, title, sessionId].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    static func validHistoryKey(_ kind: String, _ id: String) -> Bool {
        ["pi", "claude", "opencode", "codex"].contains(kind) && !id.isEmpty &&
            id.utf8.count <= 256 && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
    }

    private static let historyQueue = DispatchQueue(label: "observer.history-index", qos: .utility)
    static func loadHistoryIndex(_ completion: @escaping @Sendable ([HistoryEntry]) -> Void) {
        historyQueue.async { completion(historyIndex(home: FileManager.default.homeDirectoryForCurrentUser)) }
    }

    static func historyIndex(home: URL, onFile: ((String, URL) -> Void)? = nil) -> [HistoryEntry] {
        var entries: [HistoryEntry] = []
        func append(_ kind: String, _ sid: String, _ cwd: String, _ label: String, _ updated: Int64, _ archived: Bool = false) {
            guard validHistoryKey(kind, sid) else { return }
            let title = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let project = cwd.hasPrefix(home.path + "/") ? "~" + cwd.dropFirst(home.path.count) : cwd
            entries.append(HistoryEntry(kind: kind, sessionId: sid, project: project,
                title: title.isEmpty ? "\(kind) · \(sid.prefix(8))" : String(title.prefix(100)),
                updated: updated, archived: archived))
        }
        // Legacy interactive rows can have NULL thread_source and has_user_event=0.
        let codex = home.appendingPathComponent(".codex/state_5.sqlite")
        let codexSQL = """
            SELECT id, cwd, COALESCE(NULLIF(TRIM(name),''), title, ''), updated_at, archived
            FROM threads WHERE (thread_source IS NULL OR thread_source IN ('user','voice_chat','realtime_voice'))
            AND source IN ('cli','vscode','appServer','app_server') AND agent_role IS NULL
            AND attached_thread_parent_id IS NULL
            """
        for row in SessionDatabase().rows(at: codex, sql: codexSQL) where row.count == 5 {
            append("codex", row[0], row[1], row[2], (Int64(row[3]) ?? 0) * 1000, row[4] == "1")
        }
        let opencode = home.appendingPathComponent(".local/share/opencode/opencode.db")
        let ocSQL = """
            SELECT id, directory, title, time_updated, time_archived IS NOT NULL
            FROM session_v2 WHERE parent_id IS NULL
            """
        for row in SessionDatabase().rows(at: opencode, sql: ocSQL) where row.count == 5 {
            append("opencode", row[0], row[1], row[2], Int64(row[3]) ?? 0, row[4] == "1")
        }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .contentModificationDateKey]
        for (kind, folder) in [("pi", ".pi/agent/sessions"), ("claude", ".claude/projects")] {
            let root = home.appendingPathComponent(folder)
            // Only project-level transcripts, never nested subagents or linked directories.
            for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? [] {
                guard let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      info.isDirectory == true, info.isSymbolicLink == false else { continue }
                for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []
                    where file.pathExtension == "jsonl" {
                    guard let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
                          info.isSymbolicLink == false, let modified = info.contentModificationDate,
                          let header = historyHeader(file, kind: kind) else { continue }
                    onFile?(kind + ":" + header.id, file)
                    append(kind, header.id, header.cwd.isEmpty ? dir.lastPathComponent : header.cwd,
                           header.title, Int64(modified.timeIntervalSince1970 * 1000))
                }
            }
        }
        // Never choose a different transcript for the same ID by file enumeration order.
        let counts = Dictionary(grouping: entries, by: \.id)
        return entries.filter { counts[$0.id]?.count == 1 }.sorted {
            $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }
    }

    // 32 KiB is an I/O chunk, not a JSON record boundary. Keep at most one
    // incomplete record, skip pathological lines whole and resume at the next LF.
    private static func readHeaderLines(_ handle: FileHandle, visit: (Data) -> Bool) throws {
        var pending = Data()
        var oversized = false
        var remaining = 24
        while remaining > 0 {
            guard let data = try handle.read(upToCount: 32768), !data.isEmpty else {
                if !oversized && !pending.isEmpty { _ = visit(pending) }
                return
            }
            var start = data.startIndex
            while start < data.endIndex {
                let end = data[start...].firstIndex(of: 10) ?? data.endIndex
                if !oversized {
                    if pending.count + (end - start) > 8 * 1024 * 1024 {
                        oversized = true
                        pending.removeAll()
                    } else {
                        pending.append(contentsOf: data[start..<end])
                    }
                }
                if end == data.endIndex { break }
                if !pending.isEmpty || oversized {
                    remaining -= 1
                    if !oversized && !visit(pending) { return }
                    if remaining == 0 { return }
                }
                pending.removeAll(keepingCapacity: true)
                oversized = false
                start = end + 1
            }
        }
    }

    private static func historyHeader(_ file: URL, kind: String) -> (id: String, cwd: String, title: String)? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let stem = file.deletingPathExtension().lastPathComponent
        var sid = "", project = "", title = ""
        var reject = false
        do {
            try readHeaderLines(handle) { line in
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return true }
                let type = obj["type"] as? String
                if obj["isSidechain"] as? Bool == true || obj["isSubagent"] as? Bool == true {
                    reject = true
                    return false
                }
                if kind == "pi" {
                    if type == "session", let id = obj["id"] as? String {
                        guard stem == id || stem.hasSuffix("_" + id) else { reject = true; return false }
                        sid = id
                    }
                    if type == "session_info" { title = obj["name"] as? String ?? title }
                } else {
                    if let id = obj["sessionId"] as? String, id == stem { sid = id }
                    if type == "custom-title" { title = obj["customTitle"] as? String ?? title }
                    if type == "ai-title", title.isEmpty { title = obj["aiTitle"] as? String ?? title }
                }
                if project.isEmpty { project = obj["cwd"] as? String ?? "" }
                return true
            }
        } catch { return nil }
        guard !reject, !sid.isEmpty else { return nil }
        return (sid, project, title)
    }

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
        guard validHistoryKey(agentKind.lowercased(), sessionId) else {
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
                page = codexHistory(home: home, sessionId: sessionId, before: safeBefore, limit: safeLimit)
            case "pi":
                let path = findPiTranscript(sid: sessionId, home: home)
                page = path.map { extractJSONLSessionHistory(from: $0, kind: "pi", before: safeBefore, limit: safeLimit) }
                    ?? SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
            default:
                let path = collectionLock.withLock { findClaudeTranscript(sid: sessionId, cwd: nil, home: home) }
                page = path.map { extractJSONLSessionHistory(from: $0, kind: "claude", before: safeBefore, limit: safeLimit) }
                    ?? SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
            }
            completion(page)
        }
    }

    // Read one source for the whole page. In paginated mode the original rollout
    // may have been removed. Never append its messages to the SQLite projection.
    static func codexHistory(home: URL, sessionId: String, before: Int = 0,
                             limit: Int = 12, repliesOnly: Bool = false) -> SessionHistoryPage {
        let offset = max(0, before)
        let count = min(max(1, limit), 40)
        let empty = SessionHistoryPage(messages: [], nextBefore: offset, hasMore: false)
        guard validHistoryKey("codex", sessionId) else { return empty }
        let dir = home.appendingPathComponent(".codex")
        let index = dir.appendingPathComponent("state_5.sqlite")
        let db = SessionDatabase()
        var row = db.rows(at: index, sql: "SELECT rollout_path, history_mode FROM threads WHERE id=?", ids: [sessionId]).first
        if row == nil {
            // Older releases do not have history_mode.
            row = db.rows(at: index, sql: "SELECT rollout_path, '' FROM threads WHERE id=?", ids: [sessionId]).first
        }
        guard let row, row.count == 2 else { return empty }
        if row[1] == "paginated" || row[0].isEmpty || !FileManager.default.fileExists(atPath: row[0]),
           let page = codexPage(at: dir.appendingPathComponent("thread_history_1.sqlite"),
                                sessionId: sessionId, offset: offset, count: count, repliesOnly: repliesOnly) {
            return page
        }
        guard !row[0].isEmpty else { return empty }
        if repliesOnly {
            let latest = extractRecentAssistantReplies(fromJSONL: row[0], kind: "codex", limit: count)
            return SessionHistoryPage(messages: latest.reversed().map { .init(role: "assistant", text: $0) },
                                      nextBefore: latest.count, hasMore: false)
        }
        return extractJSONLSessionHistory(from: row[0], kind: "codex", before: offset, limit: count)
    }

    // nil means there is no usable projection. An exhausted page is a valid
    // (non-nil) result, not permission to start reading from another source.
    private static func codexPage(at url: URL, sessionId: String, offset: Int,
                                  count: Int, repliesOnly: Bool) -> SessionHistoryPage? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 50)
        let types = repliesOnly ? "item_type = 'agentMessage'" : "item_type IN ('userMessage','agentMessage')"
        let sql = """
            SELECT item_type, item_json FROM thread_items
            WHERE thread_id = ? AND \(types) ORDER BY rollout_ordinal DESC
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_bind_text(stmt, 1, sessionId, -1, transient) == SQLITE_OK else { return nil }
        var skipped = 0
        var messages: [SessionHistoryMessage] = []
        var more = false
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            guard let typePtr = sqlite3_column_text(stmt, 0),
                  let bytes = sqlite3_column_blob(stmt, 1) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
            let type = String(cString: typePtr)
            guard let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  item["type"] as? String == type else { continue }
            let text: String
            if type == "userMessage" {
                let parts = item["content"] as? [[String: Any]] ?? []
                let raw = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                    .joined(separator: "\n")
                text = cleanUserMessage(raw) ?? ""
            } else {
                text = formatReplyPreview(item["text"] as? String ?? "", maxChars: repliesOnly ? 600 : 8000)
            }
            guard !text.isEmpty else { continue }
            if skipped < offset { skipped += 1; continue }
            if messages.count == count { more = true; break }
            messages.append(.init(role: type == "userMessage" ? "user" : "assistant", text: text))
        }
        guard skipped > 0 || !messages.isEmpty else { return nil }
        return SessionHistoryPage(messages: messages.reversed(), nextBefore: offset + messages.count, hasMore: more)
    }

    static func extractJSONLSessionHistory(from path: String, kind: String, before: Int = 0, limit: Int = 12,
                                            review: ((String, SessionHistoryMessage) -> Void)? = nil) -> SessionHistoryPage {
        let safeBefore = max(0, before)
        let safeLimit = min(max(1, limit), 40)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }
        let lines = data.split(separator: 10)
        guard safeBefore <= lines.count else {
            return SessionHistoryPage(messages: [], nextBefore: safeBefore, hasMore: false)
        }
        let needed = safeBefore + safeLimit + 1 // +1 to detect hasMore accurately
        var newestFirst: [SessionHistoryMessage] = []
        var seenClaudeAssistantIDs = Set<String>()

        for line in lines.reversed() {
            if review != nil && Task.isCancelled { break }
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
            if let review {
                review(obj["timestamp"] as? String ?? "", msg)
                continue
            }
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

    // MARK: - Model switching

    // Builds the command(s) typed into an idle iTerm2 session; model names come from modelCatalog.
    static func modelSwitchCommand(agentKind: String, model: String) -> String? {
        modelSwitchCommands(agentKind: agentKind, model: model, reasoning: nil)?.first
    }

    static func modelSwitchCommands(agentKind: String, model: String, reasoning: String? = nil) -> [String]? {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/[]")
        guard !name.isEmpty, name.count <= 120, name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }

        let effort: String?
        if let raw = reasoning?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let effortAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
            guard raw.count <= 32, raw.unicodeScalars.allSatisfy({ effortAllowed.contains($0) }) else { return nil }
            effort = raw
        } else {
            effort = nil
        }

        switch agentKind.lowercased() {
        case "pi":
            // Pi expects provider/model so the name cannot resolve to another provider.
            guard name.contains("/") else { return nil }
            return effort.map { ["/model \(name)", "/thinking \($0)"] } ?? ["/model \(name)"]
        case "codex":
            return effort.map { ["/model \(name) --reasoning=\($0)"] } ?? ["/model \(name)"]
        case "claude":
            return effort.map { ["/model \(name)", "/effort \($0)"] } ?? ["/model \(name)"]
        default:
            return nil
        }
    }

    static func piSkipThinkingMarkerURL(sessionId: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        guard !sessionId.isEmpty, sessionId.utf8.count <= 256,
              sessionId.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        return AgentRuntime.directory(home: home).appendingPathComponent("pi-skip-thinking-\(sessionId).json")
    }

    static func markPiSkipThinkingPrompt(sessionId: String, model: String, ttlSeconds: TimeInterval = 5,
                                         now: Date = Date(), home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard let url = piSkipThinkingMarkerURL(sessionId: sessionId, home: home) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload: [String: Any] = [
            "model": model,
            "expiresAt": Int64((now.timeIntervalSince1970 + ttlSeconds) * 1000),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func clearPiSkipThinkingPrompt(sessionId: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard let url = piSkipThinkingMarkerURL(sessionId: sessionId, home: home) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func modelCatalog(agentKind: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [ModelOption] {
        switch agentKind.lowercased() {
        case "claude": return claudeModelCatalog(home: home)
        case "codex": return codexModelCatalog(home: home)
        case "pi": return piModelCatalog(home: home)
        default: return []
        }
    }

    // These loaders run on the web queue, so they read files directly instead of the collectionLock cache.
    private static func readJSONFile(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func dedupModels(_ options: [ModelOption]) -> [ModelOption] {
        var result: [ModelOption] = []
        var indexByID: [String: Int] = [:]
        for option in options where !option.id.isEmpty {
            if let existing = indexByID[option.id] {
                if result[existing].reasoningLevels.isEmpty && !option.reasoningLevels.isEmpty {
                    result[existing] = ModelOption(id: result[existing].id, label: result[existing].label, reasoningLevels: option.reasoningLevels)
                }
            } else {
                indexByID[option.id] = result.count
                result.append(option)
            }
        }
        return result
    }

    private static let claudeDefaultReasoningLevels = ["low", "medium", "high", "max"]
    private static let piExtendedThinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    private static let catpawDefaultReasoningLevels = ["low", "medium", "high", "xhigh", "max"]

    private static func piReasoningLevels(for item: [String: Any]) -> [String] {
        guard (item["reasoning"] as? Bool) == true else { return [] }
        let map = item["thinkingLevelMap"] as? [String: Any]
        let levels = piExtendedThinkingLevels.filter { level in
            if let map, let mapped = map[level] {
                return !(mapped is NSNull)
            }
            if level == "xhigh" || level == "max" {
                return false
            }
            return true
        }
        return levels.count > 1 ? levels : []
    }

    private static func claudeModelCatalog(home: URL) -> [ModelOption] {
        var options: [ModelOption] = []
        if let dict = readJSONFile(home.appendingPathComponent(".claude/settings.json")) {
            if let picker = dict["modelPicker"] as? [String: Any], let list = picker["options"] as? [[String: Any]] {
                for item in list {
                    guard let model = item["model"] as? String, !model.isEmpty else { continue }
                    let name = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? model
                    options.append(ModelOption(id: model, label: name, reasoningLevels: claudeDefaultReasoningLevels))
                }
            }
            if let current = dict["model"] as? String, !current.isEmpty {
                options.append(ModelOption(id: current, label: current, reasoningLevels: claudeDefaultReasoningLevels))
            }
        }
        return dedupModels(options)
    }

    private static func codexModelCatalog(home: URL) -> [ModelOption] {
        guard let dict = readJSONFile(home.appendingPathComponent(".codex/models_cache.json")),
              let models = dict["models"] as? [[String: Any]] else { return [] }
        let sorted = models.sorted {
            ($0["priority"] as? Int ?? Int.max) < ($1["priority"] as? Int ?? Int.max)
        }
        var options: [ModelOption] = []
        for item in sorted {
            let visibility = (item["visibility"] as? String) ?? "list"
            guard visibility == "list",
                  let slug = (item["slug"] as? String) ?? (item["id"] as? String),
                  !slug.isEmpty else { continue }
            let name = (item["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? slug
            var levels: [String] = []
            if let rawLevels = item["supported_reasoning_levels"] as? [Any] {
                for entry in rawLevels {
                    if let s = entry as? String, !s.isEmpty {
                        levels.append(s)
                    } else if let obj = entry as? [String: Any], let s = obj["effort"] as? String, !s.isEmpty {
                        levels.append(s)
                    }
                }
            }
            options.append(ModelOption(id: slug, label: name, reasoningLevels: levels))
        }
        return dedupModels(options)
    }

    private static func piModelCatalog(home: URL) -> [ModelOption] {
        var options: [ModelOption] = []
        if let dict = readJSONFile(home.appendingPathComponent(".pi/agent/models.json")),
           let providers = dict["providers"] as? [String: Any] {
            for provider in providers.keys.sorted() {
                guard let cfg = providers[provider] as? [String: Any] else { continue }
                if let list = cfg["models"] as? [[String: Any]] {
                    for item in list {
                        guard let id = item["id"] as? String, !id.isEmpty else { continue }
                        let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                        options.append(ModelOption(id: "\(provider)/\(id)", label: "\(provider) · \(name)",
                                                   reasoningLevels: piReasoningLevels(for: item)))
                    }
                }
                if let overrides = cfg["modelOverrides"] as? [String: Any] {
                    for id in overrides.keys.sorted() {
                        options.append(ModelOption(id: "\(provider)/\(id)", label: "\(provider) · \(id)"))
                    }
                }
            }
        }
        if let dict = readJSONFile(home.appendingPathComponent(".pi/agent/models-store.json")) {
            for provider in dict.keys.sorted() {
                guard let cfg = dict[provider] as? [String: Any], let list = cfg["models"] as? [[String: Any]] else { continue }
                for item in list {
                    guard let id = item["id"] as? String, !id.isEmpty else { continue }
                    let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                    options.append(ModelOption(id: "\(provider)/\(id)", label: "\(provider) · \(name)",
                                               reasoningLevels: piReasoningLevels(for: item)))
                }
            }
        }
        if let text = try? String(contentsOf: home.appendingPathComponent(".pi/agent/extensions/catpaw.ts"), encoding: .utf8) {
            for id in catpawModelIDs(in: text) {
                options.append(ModelOption(id: "catpaw/\(id)", label: "catpaw · \(id)",
                                           reasoningLevels: catpawDefaultReasoningLevels))
            }
        }
        return dedupModels(options)
    }

    private static func catpawModelIDs(in text: String) -> [String] {
        guard let start = text.range(of: "const ids = ["),
              let end = text.range(of: "];", range: start.upperBound..<text.endIndex) else { return [] }
        var ids: [String] = []
        var rest = text[start.upperBound..<end.lowerBound]
        while let open = rest.firstIndex(of: "\""),
              let close = rest[rest.index(after: open)...].firstIndex(of: "\"") {
            let id = String(rest[rest.index(after: open)..<close])
            if !id.isEmpty, id.count <= 80 { ids.append(id) }
            rest = rest[rest.index(after: close)...]
        }
        return ids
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
            if let path = runtime.cwd, path.hasPrefix("/") { tasks[index].workingDirectory = path }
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

    struct PiChange {
        let pid: pid_t
        let runtime: AgentRuntime?

        // A new process, session, epoch or terminal needs a full scan to verify terminal ownership.
        func apply(to tasks: inout [AgentTaskItem]) -> Bool {
            guard let runtime, runtime.version == 2,
                  !runtime.sessionID.isEmpty,
                  let epoch = runtime.epoch, validID(epoch),
                  let terminalID = runtime.terminalID, !terminalID.isEmpty,
                  let index = tasks.firstIndex(where: {
                      $0.agentKind == "pi"
                          && $0.approvalSession == .pi(runtime.sessionID, pid: pid)
                          && $0.terminalTargetId == terminalID
                          && $0.id.hasSuffix(":\(epoch)")
                  }) else { return false }
            let name = runtime.title ?? ""
            let summary = runtime.summary ?? ""
            let current = tasks[index]
            let topic = !name.isEmpty ? name : (!summary.isEmpty ? summary : current.title)
            let rawDetail = !name.isEmpty && !summary.isEmpty ? summary : (runtime.cwd ?? current.detail)
            let detail = rawDetail.isEmpty ? "Pi · \(runtime.taskState.rawValue)" : rawDetail
            tasks[index] = AgentTaskItem(
                id: current.id,
                sessionId: current.sessionId,
                channel: runtime.piChannel,
                modelName: runtime.model ?? current.modelName,
                reasoningEffort: runtime.effort ?? current.reasoningEffort,
                tabLabel: current.tabLabel,
                title: topic,
                detail: detail,
                state: runtime.taskState,
                openCode: current.openCode,
                terminalApp: current.terminalApp,
                terminalTargetId: current.terminalTargetId,
                orphanPid: current.orphanPid,
                approvalSession: current.approvalSession,
                agentKind: current.agentKind,
                approvals: current.approvals,
                workingDirectory: runtime.cwd ?? current.workingDirectory
            )
            return true
        }
    }

    // Observe Pi's atomic pi-<pid>.json updates independently so OpenCodeWatcher semantics stay intact.
    final class PiWatcher {
        private let source: DispatchSourceFileSystemObject
        private var previous: [pid_t: AgentRuntime]
        var isCancelled: Bool { source.isCancelled }

        init?(home: URL, onChange: @escaping @Sendable (PiChange) -> Void) {
            let folder = AgentRuntime.directory(home: home)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let fd = open(folder.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke],
                                                               queue: DispatchQueue(label: "observer.pi", qos: .userInitiated))
            previous = Self.read(home: home) ?? [:]
            let update = { [weak self] in
                guard let self, let next = Self.read(home: home) else { return }
                for pid in Set(self.previous.keys).union(next.keys) where self.previous[pid] != next[pid] {
                    onChange(PiChange(pid: pid, runtime: next[pid]))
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
            for name in names where name.hasPrefix("pi-") && name.hasSuffix(".json") {
                guard let pid = pid_t(name.dropFirst(3).dropLast(5)), pid > 0 else { continue }
                result[pid] = AgentRuntime.read(pid: pid, home: home, pi: true)
            }
            return result
        }
    }

    // Fast-path binding verification for already-matched Pi sessions: checks process
    // start time and live pi-<pid>.json identity (sessionID, epoch, terminalID) without
    // spawning iTerm2/AppleScript full scans. Fails closed on any mismatch.
    static func verifyLivePiBinding(
        expectedIDs: Set<String>,
        session: ApprovalSession,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        guard session.client == .pi else { return false }
        for identity in expectedIDs {
            let parts = identity.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 6,
                  parts[0].hasPrefix("iterm-"),
                  parts[1] == "pi",
                  let pid = pid_t(parts[2]), pid > 1,
                  let start = UInt64(parts[3]), start > 0 else { continue }
            let targetID = String(parts[0].dropFirst("iterm-".count))
            let sid = String(parts[4])
            let epoch = String(parts[5])
            guard !targetID.isEmpty, validID(sid), validID(epoch),
                  session == .pi(sid, pid: pid) else { continue }
            guard processStart(pid) == start,
                  let runtime = AgentRuntime.read(pid: pid, home: home, pi: true),
                  runtime.version == 2,
                  runtime.sessionID == sid,
                  runtime.epoch == epoch,
                  runtime.terminalID == targetID else { continue }
            return true
        }
        return false
    }

    static func currentFile(_ file: URL, pid: pid_t, maxAge: TimeInterval? = nil) -> Bool {
        var sb = stat()
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout.size(ofValue: info))
        guard lstat(file.path, &sb) == 0, sb.st_mode & S_IFMT == S_IFREG, sb.st_uid == geteuid(),
              sb.st_size <= 4096, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
              info.pbi_status != UInt32(SZOMB) else { return false }
        if let maxAge {
            let age = Date().timeIntervalSince1970 - Double(sb.st_mtimespec.tv_sec)
                - Double(sb.st_mtimespec.tv_nsec) / 1_000_000_000
            guard age >= -1, age <= maxAge else { return false }
        }
        return (sb.st_mtimespec.tv_sec, sb.st_mtimespec.tv_nsec / 1000) >= (Int(info.pbi_start_tvsec), Int(info.pbi_start_tvusec))
    }

    struct AgentRuntime: Decodable, Equatable {
        enum State: String, Decodable { case waiting, running, done, idle, error }
        let sessionID: String
        let version: Int?
        let terminalID, epoch: String?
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
                  runtime.version == nil || (runtime.version == 2 && validID(runtime.epoch ?? "") && currentFile(file, pid: pid, maxAge: 60)),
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

    static func recoveryFront(_ lease: CodexRegistration, start: UInt64) -> Bool {
        guard let owner = ProcessTable.capture()?.agent(on: lease.tty),
              owner.0 == "codex", owner.1 == lease.pid,
              let raw = ProcessTable.processArgs(lease.pid), raw.argc >= 7 else { return false }
        // Read just the launch prefix, never a positional message or the environment.
        let argv = raw.bytes.split(separator: 0, maxSplits: 8, omittingEmptySubsequences: false)
        let i = argv.count > 1 && (argv[1].elementsEqual("resume".utf8) || argv[1].elementsEqual("fork".utf8)) ? 2 : 1
        guard raw.argc >= i+6, argv.count >= i+6,
              argv[i].elementsEqual("--remote".utf8), argv[i+1].elementsEqual("unix://".utf8),
              argv[i+2].elementsEqual("-C".utf8), argv[i+4].elementsEqual("--profile".utf8),
              argv[i+5].elementsEqual("ato-frontend-\(lease.slot)".utf8) else { return false }
        var info = proc_bsdinfo(), device = stat()
        let size = Int32(MemoryLayout.size(ofValue: info))
        return stat(lease.tty, &device) == 0 && proc_pidinfo(lease.pid, PROC_PIDTBSDINFO, 0, &info, size) == size
            && info.pbi_uid == geteuid() && info.e_tdev == UInt32(bitPattern: device.st_rdev)
            && info.pbi_pgid == lease.pid && info.e_tpgid == lease.pid
            && processStart(lease.pid) == start
    }

    static func processStart(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes else { return nil }
        return UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
    }

    static func validID(_ sid: String) -> Bool {
        !sid.isEmpty && sid.utf8.count <= 256 && sid.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    struct CodexRegistration: Decodable {
        let pid: pid_t
        let slot: Int
        let terminalID, tty, instance: String
        let sessionID, epoch: String?
        let publisher: pid_t?

        static func current(home: URL, pid: pid_t, tty: String, target: String) -> Self? {
            let folder = AgentRuntime.directory(home: home)
            func read(_ name: String, ttl: TimeInterval? = nil) -> Self? {
                let file = folder.appendingPathComponent(name)
                guard currentFile(file, pid: pid, maxAge: ttl),
                      let data = try? Data(contentsOf: file) else { return nil }
                return try? JSONDecoder().decode(Self.self, from: data)
            }
            // Match the publisher's continuity window. A newly touched but
            // unconfirmed file has an empty epoch and fails matches() below.
            let freshness: TimeInterval = 4
            guard let view = read("codex-\(pid).json", ttl: freshness),
                  let provider = view.publisher, provider > 1,
                  currentFile(folder.appendingPathComponent("codex-\(pid).json"), pid: provider, maxAge: freshness),
                  let lease = read("codex-slot-\(view.slot).json"), view.matches(lease, pid: pid, tty: tty, target: target)
            else { return nil }
            return view
        }

        func matches(_ lease: Self, pid: pid_t, tty: String, target: String) -> Bool {
            guard let sid = sessionID, validHistoryKey("codex", sid), let epoch, validID(epoch) else { return false }
            return pid == self.pid && pid == lease.pid && slot == lease.slot && (1...16).contains(slot)
                && validID(instance) && instance == lease.instance && terminalID == target && lease.terminalID == target
                && self.tty == lease.tty && self.tty == (tty.hasPrefix("/dev/") ? tty : "/dev/" + tty)
        }
    }

    static func nativeSession(kind: String, pid: pid_t, target: String,
                              runtime: AgentRuntime?, claude: [ClaudeSessionMeta]) -> String? {
        switch kind {
        case "pi", "opencode":
            // Legacy files remain readable for history, never as an action route.
            guard let runtime, runtime.version == 2, validID(runtime.sessionID),
                  validID(runtime.epoch ?? ""), !target.isEmpty, runtime.terminalID == target else { return nil }
            return runtime.sessionID
        case "claude":
            let fronts = claude.filter { $0.pid == pid && $0.kind != "bg" }
            guard fronts.count == 1, let front = fronts.first else { return nil }
            guard let job = front.parkedJobId, !job.isEmpty else { return front.sessionId }
            let jobs = claude.filter { $0.kind == "bg" && $0.jobId == job }
            guard jobs.count == 1, claude.filter({ $0.parkedJobId == job }).count == 1 else { return nil }
            return jobs.first?.sessionId
        default: return nil
        }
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

    struct ClaudeSessionMeta {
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
            guard let pid = pid_t(f.deletingPathExtension().lastPathComponent), pid > 0,
                  currentFile(f, pid: pid), let d = json(f),
                  let pidNum = d["pid"] as? NSNumber, pidNum.int32Value == pid,
                  let sid = d["sessionId"] as? String, validHistoryKey("claude",sid) else { continue }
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

    private static func runAppleScript(_ source: String, timeout: Int = 3) -> String? {
        appleScriptQueue.sync {
            var error: NSDictionary?
            guard let script = NSAppleScript(source: "with timeout of \(timeout) seconds\n" + source + "\nend timeout") else { return nil }
            let result = script.executeAndReturnError(&error)
            guard error == nil else { return nil }
            return result.stringValue ?? ""
        }
    }

    // Pre-fetch iTerm2's single-use auth cookie in-process via NSAppleScript so `it2`
    // skips spawning `/usr/bin/osascript` (which otherwise burns LaunchServices ASNs).
    static func runIT2(_ path: String, _ args: [String], beforeLaunch: (() -> Bool)? = nil) -> String? {
        if let raw = runAppleScript(#"tell application "iTerm2" to request cookie and key for app named "it2""#) {
            let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                guard beforeLaunch?() != false else { return nil }
                return runCmd(path, args, extraEnv: ["ITERM2_COOKIE": parts[0], "ITERM2_KEY": parts[1]])
            }
        }
        // Recovery cannot wait for an interactive authentication fallback.
        guard beforeLaunch == nil else { return nil }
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

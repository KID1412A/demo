import AppKit
import Foundation

enum AgentChannel: String, Codable {
    case friday = "Friday"
    case catpaw = "CatPaw"
    case codex  = "Codex"
}

enum TaskRunState: String {
    case running = "运行中"
    case waiting = "等待确认"
    case done    = "已完成"
}

struct QuotaInfo: Identifiable {
    let id: String
    let channel: AgentChannel
    let statusText: String
    let detailText: String
}

struct AgentTaskItem: Identifiable {
    let id: String
    let sessionId: String
    let channel: AgentChannel
    let modelName: String
    let reasoningEffort: String
    let tabLabel: String
    let title: String
    let detail: String
    let state: TaskRunState
    let itermSessionId: String?
    let orphanPid: Int32?
}

struct DashboardSnapshot {
    let quotas: [QuotaInfo]
    let tasks: [AgentTaskItem]
    let updatedAt: Date
}

enum DataCollector {
    static func collect() -> DashboardSnapshot {
        let quotas = loadQuotas()
        let tasks = loadTasks()
        return DashboardSnapshot(quotas: quotas, tasks: tasks, updatedAt: Date())
    }

    // MARK: - 1. Three-Platform Quotas (reuse OneAboveAllAI cache)

    private static func loadQuotas() -> [QuotaInfo] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent("Library/Caches/com.litengfei.aiusagemonitor/last-snapshot.json")
        var map: [AgentChannel: QuotaInfo] = [:]

        if let data = try? Data(contentsOf: path),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
            map[ch] ?? QuotaInfo(id: ch.rawValue, channel: ch, statusText: "无缓存", detailText: "未读取到额度缓存")
        }
    }

    // MARK: - 2. Active Terminal & Background Daemon Agent Tasks

    private struct ITermTab {
        let winIdx: Int
        let tabIdx: Int
        let uniqueId: String
        let tty: String
        let name: String
    }

    private struct RouteInfo {
        let channel: AgentChannel
        let model: String
        let effort: String
    }

    private static func loadTasks() -> [AgentTaskItem] {
        let tmpDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp")
        let home = FileManager.default.homeDirectoryForCurrentUser

        let tabs = fetchITermTabs()
        let routes = loadSessionRoutes(home: home)
        let (defaultClaudeModel, defaultClaudeEffort) = loadClaudeDefaults(home: home)
        let (defaultCodexModel, defaultCodexEffort) = loadCodexDefaults(home: home)
        let codexThreads = loadCodexThreads(home: home)
        let claudeSessions = loadClaudeSessions(home: home)
        let claudeJobs = loadClaudeJobs(home: home)

        var items: [AgentTaskItem] = []
        var seenSessionIds: Set<String> = []
        var attachedJobIds: Set<String> = []

        for s in claudeSessions where isPidAlive(s.pid) {
            if let pj = s.parkedJobId, !pj.isEmpty { attachedJobIds.insert(pj) }
        }

        // A. iTerm2 tabs hosting live claude / codex agents
        for tab in tabs {
            guard let agentKind = liveAgentOnTTY(tab.tty) else { continue }
            let ownerPath = tmpDir.appendingPathComponent("claude-title-owner-\(tab.uniqueId)")
            let sid = (try? String(contentsOf: ownerPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !sid.isEmpty { seenSessionIds.insert(sid) }

            let rtDir = tmpDir.appendingPathComponent("claude-title-\(sid)")
            let rawState = (try? String(contentsOf: rtDir.appendingPathComponent("state"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let baseTitle = (try? String(contentsOf: rtDir.appendingPathComponent("base"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pending = (try? String(contentsOf: rtDir.appendingPathComponent("pending"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let runState: TaskRunState = {
                if rawState == "⏸️" || !pending.isEmpty { return .waiting }
                if rawState == "♻️" { return .running }
                return .done
            }()

            let displayTitle = !baseTitle.isEmpty ? baseTitle : cleanTabName(tab.name)
            let tabLabel = "Tab \(tab.tabIdx) · \(displayTitle)"

            if agentKind == "codex" {
                let th = codexThreads[sid]
                let model = th?.model.isEmpty == false ? th!.model : defaultCodexModel
                let effort = th?.effort.isEmpty == false ? th!.effort : defaultCodexEffort
                let topic = th?.title.isEmpty == false ? th!.title : displayTitle
                let detail = runState == .waiting ? "等待审批授权" : (runState == .running ? "Codex 执行中" : "空闲待命")
                items.append(AgentTaskItem(
                    id: "iterm-\(tab.uniqueId)",
                    sessionId: sid.isEmpty ? tab.uniqueId : sid,
                    channel: .codex,
                    modelName: model,
                    reasoningEffort: effort,
                    tabLabel: tabLabel,
                    title: topic,
                    detail: detail,
                    state: runState,
                    itermSessionId: tab.uniqueId,
                    orphanPid: nil
                ))
            } else {
                let route = routes[sid]
                let channel = route?.channel ?? .catpaw
                let model = route?.model.isEmpty == false ? route!.model : defaultClaudeModel
                let effort = route?.effort.isEmpty == false ? route!.effort : defaultClaudeEffort
                let sess = claudeSessions.first(where: { $0.sessionId == sid })
                let job = claudeJobs[String(sid.prefix(8))] ?? (sess?.jobId.flatMap { claudeJobs[$0] })
                let topic = job?.name ?? sess?.name ?? displayTitle
                let detail: String = {
                    if runState == .waiting { return "等待确认 / 授权" }
                    if let d = job?.detail, !d.isEmpty { return d }
                    return runState == .running ? "Claude 执行中" : "空闲待命"
                }()
                items.append(AgentTaskItem(
                    id: "iterm-\(tab.uniqueId)",
                    sessionId: sid.isEmpty ? tab.uniqueId : sid,
                    channel: channel,
                    modelName: model,
                    reasoningEffort: effort,
                    tabLabel: tabLabel,
                    title: topic,
                    detail: detail,
                    state: runState,
                    itermSessionId: tab.uniqueId,
                    orphanPid: nil
                ))
            }
        }

        // B. Background Claude daemon sessions without a live frontend terminal (including orphaned bg tasks)
        for s in claudeSessions where s.kind == "bg" && isPidAlive(s.pid) {
            if seenSessionIds.contains(s.sessionId) { continue }
            if let jid = s.jobId, attachedJobIds.contains(jid) { continue }
            seenSessionIds.insert(s.sessionId)

            let route = routes[s.sessionId]
            let channel = route?.channel ?? .catpaw
            let model = route?.model.isEmpty == false ? route!.model : defaultClaudeModel
            let effort = route?.effort.isEmpty == false ? route!.effort : defaultClaudeEffort
            let job = s.jobId.flatMap { claudeJobs[$0] }
            let runState: TaskRunState = (s.status == "busy") ? .running : .done
            let cwdBase = URL(fileURLWithPath: s.cwd).lastPathComponent
            let title = s.name.isEmpty ? (job?.name ?? cwdBase) : s.name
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
                itermSessionId: nil,
                orphanPid: s.pid
            ))
        }

        // Sort: waiting -> running -> done
        let order: [TaskRunState: Int] = [.waiting: 0, .running: 1, .done: 2]
        return items.sorted { (order[$0.state] ?? 9) < (order[$1.state] ?? 9) }
    }

    // MARK: - Helpers

    private static func fetchITermTabs() -> [ITermTab] {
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
        guard let output = runCmd("/usr/bin/osascript", ["-e", script]) else { return [] }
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

    static func focusITermSession(uniqueId: String) {
        let safe = uniqueId.replacingOccurrences(of: "\"", with: "")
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
                            return
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            _ = runCmd("/usr/bin/osascript", ["-e", script])
        }
    }

    static func stopProcess(pid: Int32) {
        kill(pid, SIGTERM)
    }

    private static func liveAgentOnTTY(_ tty: String) -> String? {
        let shortTTY = tty.replacingOccurrences(of: "/dev/", with: "")
        guard !shortTTY.isEmpty,
              let out = runCmd("/bin/ps", ["-t", shortTTY, "-o", "comm="]) else { return nil }
        for raw in out.split(separator: "\n") {
            let comm = URL(fileURLWithPath: raw.trimmingCharacters(in: .whitespaces)).lastPathComponent.lowercased()
            if comm == "codex" { return "codex" }
            if comm == "claude" || comm == "claude.exe" { return "claude" }
        }
        return nil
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
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        var out: [String: RouteInfo] = [:]
        for (sid, val) in dict {
            // effective_backend is what the gateway actually used (quota fallback, /model prefix); prefer it over the explicit route.
            let effective = (val["effective_backend"] as? String ?? "").lowercased()
            let backend = effective.isEmpty ? (val["backend"] as? String ?? "catpaw").lowercased() : effective
            // effective_model is what the gateway actually sent; the explicit model may be empty (e.g. quota fallback).
            let effectiveModel = (val["effective_model"] as? String) ?? ""
            let model = effectiveModel.isEmpty ? ((val["model"] as? String) ?? "") : effectiveModel
            let effort = (val["reasoning_effort"] as? String) ?? ""
            let ch: AgentChannel = backend.contains("friday") ? .friday : (backend.contains("codex") ? .codex : .catpaw)
            out[sid] = RouteInfo(channel: ch, model: model, effort: effort)
        }
        return out
    }

    private static func loadClaudeDefaults(home: URL) -> (String, String) {
        let url = home.appendingPathComponent(".claude/settings.json")
        var model = "gemini-4-neon"
        var effort = "medium"
        if let data = try? Data(contentsOf: url),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let m = dict["model"] as? String, !m.isEmpty { model = m }
            if let e = dict["effortLevel"] as? String, !e.isEmpty { effort = e }
            if let env = dict["env"] as? [String: Any], let m = env["ANTHROPIC_MODEL"] as? String, !m.isEmpty {
                model = m
            }
        }
        return (model, effort)
    }

    private static func loadCodexDefaults(home: URL) -> (String, String) {
        let url = home.appendingPathComponent(".codex/config.toml")
        var model = "gpt-5.4"
        var effort = "high"
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("model =") {
                    model = s.replacingOccurrences(of: "model =", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                } else if s.hasPrefix("model_reasoning_effort =") {
                    effort = s.replacingOccurrences(of: "model_reasoning_effort =", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                }
            }
        }
        return (model, effort)
    }

    private struct CodexThread {
        let model: String
        let effort: String
        let title: String
    }

    private static func loadCodexThreads(home: URL) -> [String: CodexThread] {
        let db = home.appendingPathComponent(".codex/state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db),
              let out = runCmd("/usr/bin/sqlite3", [
                  "-readonly", "-separator", "\t", db,
                  "SELECT id, COALESCE(model,''), COALESCE(reasoning_effort,''), COALESCE(NULLIF(TRIM(name),''), TRIM(title), '') FROM threads ORDER BY updated_at DESC LIMIT 80;"
              ]) else { return [:] }
        var map: [String: CodexThread] = [:]
        for line in out.split(separator: "\n") {
            let p = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard p.count >= 4 else { continue }
            map[String(p[0])] = CodexThread(model: String(p[1]), effort: String(p[2]), title: String(p[3]))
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
            guard let data = try? Data(contentsOf: f),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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

    private static func loadClaudeJobs(home: URL) -> [String: ClaudeJobMeta] {
        let dir = home.appendingPathComponent(".claude/jobs")
        guard let subs = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [:] }
        var map: [String: ClaudeJobMeta] = [:]
        for sub in subs {
            let sf = sub.appendingPathComponent("state.json")
            guard let data = try? Data(contentsOf: sf),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let name = (d["name"] as? String) ?? (d["intent"] as? String) ?? ""
            let detail = (d["detail"] as? String) ?? (d["needs"] as? String)
            map[sub.lastPathComponent] = ClaudeJobMeta(name: name, detail: detail)
        }
        return map
    }

    private static func isPidAlive(_ pid: Int32) -> Bool {
        pid > 0 && kill(pid, 0) == 0
    }

    private static func runCmd(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

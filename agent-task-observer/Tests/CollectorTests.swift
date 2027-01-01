// swiftc -parse-as-library DataCollector.swift CodexRecovery.swift PermissionBridge.swift PinnedSessionsStore.swift Tests/CollectorTests.swift -o /tmp/observer-tests
import Foundation
import SQLite3

@main
struct CollectorTests {
    static func sessionLaunch(_ dir: URL) throws {
        typealias Launch = DataCollector.SessionLaunch
        let folder = dir.appendingPathComponent("test '$(false)' 中文")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func request(_ kind: Launch.Agent, _ prompt: String, cwd: String? = nil, confirmed: Bool = false) -> Launch {
            Launch(agentKind: kind, cwd: cwd ?? folder.path, prompt: prompt, launchITerm: confirmed, requestID: UUID())
        }
        let bad = #"{"agentKind":"zsh","cwd":"~","prompt":"a","launchITerm":true,"requestID":"00000000-0000-0000-0000-000000000000"}"#
        precondition((try? JSONDecoder().decode(Launch.self, from: Data(bad.utf8))) == nil)
        let text = "--help; $(false) \" ' \n测试"
        for kind in [Launch.Agent.claude, .pi, .codex, .opencode] {
            let req = request(kind, text)
            let stopped = req.start(running: false) { _ in fatalError("unexpected Apple event") }
            precondition(stopped == .needsConfirmation)
            let result = req.start(running: true) { source in
                precondition(source.contains("create tab with default profile command"))
                precondition(source.contains("unique ID of newTerminal"))
                precondition(!source.contains(text) && !source.contains(folder.path))
                precondition(source.contains("if not running then return"))
                return "target"
            }
            precondition(result == .created("target"))
            let confirmed = request(kind, text, confirmed: true).start(running: false) { source in
                precondition(source.contains("launch") && source.contains("if true or"))
                precondition(source.contains("create window with default profile command"))
                return "new-window"
            }
            precondition(confirmed == .created("new-window"))
            // A shell function stands in for the client; never start an actual CLI.
            let stub = "function \(kind.rawValue) { (( $# == 1 )) && print -rn -- \"$1\"; }; "
            let command = req.command(directory: folder.path, message: text)
            let output = DataCollector.runCmd("/bin/zsh", ["-fc", stub + command])
            precondition(output == (kind == .opencode ? "--prompt=" : " ") + text)
        }
        for req in [request(.pi, "bad\0"), request(.pi, String(repeating: "x", count: 8193)),
                    request(.pi, "", cwd: "relative"), request(.pi, "", cwd: "/tmp\n"),
                    request(.pi, "", cwd: dir.appendingPathComponent("missing").path),
                    request(.opencode, "  ")] {
            guard case .invalid = req.start(running: true, execute: { _ in fatalError() }) else { fatalError() }
        }
        let empty = request(.codex, "", cwd: "~")
        precondition(empty.start(running: true) { _ in nil } == .unknown)
        precondition(empty.start(running: true) { _ in "stopped" } == .needsConfirmation)
        precondition(empty.command(directory: folder.path, message: "").hasSuffix(" && codex"))
    }

    static func main() throws {
        if CommandLine.arguments.count == 3, ["--test-hook", "--test-oc", "--test-pi"].contains(CommandLine.arguments[1]) {
            let root = URL(fileURLWithPath: CommandLine.arguments[2])
            let client: ApprovalSession.Client = CommandLine.arguments[1] == "--test-oc" ? .opencode : CommandLine.arguments[1] == "--test-pi" ? .pi : .codex
            PermissionBridge(root: root).runHook(client: client, titleHook: root.appendingPathComponent("title"))
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try quotaCache(dir)
        try sessionLaunch(dir)
        try transcript(dir)
        try database(dir)
        try historyCatalog(dir.appendingPathComponent("catalog"))
        try longSessionHeaders(dir.appendingPathComponent("headers"))
        try codexPagedHistory(dir.appendingPathComponent("paged"))
        try openCode(dir)
        try openCodeChanges(dir.appendingPathComponent("events"))
        try piChanges(dir.appendingPathComponent("pi-events"))
        try piLiveBinding(dir.appendingPathComponent("pi-binding"))
        try piRuntime(dir)
        try foregroundBindings(dir)
        piForegroundHelpers()
        try piStalePinnedSession()
        try ghosttyOwnership(dir)
        ghosttyApprovals()
        approvals()
        try openCodeApprovals()
        try piApprovals()
        try panelSocketRecovery()
        try largeApprovals()
        try piApprovalRecovery()
        try sessionDiscovery()
        try recentReplies(dir)
        sharedCodexBindings()
        try codexDisplayContinuity()
        try recoveryGuards()
        try pinnedSessions()
        commands()
        try modelSwitching(dir)
        print("Collector tests passed")
    }

    static func quotaCache(_ dir: URL) throws {
        let now: TimeInterval = 1_800_000_000
        let snapshot = dir.appendingPathComponent("last-snapshot.json")
        let pi = dir.appendingPathComponent("pi-codex-quota.json")
        func statuses(_ offset: Double = 0) -> [String] {
            DataCollector.loadQuotas(in: dir, now: now + offset).map(\.statusText)
        }
        func writePi(age: Double = 0, reset: Double = 3600, used: Any = 30) throws {
            let data: [String: Any] = ["fetched_at": now - age, "reset_at": now + reset, "used_percent": used]
            try JSONSerialization.data(withJSONObject: data).write(to: pi, options: .atomic)
        }
        func writeSnapshot(age: Double = 0, eventAge: Double = 0, reset: Double = 3600) throws {
            let local = DateFormatter()
            local.locale = Locale(identifier: "en_US_POSIX")
            local.dateFormat = "yyyy/M/d HH:mm"
            let end = local.string(from: Date(timeIntervalSince1970: now + reset))
            let utc = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now - eventAge)).dropLast()
            let rows = [
                ["name": "CatPaw", "quota_status": "剩余 94.2%"],
                ["name": "Friday", "quota_status": "剩余 98.4%"],
                ["name": "Codex", "quota_status": "已登录 · 本周期剩余 80.0%",
                 "quota_detail": "已用 20%，重置：\(end)；记录：\(utc) UTC"]
            ]
            let data: [String: Any] = ["refreshed_at": now - age, "platforms": rows]
            try JSONSerialization.data(withJSONObject: data).write(to: snapshot, options: .atomic)
        }
        let expired = Array(repeating: "已过期", count: 3)
        precondition(statuses() == expired)
        try writePi()
        precondition(statuses() == ["已过期", "已过期", "剩余 70.0%"])
        try writeSnapshot(eventAge: 10800)
        precondition(statuses(299) == ["剩余 98.4%", "剩余 94.2%", "剩余 70.0%"])
        precondition(statuses(300) == expired) // unchanged files must still expire
        try Data("{".utf8).write(to: pi, options: .atomic)
        precondition(statuses().last == "已过期") // don't reuse a previously parsed value
        try writeSnapshot()
        precondition(statuses().last == "剩余 80.0%")
        try writePi(reset: 0)
        precondition(statuses().last == "剩余 80.0%")
        try writeSnapshot(reset: -60)
        precondition(statuses().last == "已过期")
        try writeSnapshot(eventAge: 300)
        try writePi(age: 300)
        precondition(statuses().last == "已过期")
        try writePi(age: -61)
        precondition(statuses().last == "已过期")
        for invalid in [true, -1, 101, "20"] as [Any] {
            try writePi(used: invalid)
            precondition(statuses().last == "已过期")
        }
        try writePi(used: 100)
        try writeSnapshot(age: 301)
        precondition(statuses() == ["已过期", "已过期", "剩余 0.0%"])
        try writeSnapshot()
        precondition(statuses().last == "剩余 0.0%")
        try Data("{".utf8).write(to: snapshot, options: .atomic)
        precondition(statuses() == ["已过期", "已过期", "剩余 0.0%"])
        print("Quota cache tests passed")
    }

    static func transcript(_ dir: URL) throws {
        let file = dir.appendingPathComponent("sample.jsonl")
        func messages() -> [String] {
            DataCollector.extractRecentUserMessages(from: file.path, isCodex: true, sid: "sample")
        }
        func row(_ prompt: String) -> Data {
            Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"\(prompt)\"}}\n".utf8)
        }
        func append(_ data: Data) throws {
            let fh = try FileHandle(forWritingTo: file)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        }

        let one = row("开始")
        var large = Data("中".utf8)
        large.append(Data(repeating: 32, count: 4 * 1024 * 1024 - one.count - 3))
        large.append(10)
        large.append(one)
        try large.write(to: file)
        precondition(messages() == ["开始"])
        let two = row("下一条")
        try append(two.dropLast(3))
        precondition(messages() == ["开始"])
        try append(two.suffix(3))
        precondition(messages() == ["开始", "下一条"])
        try append(Data("{\"type\":\"tool\"}\n".utf8))
        precondition(messages() == ["开始", "下一条"])
        for n in 1...9 { try append(row("消息\(n)")) }
        precondition(messages() == (2...9).map { "消息\($0)" })
        try row("截断").write(to: file)
        precondition(messages() == ["截断"])
        try row("替换后的新记录").write(to: file, options: .atomic)
        precondition(messages() == ["替换后的新记录"])
        try Data("{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"问题\"}]}}\n".utf8).write(to: file)
        precondition(DataCollector.extractRecentUserMessages(from: file.path, isCodex: false, sid: "other") == ["问题"])
    }

    static func historyCatalog(_ home: URL) throws {
        let fm = FileManager.default
        func put(_ path: String, _ data: String) throws {
            let file = home.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(data.utf8).write(to: file)
        }
        func database(_ path: String, _ sql: String) throws {
            try put(path, "")
            var db: OpaquePointer?
            precondition(sqlite3_open(home.appendingPathComponent(path).path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        precondition(DataCollector.historyIndex(home: home).isEmpty)
        try database(".codex/state_5.sqlite", """
            CREATE TABLE threads(id, cwd, name, title, updated_at, archived, source, thread_source, agent_role, attached_thread_parent_id, rollout_path);
            INSERT INTO threads VALUES ('old','/p','Legacy','','120',1,'vscode',NULL,NULL,NULL,'old.jsonl'),
              ('new','/p',NULL,'New',130,0,'cli','user',NULL,NULL,'new.jsonl'),
              ('child','/p','','',99,0,'cli','subagent',NULL,NULL,'child.jsonl'),
              ('side','/p','','',99,0,'vscode','tui_side_chat',NULL,'old','side.jsonl'),
              ('internal','/p','','',99,0,'exec','user',NULL,NULL,'tmp.jsonl');
            """)
        try database(".local/share/opencode/opencode.db", """
            CREATE TABLE session_v2(id, directory, title, time_updated, time_archived, parent_id);
            INSERT INTO session_v2 VALUES ('ses_old','/p','Archived',110000,111000,NULL),
              ('ses_child','/p','child',140000,NULL,'ses_old');
            """)
        try put(".pi/agent/sessions/a/date_abc.jsonl", #"{"type":"session","id":"abc","cwd":"/project-x"}"#)
        try put(".pi/agent/sessions/a/date_bad.jsonl", #"{"type":"session","id":"wrong"}"#)
        try put(".claude/projects/z/abc.jsonl", #"{"type":"user","sessionId":"abc","cwd":"/project-y","message":{"content":"not in catalog"}}"#)
        try put(".claude/projects/z/agent-x.jsonl", #"{"type":"user","sessionId":"agent-x","isSidechain":true}"#)
        try put(".claude/projects/z/subagents/nested.jsonl", #"{"type":"user","sessionId":"nested"}"#)
        let all = DataCollector.historyIndex(home: home)
        precondition(Set(all.map(\.id)) == ["pi:abc", "claude:abc", "codex:old", "codex:new", "opencode:ses_old"])
        precondition(all.filter(\.archived).count == 2)
        precondition(!all.contains { $0.title.contains("not in catalog") })
        precondition(all.filter { $0.matches(kind: "pi", query: "PROJECT-X", since: 0) }.count == 1)
        precondition(all.filter { $0.matches(kind: "codex", query: "", since: 121000) }.map(\.id) == ["codex:new"])
        precondition(!DataCollector.validHistoryKey("unknown", "abc"))
        precondition(!DataCollector.validHistoryKey("claude", "../abc"))
        precondition(DataCollector.validHistoryKey("opencode", "ses_a-b"))
    }

    static func longSessionHeaders(_ home: URL) throws {
        let fm = FileManager.default
        let dir = home.appendingPathComponent(".claude/projects/p")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let long = String(repeating: "长", count: 680_000)
        func record(_ id: String, _ padding: String, child: Bool = false) -> String {
            #"{"type":"user","message":{"content":"\#(padding)"},"isSidechain":\#(child),"sessionId":"\#(id)","cwd":"/example"}"#
        }
        func save(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: dir.appendingPathComponent(name + ".jsonl"))
        }
        try save("large",record("large",long) + "\n" + #"{"type":"custom-title","customTitle":"人工标题"}"#)
        try save("noNewline",record("noNewline",long))
        try save("mismatch",record("another",long))
        try save("child",record("child",long,child:true))
        try save("truncated",String(record("truncated",long).dropLast()))
        try save("recover",String(repeating:"z",count:8*1024*1024+1) + "\n" + record("recover","ok"))
        let all = DataCollector.historyIndex(home:home)
        precondition(Set(all.map(\.sessionId)) == ["large","noNewline","recover"])
        precondition(all.first(where: { $0.sessionId=="large" })?.title == "人工标题")
    }

    static func codexPagedHistory(_ home: URL) throws {
        let dir = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rollout = dir.appendingPathComponent("rollout.jsonl")
        try Data(#"{"type":"event_msg","payload":{"type":"agent_message","message":"legacy-only"}}"#.utf8)
            .write(to: rollout)
        func exec(_ file: String, _ sql: String) {
            var db: OpaquePointer?
            precondition(sqlite3_open(dir.appendingPathComponent(file).path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        let path = rollout.path.replacingOccurrences(of: "'", with: "''")
        exec("state_5.sqlite", """
            CREATE TABLE threads(id TEXT PRIMARY KEY,rollout_path TEXT,history_mode TEXT);
            INSERT INTO threads VALUES ('both','\(path)','paginated'),('old','\(path)','legacy'),
              ('missing','\(path).gone','paginated'),('fallback','\(path)','paginated'),
              ('empty','\(path).gone','paginated'),('no-path',NULL,'paginated');
            """)
        func read(_ id:String, _ before:Int = 0, _ replies:Bool = false) -> DataCollector.SessionHistoryPage {
            DataCollector.codexHistory(home:home,sessionId:id,before:before,limit:2,repliesOnly:replies)
        }
        precondition(read("both").messages.map(\.text)==["legacy-only"])
        precondition(!FileManager.default.fileExists(atPath:dir.appendingPathComponent("thread_history_1.sqlite").path))
        exec("thread_history_1.sqlite", """
            CREATE TABLE thread_items(thread_id TEXT,rollout_ordinal INTEGER,item_type TEXT,item_json TEXT);
            CREATE UNIQUE INDEX item_order ON thread_items(thread_id,rollout_ordinal);
            INSERT INTO thread_items VALUES
              ('both',20,'userMessage','{"type":"userMessage","content":[{"type":"text","text":"second question"}]}'),
              ('both',21,'agentMessage','{"type":"agentMessage","text":"same reply"}'),
              ('both',22,'agentMessage','{"type":"agentMessage","text":"same reply"}'),
              ('both',23,'agentMessage','invalid'),
              ('both',24,'reasoning','{"type":"reasoning","text":"hidden"}'),
              ('both',25,'userMessage','{"type":"userMessage","content":[{"type":"localImage","path":"private"}]}'),
              ('both',11,'agentMessage','{"type":"agentMessage","text":"first answer"}'),
              ('both',10,'userMessage','{"type":"userMessage","content":[{"type":"text","text":"first"},{"type":"text","text":"question"}]}'),
              ('other',26,'agentMessage','{"type":"agentMessage","text":"foreign"}'),
              ('old',2,'agentMessage','{"type":"agentMessage","text":"not canonical"}'),
              ('no-path',3,'agentMessage','{"type":"agentMessage","text":"without file"}'),
              ('missing',1,'userMessage','{"type":"userMessage","content":[{"type":"text","text":"db question"}]}'),
              ('missing',2,'agentMessage','{"type":"agentMessage","text":"db answer"}');
            """)
        let latest=read("both")
        precondition(latest.messages.map(\.text)==["same reply","same reply"] && latest.nextBefore==2 && latest.hasMore)
        let previous=read("both",latest.nextBefore)
        precondition(previous.messages.map(\.text)==["first answer","second question"] && previous.hasMore)
        let oldest=read("both",previous.nextBefore)
        precondition(oldest.messages.map(\.text)==["first question"] && !oldest.hasMore)
        precondition(read("both",oldest.nextBefore).messages.isEmpty)
        precondition(read("both",Int.max).messages.isEmpty)
        precondition(read("old").messages.map(\.text)==["legacy-only"])
        precondition(read("fallback").messages.map(\.text)==["legacy-only"])
        precondition(read("no-path").messages.map(\.text)==["without file"])
        precondition(read("missing").messages.map(\.role)==["user","assistant"])
        precondition(read("missing",0,true).messages.map(\.text)==["db answer"])
        precondition(read("empty").messages.isEmpty && read("other").messages.isEmpty)
        precondition(read("../other").messages.isEmpty)
        exec("state_5.sqlite","ALTER TABLE threads RENAME TO newer; CREATE TABLE threads AS SELECT id,rollout_path FROM newer;")
        precondition(read("old").messages.map(\.text)==["legacy-only"])
    }

    static func database(_ dir: URL) throws {
        let file = dir.appendingPathComponent("test.db")
        var writer: OpaquePointer?
        precondition(sqlite3_open(file.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        func exec(_ sql: String) { precondition(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK) }
        exec("PRAGMA journal_mode=WAL")
        exec("CREATE TABLE t(id TEXT PRIMARY KEY, name TEXT)")
        exec("INSERT INTO t VALUES ('1','a\tb\nc'),('2','second')")
        let reader = DataCollector.SessionDatabase()
        func name(_ id: String) -> [[String]] {
            reader.rows(at: file, sql: "SELECT name FROM t WHERE id=?", ids: [id])
        }
        precondition(name("1") == [["a\tb\nc"]] && name("1") == [["a\tb\nc"]])
        precondition(name("2") == [["second"]])
        exec("UPDATE t SET name='changed' WHERE id='2'")
        precondition(name("2") == [["changed"]])
        precondition(name("' OR 1=1 --").isEmpty)
    }

    static func openCode(_ home: URL) throws {
        let folder = home.appendingPathComponent("Library/Caches/com.local.AgentTaskObserver")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("opencode-\(getpid()).json")
        func read() -> DataCollector.AgentRuntime? { DataCollector.AgentRuntime.read(pid: getpid(), home: home) }
        precondition(read() == nil)
        for (value, state) in [("waiting", TaskRunState.waiting), ("running", .running), ("done", .done)] {
            try Data(#"{"sessionID":"ses_example","state":"\#(value)"}"#.utf8).write(to: file, options: .atomic)
            precondition(read()?.sessionID == "ses_example" && read()?.taskState == state)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        precondition(read() == nil)
        try Data(#"{"sessionID":"../wrong","state":"waiting"}"#.utf8).write(to: file, options: .atomic)
        precondition(read() == nil)
    }

    static func openCodeChanges(_ home: URL) throws {
        let folder = DataCollector.AgentRuntime.directory(home: home)
        let file = folder.appendingPathComponent("opencode-\(getpid()).json")
        let event = DispatchSemaphore(value: 0)
        let watcher = DataCollector.OpenCodeWatcher(home: home) { change in
            precondition(change.pid == getpid())
            let source = OpenCodeSource(pid: getpid(), backgroundPrefix: "", statusDetail: nil)
            let task = AgentTaskItem(id: "oc", sessionId: "A", channel: .friday, modelName: "", reasoningEffort: "",
                                     tabLabel: "", title: "", detail: "", state: .done, openCode: source,
                                     terminalApp: .iterm2, terminalTargetId: "target", orphanPid: nil)
            var other = task
            other.openCode = OpenCodeSource(pid: getpid() + 1, backgroundPrefix: "", statusDetail: nil)
            var tasks = [other, task]
            let matched = change.apply(to: &tasks)
            precondition(tasks[0] == other && matched == (change.runtime?.sessionID == "A"))
            if matched {
                precondition(tasks[1].state == change.runtime?.taskState)
                precondition((tasks[1].detail == "等待确认 / 回答") == (tasks[1].state == .waiting))
            } else {
                precondition(tasks[1] == task)
            }
            event.signal()
        }
        guard let watcher else { fatalError("Cannot monitor temporary cache") }
        defer { withExtendedLifetime(watcher) {} }
        for (session, state) in [("A","running"), ("A","waiting"), ("A","done"), ("B","waiting")] {
            let data = Data(#"{"sessionID":"\#(session)","state":"\#(state)"}"#.utf8)
            try data.write(to: file, options: .atomic)
            precondition(event.wait(timeout: .now() + 2) == .success)
            try data.write(to: file, options: .atomic)
            try data.write(to: folder.appendingPathComponent("pi-\(getpid()).json"), options: .atomic)
            precondition(event.wait(timeout: .now() + 0.1) == .timedOut)
        }
        try FileManager.default.removeItem(at: file)
        precondition(event.wait(timeout: .now() + 2) == .success)
    }

    static func piChanges(_ home: URL) throws {
        let folder = DataCollector.AgentRuntime.directory(home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("pi-\(getpid()).json")
        let event = DispatchSemaphore(value: 0)
        final class ChangeBox: @unchecked Sendable {
            private let lock = NSLock()
            var value: DataCollector.PiChange?
            func set(_ v: DataCollector.PiChange) { lock.withLock { value = v } }
            func get() -> DataCollector.PiChange? { lock.withLock { value } }
        }
        let lastChange = ChangeBox()
        let watcher = DataCollector.PiWatcher(home: home) { change in
            precondition(change.pid == getpid())
            lastChange.set(change)
            event.signal()
        }
        guard let watcher else { fatalError("Cannot monitor temporary Pi cache") }
        defer { withExtendedLifetime(watcher) {} }

        let session = ApprovalSession.pi("pi-sess-1", pid: getpid())
        let task = AgentTaskItem(
            id: "iterm-tab-1:pi:\(getpid()):12345:pi-sess-1:epoch-1",
            sessionId: "pi-sess-1", channel: .catpaw, modelName: "m1", reasoningEffort: "medium",
            tabLabel: "Pi · Tab 1", title: "old-title", detail: "/tmp", state: .done,
            terminalApp: .iterm2, terminalTargetId: "tab-1", orphanPid: nil,
            approvalSession: session, agentKind: "pi"
        )
        let payload = #"{"sessionID":"pi-sess-1","version":2,"epoch":"epoch-1","terminalID":"tab-1","state":"waiting","provider":"catpaw","model":"m2","effort":"high","title":"","summary":"等待确认中","cwd":"/tmp"}"#
        try Data(payload.utf8).write(to: file, options: .atomic)
        precondition(event.wait(timeout: .now() + 2) == .success)
        var tasks = [task]
        precondition(lastChange.get()?.apply(to: &tasks) == true)
        precondition(tasks[0].state == .waiting && tasks[0].title == "等待确认中" && tasks[0].modelName == "m2" && tasks[0].reasoningEffort == "high")

        // Mismatched epoch must not apply in-place; it triggers a full rescan.
        let rotated = #"{"sessionID":"pi-sess-1","version":2,"epoch":"epoch-2","terminalID":"tab-1","state":"running","provider":"catpaw"}"#
        try Data(rotated.utf8).write(to: file, options: .atomic)
        precondition(event.wait(timeout: .now() + 2) == .success)
        precondition(lastChange.get()?.apply(to: &tasks) == false)

        try FileManager.default.removeItem(at: file)
        precondition(event.wait(timeout: .now() + 2) == .success)
        precondition(lastChange.get()?.runtime == nil && lastChange.get()?.apply(to: &tasks) == false)
    }

    static func piLiveBinding(_ home: URL) throws {
        let folder = DataCollector.AgentRuntime.directory(home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pid = getpid()
        guard let start = DataCollector.processStart(pid) else { fatalError("Cannot read own process start") }
        let file = folder.appendingPathComponent("pi-\(pid).json")
        let session = ApprovalSession.pi("pi-sess-live", pid: pid)
        let validIdentity = "iterm-tab-9:pi:\(pid):\(start):pi-sess-live:ep-1"
        let json = #"{"sessionID":"pi-sess-live","version":2,"epoch":"ep-1","terminalID":"tab-9","state":"running","provider":"catpaw"}"#
        try Data(json.utf8).write(to: file, options: .atomic)

        precondition(DataCollector.verifyLivePiBinding(expectedIDs: [validIdentity], session: session, home: home))
        // Any change in start time, epoch, terminal, or session must fail closed.
        precondition(!DataCollector.verifyLivePiBinding(expectedIDs: ["iterm-tab-9:pi:\(pid):\(start + 1):pi-sess-live:ep-1"], session: session, home: home))
        precondition(!DataCollector.verifyLivePiBinding(expectedIDs: ["iterm-tab-9:pi:\(pid):\(start):pi-sess-live:ep-2"], session: session, home: home))
        precondition(!DataCollector.verifyLivePiBinding(expectedIDs: ["iterm-tab-8:pi:\(pid):\(start):pi-sess-live:ep-1"], session: session, home: home))
        precondition(!DataCollector.verifyLivePiBinding(expectedIDs: [validIdentity], session: .pi("other", pid: pid), home: home))

        try FileManager.default.removeItem(at: file)
        precondition(!DataCollector.verifyLivePiBinding(expectedIDs: [validIdentity], session: session, home: home))
    }

    static func piRuntime(_ home: URL) throws {
        let dir = home.appendingPathComponent("Library/Caches/com.local.AgentTaskObserver")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("pi-\(getpid()).json")
        func read() -> DataCollector.AgentRuntime? { DataCollector.AgentRuntime.read(pid: getpid(), home: home, pi: true) }
        precondition(read() == nil)
        for (state, expected) in [("running", TaskRunState.running), ("waiting", .waiting), ("done", .done), ("idle", .done), ("error", .failed)] {
            for (provider, channel) in [("openai-codex", AgentChannel.codex), ("catpaw", .catpaw), ("friday", .friday), ("other", .pi)] {
                let data = Data(#"{"sessionID":"pi-123","state":"\#(state)","provider":"\#(provider)","model":"m","effort":"high","title":"会话","summary":"任务","cwd":"/tmp"}"#.utf8)
                try data.write(to: file, options: .atomic)
                let runtime = read()
                precondition(runtime?.taskState == expected && runtime?.piChannel == channel)
                precondition(runtime?.sessionID == "pi-123" && runtime?.model == "m" && runtime?.effort == "high")
                precondition(runtime?.title == "会话" && runtime?.summary == "任务" && runtime?.cwd == "/tmp")
            }
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        precondition(read() == nil)
        for invalid in ["", "../other", String(repeating: "x", count: 257)] {
            try Data(#"{"sessionID":"\#(invalid)","state":"running"}"#.utf8).write(to: file, options: .atomic)
            precondition(read() == nil)
        }
        try Data("{".utf8).write(to: file, options: .atomic)
        precondition(read() == nil)
        try FileManager.default.removeItem(at: file)
        precondition(read() == nil)
    }

    static func approvals() {
        let session = ApprovalSession(client: .codex, id: "sample")
        let task = AgentTaskItem(id: "a", sessionId: "sample", channel: .codex, modelName: "", reasoningEffort: "",
                                 tabLabel: "", title: "", detail: "", state: .running, terminalApp: .iterm2,
                                 terminalTargetId: "target", orphanPid: nil, approvalSession: session)
        let request = PendingApproval(id: UUID(), session: session, cwd: "/", tool: "test", details: "",
                                      createdAt: Date(), suggestionsData: nil, allowSimilarSummary: nil)
        let updated = DataCollector.applyingApprovals([request], to: [task])
        precondition(updated.first?.displayedState == .waiting)
        precondition(DataCollector.applyingApprovals([], to: updated) == [task])
        precondition(DataCollector.applyingApprovals([request], to: [task, task]) == [task, task])
    }

    static func openCodeApprovals() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession.openCode("ses_view", pid: getpid())
        let task = AgentTaskItem(id: "tab", sessionId: "ses_view", channel: .friday, modelName: "", reasoningEffort: "",
                                 tabLabel: "", title: "", detail: "", state: .waiting,
                                 openCode: OpenCodeSource(pid: getpid(), backgroundPrefix: "", statusDetail: nil),
                                 terminalApp: .iterm2, terminalTargetId: "target", orphanPid: nil, approvalSession: session)
        var other = task
        other.approvalSession = .openCode("ses_view", pid: getpid()+1)
        precondition(DataCollector.uniqueApprovalSessions(in: [task, other]).isEmpty)
        bridge.publishSessions(DataCollector.uniqueApprovalSessions(in: [task]))
        bridge.start { [weak bridge] in
            guard let bridge, let request = bridge.pendingRequests().first else { return }
            precondition(bridge.quietGeneration == nil)
            precondition(request.session == session && !request.canAllowSimilar)
            precondition(request.details.contains("per_test") && request.details.contains("ses_child"))
            precondition(DataCollector.applyingApprovals([request], to: [task]).first?.approvals == [request])
            precondition(!bridge.submit(.allowSimilar, for: request))
            precondition(bridge.submit(ApprovalChoice(rawValue: request.tool)!, for: request))
            precondition(!bridge.submit(.allow, for: request))
        } onMissingSession: { done in done() }
        for (choice, expected) in [("allow","once"), ("deny","reject"), ("terminal","")] {
            let hook = Process(), input = Pipe(), output = Pipe()
            hook.executableURL = Bundle.main.executableURL
            hook.arguments = ["--test-oc", root.path]
            hook.standardInput = input
            hook.standardOutput = output
            try hook.run()
            let data = Data("""
            {"hook_event_name":"PermissionRequest","session_id":"ses_view","cwd":"/tmp","tool_name":"\(choice)",
             "tool_input":{"requestID":"per_test","sessionID":"ses_child","resources":["test"]}}
            """.utf8)
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            hook.waitUntilExit()
            precondition(hook.terminationStatus == 0 && bridge.pendingRequests().isEmpty)
            precondition(output.fileHandleForReading.readDataToEndOfFile() == Data(expected.utf8))
        }
        let form = Data(#"{"hook_event_name":"PermissionRequest","session_id":"ses_view","cwd":"/tmp","tool_name":"form","tool_input":{"id":"form_1"}}"#.utf8)
        precondition(PermissionBridge.makeRequest(form, client: .opencode) == nil)
    }

    // Sample commands from Pi's iterm-approval.ts are input data only.
    static func piTerminalPayload(_ operation: String, scope: String, risk: String, terminalOnly: Bool = false, tool: String = "bash") throws -> Data {
        let rule = ["toolName": tool, "ruleContent": "本任务同目标 " + scope]
        let suggestion: [String: Any] = ["type": "addRules", "behavior": "allow", "rules": [rule]]
        return try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": "pi_view", "cwd": "/tmp", "tool_name": tool,
            "tool_input": ["risk": risk, "operation": operation], "permission_suggestions": [suggestion],
            "terminal_only": terminalOnly
        ] as [String: Any])
    }

    static func piTerminalApprovals() throws {
        func valid(_ cmd: String, _ scope: String, _ risk: String) -> Bool {
            let data = try! piTerminalPayload(cmd, scope: scope, risk: risk)
            return PermissionBridge.makeRequest(data, client: .pi)?.canAllowSimilar == true
        }
        let read = "/Applications/iTerm.app/Contents/Resources/utilities/it2 session read --session 12345678-ABCD-4000-A000-000000000001 --lines "
        for n in [0, 1, 16, 20, 21] {
            let cmd = read + String(n)
            precondition(valid(cmd, cmd, "仅本轮读取此终端末尾 \(n) 行") == (1...20).contains(n))
        }
        let risk = "仅本轮读取此终端末尾 16 行"
        let cmd = read + "16"
        precondition(!valid(cmd, read + "20", risk))
        precondition(!valid(cmd, cmd, "仅本轮读取此终端末尾 1 行"))
        for bad in [cmd + "\n", cmd + "; pwd", cmd.replacingOccurrences(of: "12345678", with: "INVALID!")] {
            precondition(!valid(bad, bad, risk))
        }
        let restricted = try piTerminalPayload(cmd, scope: cmd, risk: risk, terminalOnly: true)
        let terminal = PermissionBridge.makeRequest(restricted, client: .pi)!
        precondition(!terminal.canAllowSimilar && PermissionBridge.hookOutput(for: .allow, request: terminal) == nil)

        let tty = "12345678-ABCD-4000-A000-000000000001 /dev/ttys007"
        let tailRisk = "仅本轮读取此终端末尾 6 行"
        let footer = """
        /usr/bin/osascript -e 'tell application "iTerm2"
         if not running then return "not running"
         repeat with w in windows
          repeat with t in tabs of w
           repeat with s in sessions of t
            if unique ID of s is "12345678-ABCD-4000-A000-000000000001" and tty of s is "/dev/ttys007" then
             set here to (unique ID of current session of w is unique ID of s)
             set screenText to (get contents of s) as text
             tell current application to set lineList to paragraphs of screenText
             set tailText to ""
             repeat with n from -6 to -1
              set tailText to tailText & (item n of lineList) & linefeed
             end repeat
             return (id of w as text) & "|" & (here as text) & "|" & (count of sessions of t) & "|" & (rows of s) & "|" & (columns of s) & linefeed & tailText
            end if
           end repeat
          end repeat
         end repeat
         return "not found"
        end tell'
        """
        let legacy = footer.replacingOccurrences(
            of: "set screenText to (get contents of s) as text\n     tell current application to set lineList to paragraphs of screenText",
            with: "set lineList to paragraphs of (contents of s)")
        precondition(valid(footer, tty, tailRisk) && valid(legacy, tty, tailRisk))
        precondition(!valid(footer, tty + "0", tailRisk))
        precondition(!valid(footer.replacingOccurrences(of: "-6 to -1", with: "-7 to -1"), tty, tailRisk))

        let scope = "12345678-ABCD-4000-A000-000000000001 52, /dev/ttys007, 1, 58, 204, 1, 45, 2057, 1330 bottom=124"
        let captureRisk = "仅本轮截取 iTerm 窗口 52 底部 124px，单窗格，写入临时 PNG"
        let capture = """
        set -e
        test "$(/usr/bin/osascript -e 'tell application "iTerm2"
         if not running then return "not running"
         repeat with w in windows
          if unique ID of current session of w is "12345678-ABCD-4000-A000-000000000001" then
           set s to current session of w
           return {id of w, tty of s, (count of sessions of current tab of w), rows of s, columns of s, bounds of w}
          end if
         end repeat
         return "not visible"
        end tell')" = '52, /dev/ttys007, 1, 58, 204, 1, 45, 2057, 1330'
        /usr/bin/swift - <<'SWIFT'
        import AppKit
        import ScreenCaptureKit
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.windowID == 52 && $0.owningApplication?.bundleIdentifier == "com.googlecode.iterm2" && $0.frame.width == 2056 && $0.frame.height == 1285 }) else {fatalError("window changed")}
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.sourceRect = CGRect(x:0,y:1161,width:2056,height:124)
        config.width = 2056
        config.height = 124
        let img = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pi-footer-"+UUID().uuidString+".png")
        try NSBitmapImageRep(cgImage:img).representation(using:.png,properties:[:])!.write(to:url,options:.withoutOverwriting)
        print(url.path)
        SWIFT
        """
        precondition(valid(capture, scope, captureRisk))
        for changed in ["12345678", "52,", "ttys007", "bottom=124"] {
            precondition(!valid(capture, scope.replacingOccurrences(of: changed, with: changed + "1"), captureRisk))
        }
        for bad in [capture + "\npwd", capture.replacingOccurrences(of: "y:1161", with: "y:0"),
                    capture.replacingOccurrences(of: "withoutOverwriting", with: "atomic"),
                    capture.replacingOccurrences(of: "windowID == 52", with: "windowID == 53")] {
            precondition(!valid(bad, scope, captureRisk))
        }
        precondition(!valid(capture.replacingOccurrences(of: ", 1, 58,", with: ", 2, 58,"),
                            scope.replacingOccurrences(of: ", 1, 58,", with: ", 2, 58,"), captureRisk))
        let oversized = capture.replacingOccurrences(of: "124", with: "201").replacingOccurrences(of: "1161", with: "1084")
        precondition(!valid(oversized, scope.replacingOccurrences(of: "124", with: "201"),
                            captureRisk.replacingOccurrences(of: "124", with: "201")))
    }

    static func piRuleApprovals() throws {
        func parse(_ operation: String, _ scope: String, _ risk: String, tool: String = "bash",
                   terminal: Bool = false) -> PendingApproval? {
            let data = try! piTerminalPayload(operation, scope: scope, risk: risk, terminalOnly: terminal, tool: tool)
            return PermissionBridge.makeRequest(data, client: .pi)
        }

        let base = "/Users/example/project/Sources"
        func directory(_ dirs: [String], terminalOnly: Bool = false, tool: String = "edit") -> PendingApproval? {
            let file = base + "/Main.swift"
            let data = try! piTerminalPayload("\"\(file)\" · 替换 1 处", scope: file, risk: "跨工程编辑", terminalOnly: terminalOnly, tool: tool)
            var request = try! JSONSerialization.jsonObject(with: data) as! [String:Any]
            var args = request["tool_input"] as! [String:Any]
            args["editDirectories"] = dirs
            request["tool_input"] = args
            return PermissionBridge.makeRequest(try! JSONSerialization.data(withJSONObject:request),client:.pi)
        }
        let dirGrant = directory([base,base+"/Tests"])!
        precondition(dirGrant.canAllowDirectory && dirGrant.canAllowSimilar)
        precondition(PermissionBridge.hookOutput(for:.allowDirectory,request:dirGrant) == Data("allowDirectory".utf8))
        precondition(PermissionBridge.hookOutput(for:.allowSimilar,request:dirGrant) == Data("allowSimilar".utf8))
        precondition(directory([base],terminalOnly:true) == nil)
        precondition(directory([base],tool:"write") == nil)
        for bad in [[],[base+"/other"],[base,base+"/../Other"],[base,base],[base,"/Users/example/secret"]] {
            precondition(directory(bad) == nil)
        }
        print("PASS Pi directory grant: target, limits, disabled state, distinct choice")
        let suite = "固定 Pi 测试", suiteRisk = "本轮同目标仅复用固定 Pi 测试入口；扩展代码或测试变化后重审"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cmd = "/opt/homebrew/bin/node \(home)/.pi/agent/extensions/lib/run-tests.mjs"
        func command(_ text: String) -> String {
            let data = try! JSONSerialization.data(withJSONObject: ["command": text, "timeout": 100] as [String: Any])
            return String(decoding: data, as: UTF8.self)
        }
        let valid = parse(command(cmd), suite, suiteRisk)
        precondition(valid?.canAllowSimilar == true && valid?.allowSimilarSummary == "bash(本任务同目标 固定 Pi 测试)")
        for bad in [cmd + " --help", cmd + "; pwd", cmd + "\n", cmd.replacingOccurrences(of: "/opt/homebrew/bin/node", with: "node"),
                    cmd.replacingOccurrences(of: home, with: "/other-home")] {
            precondition(parse(command(bad), suite, suiteRisk) == nil)
        }
        precondition(parse(command(cmd), suite, "普通读取") == nil)
        precondition(parse("{}", suite, suiteRisk) == nil)
        let host = "a.example.org", probeRisk = "HTTPS 状态查询：仅本轮同站点根路径 HEAD，不跟随跳转"
        let prefix = "/usr/bin/curl -q -sSI --max-time 10 -o /dev/null -w '%{http_code}' https://"
        let probe = prefix + host + "/"
        precondition(parse(probe, host, probeRisk)?.canAllowSimilar == true)
        for bad in [probe + " -L", probe + "?q=1", probe + "; pwd", probe + "\n", prefix + "b.example.org/",
                    probe.replacingOccurrences(of: "-sSI", with: "-sS")] {
            precondition(parse(bad, host, probeRisk) == nil)
        }
        for badHost in ["localhost", "a..example.org", "a.example.org:443", "x@a.example.org", "a.example.org/test"] {
            precondition(parse(prefix + badHost + "/", badHost, probeRisk) == nil)
        }

        let skill = home + "/.agents/skills/example"
        for tool in ["grep", "find"] {
            let query = "{\"path\":\"\(skill)/docs\",\"limit\":1000}"
            precondition(parse(query, skill, "只读搜索", tool: tool)?.canAllowSimilar == true)
            precondition(parse(query, skill + "2", "只读搜索", tool: tool) == nil)
            precondition(parse(query.replacingOccurrences(of: "1000", with: "1001"), skill, "只读搜索", tool: tool) == nil)
        }
        for tool in ["edit", "write"] {
            let path = "/private/tmp/abcdef/PanelTests.swift"
            let detail = "\"\(path)\" · " + (tool == "edit" ? "替换 1 处" : "写入 10 字节")
            precondition(parse(detail, path, "文件操作", tool: tool)?.canAllowSimilar == true)
            precondition(parse(detail, path + ".old", "文件操作", tool: tool) == nil)
        }
        precondition(parse(command("swift test"), "swift test", "编译测试")?.canAllowSimilar == true)
        let once = parse(command("pwd"), "未来查询", "测试")!
        precondition(!once.canAllowSimilar && once.suggestionsData == nil && once.allowSimilarSummary == nil)
        precondition(once.details.contains("pwd"))
        precondition(PermissionBridge.hookOutput(for: .allowSimilar, request: once) == nil)
        precondition(PermissionBridge.hookOutput(for: .allowDirectory, request: once) == nil)
        precondition(PermissionBridge.hookOutput(for: .allow, request: once) == Data("allow".utf8))
        precondition(PermissionBridge.hookOutput(for: .deny, request: once) == Data("deny".utf8))
        let terminal = parse(command("pwd"), "未来查询", "测试", terminal: true)!
        precondition(terminal.terminalOnly && PermissionBridge.hookOutput(for: .allow, request: terminal) == nil)
        for bad in ["", "  ", "{", "{}", "pwd\u{202E}", "a\u{0000}b", "[已隐藏]"] {
            precondition(parse(bad, "未来查询", "测试") == nil)
        }
        print("PASS Pi grants: fixed suite, HTTPS, search, files, terminal, legacy builds, single-use fallback")
    }

    static func piApprovals() throws {
        try piTerminalApprovals()
        try piRuleApprovals()
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession.pi("pi_view", pid: getpid())
        let task = AgentTaskItem(id: "pi-tab", sessionId: "pi_view", channel: .pi, modelName: "", reasoningEffort: "",
                                 tabLabel: "", title: "", detail: "", state: .waiting,
                                 terminalApp: .iterm2, terminalTargetId: "target", orphanPid: nil, approvalSession: session)
        bridge.publishSessions(DataCollector.uniqueApprovalSessions(in: [task]))
        bridge.start { [weak bridge] in
            guard let bridge, let request = bridge.pendingRequests().first else { return }
            precondition(request.session == session)
            precondition(DataCollector.applyingApprovals([request], to: [task]).first?.approvals == [request])
            let once = request.tool == "bash" && request.details.contains("未来查询")
            if once { precondition(!bridge.submit(.allowSimilar, for: request)) }
            let scoped = request.tool == "edit" || (request.tool == "bash" && !once)
            if scoped {
                precondition(request.canAllowSimilar && request.allowSimilarSummary?.contains("本任务同目标") == true)
            } else {
                precondition(!request.canAllowSimilar)
            }
            let decision: ApprovalChoice = scoped ? .allowSimilar : (once ? .allow : ApprovalChoice(rawValue: request.tool)!)
            precondition(bridge.submit(decision, for: request))
            precondition(!bridge.submit(.allow, for: request))
        } onMissingSession: { done in done() }

        for (choice, expected) in [("edit", "allowSimilar"), ("bash", "allowSimilar"), ("suite", "allowSimilar"),
                                   ("unknown", "allow"), ("allow", "allow"), ("deny", "deny"), ("terminal", "terminal")] {
            let hook = Process(), input = Pipe(), output = Pipe()
            hook.executableURL = Bundle.main.executableURL
            hook.arguments = ["--test-pi", root.path]
            hook.standardInput = input
            hook.standardOutput = output
            try hook.run()
            let suggestions = choice == "edit" ? """
            ,
             "permission_suggestions":[{"type":"addRules","rules":[{"toolName":"edit","ruleContent":"本任务同目标 /tmp/a.ts"}],"behavior":"allow"}]
            """ : ""
            let read = "/Applications/iTerm.app/Contents/Resources/utilities/it2 session read --session 12345678-ABCD-4000-A000-000000000001 --lines 20"
            let data: Data
            switch choice {
            case "bash":
                data = try piTerminalPayload(read, scope: read, risk: "仅本轮读取此终端末尾 20 行")
            case "suite":
                let runner = FileManager.default.homeDirectoryForCurrentUser.path + "/.pi/agent/extensions/lib/run-tests.mjs"
                data = try piTerminalPayload("{\"command\":\"/opt/homebrew/bin/node \(runner)\",\"timeout\":100}",
                    scope: "固定 Pi 测试", risk: "本轮同目标仅复用固定 Pi 测试入口；扩展代码或测试变化后重审")
            case "unknown":
                data = try piTerminalPayload(#"{"command":"pwd"}"#, scope: "未来查询", risk: "未来查询")
            default:
                data = Data("""
                {"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"\(choice)",
                 "tool_input":{"risk":"普通文件修改","operation":"目标：/tmp/a.ts"}\(suggestions)}
                """.utf8)
            }
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            hook.waitUntilExit()
            precondition(hook.terminationStatus == 0 && bridge.pendingRequests().isEmpty)
            precondition(output.fileHandleForReading.readDataToEndOfFile() == Data(expected.utf8))
        }

        let highRisk = Data(#"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"Shell 高危","operation":"git push"}}"#.utf8)
        let request = PermissionBridge.makeRequest(highRisk, client: .pi)
        precondition(request?.session == .pi("pi_view", pid: getppid()) && request?.canAllowSimilar == false)
        precondition(PermissionBridge.makeRequest(Data(repeating: 32, count: 16385), client: .pi) == nil)
        let invalid = Data(#"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"Shell","operation":"git push"},"permission_suggestions":[{}]}"#.utf8)
        precondition(PermissionBridge.makeRequest(invalid, client: .pi) == nil)
        precondition(request.flatMap { PermissionBridge.hookOutput(for: .allowSimilar, request: $0) } == nil)

        let roValid = Data(#"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /Users/tester/docs\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /Users/tester"}],"behavior":"allow"}]}"#.utf8)
        let roReq = PermissionBridge.makeRequest(roValid, client: .pi)
        precondition(roReq?.canAllowSimilar == true && roReq?.allowSimilarSummary?.contains("只读查询 /Users/tester") == true)
        for bad in [
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /"}],"behavior":"allow"}]}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /etc\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /etc"}],"behavior":"allow"}]}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"cat /Users/tester/.ssh/config\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /Users/tester/.ssh"}],"behavior":"allow"}]}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /Users/tester/Library\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /Users/tester/Library"}],"behavior":"allow"}]}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /Users/tester\\ngit push\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /Users/tester"}],"behavior":"allow"}]}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"bash","tool_input":{"risk":"只读 Shell 查询","operation":"{\"command\":\"ls /Users/tester/../etc\"}"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"bash","ruleContent":"本任务同目标 只读查询 /Users/tester/../etc"}],"behavior":"allow"}]}"#
        ] {
            precondition(PermissionBridge.makeRequest(Data(bad.utf8), client: .pi) == nil, bad)
        }
    }

    static func panelSocketRecovery() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let path = root.appendingPathComponent("panel.sock")
        bridge.start {} onMissingSession: { done in done() }
        precondition(bridge.checkPanel(pid: getpid()))
        for item in [path, root] {
            try FileManager.default.removeItem(at: item)
            precondition(!bridge.checkPanel(pid: getpid()))
            bridge.publishTasks([])
            for _ in 0..<100 {
                if bridge.checkPanel(pid: getpid()) { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            precondition(bridge.checkPanel(pid: getpid()))
            precondition(bridge.pendingRequests().isEmpty)
        }
        try FileManager.default.removeItem(at: path)
        try Data("unrelated".utf8).write(to: path)
        bridge.publishTasks([])
        precondition((try? Data(contentsOf: path)) == Data("unrelated".utf8))
        print("PASS panel socket and cache recovery; retained foreign file")
    }

    static func largeApprovals() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        bridge.publishSessions([ApprovalSession(client: .codex, id: "large")])
        bridge.start {} onMissingSession: { done in done() }

        func startHook(_ data: Data) throws -> (Process, Pipe) {
            let hook = Process(), input = Pipe(), output = Pipe()
            hook.executableURL = Bundle.main.executableURL
            hook.arguments = ["--test-hook", root.path]
            hook.standardInput = input
            hook.standardOutput = output
            try hook.run()
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            return (hook, output)
        }
        func waitForRequest() -> PendingApproval? {
            for _ in 0..<300 {
                if let request = bridge.pendingRequests().first { return request }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return nil
        }
        func waitForFileRemoval(_ url: URL) {
            for _ in 0..<100 where FileManager.default.fileExists(atPath: url.path) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            precondition(!FileManager.default.fileExists(atPath: url.path))
        }
        func behavior(_ output: Pipe) -> String? {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let hook = json?["hookSpecificOutput"] as? [String: Any]
            let decision = hook?["decision"] as? [String: Any]
            return decision?["behavior"] as? String
        }

        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": "large", "cwd": "/tmp",
            "tool_name": "Bash",
            "tool_input": ["command": "begin-" + String(repeating: "中", count: 6000) + "-end"],
        ])
        precondition(payload.count > 16 * 1024)

        // The full request is visible, but a changed file cannot be approved.
        let approved = try startHook(payload)
        let request = waitForRequest()!
        precondition(request.details.contains("begin-") && request.details.contains("-end"))
        precondition(request.detailsReference?.bytes == payload.count)
        precondition(request.detailsReference?.sha256.count == 64)
        let file = PermissionBridge.largeRequestURL(root: root, id: request.id)
        let storedPayload = try Data(contentsOf: file)
        precondition(storedPayload == payload)
        try Data("tampered".utf8).write(to: file)
        precondition(!bridge.submit(.allow, for: request))
        try payload.write(to: file)
        precondition(bridge.submit(.allow, for: request))
        approved.0.waitUntilExit()
        precondition(behavior(approved.1) == "allow")
        waitForFileRemoval(file)

        // Cancelling the hook also removes its private payload.
        let cancelled = try startHook(payload)
        let cancelledRequest = waitForRequest()!
        let cancelledFile = PermissionBridge.largeRequestURL(root: root, id: cancelledRequest.id)
        cancelled.0.terminate()
        cancelled.0.waitUntilExit()
        waitForFileRemoval(cancelledFile)

        // An excessive request is explicitly denied instead of waiting in a terminal.
        let oversized = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "session_id": "large", "cwd": "/tmp",
            "tool_name": "Bash",
            "tool_input": ["command": String(repeating: "x", count: 4 * 1024 * 1024)],
        ])
        let denied = try startHook(oversized)
        denied.0.waitUntilExit()
        precondition(behavior(denied.1) == "deny")
        precondition(bridge.pendingRequests().isEmpty)
    }

    static func piApprovalRecovery() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession.pi("original", pid: getpid())
        let changed = DispatchSemaphore(value: 0)
        bridge.publishSessions([session])
        bridge.start { changed.signal() } onMissingSession: { done in done() }
        for cancel in [false, true] {
            let hook = Process(), input = Pipe(), output = Pipe()
            hook.executableURL = Bundle.main.executableURL
            hook.arguments = ["--test-pi", root.path]
            hook.standardInput = input
            hook.standardOutput = output
            try hook.run()
            defer { if hook.isRunning { hook.terminate() } }
            let data = Data("""
            {"hook_event_name":"PermissionRequest","session_id":"original","cwd":"hidden","tool_name":"pi",
             "terminal_only":true,"tool_input":{"risk":"local","operation":"check in terminal"}}
            """.utf8)
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            precondition(changed.wait(timeout: .now() + 3) == .success)
            let request = bridge.pendingRequests().first!
            precondition(request.terminalOnly && !bridge.submit(.allow, for: request))
            precondition(PermissionBridge.hookOutput(for: .allow, request: request) == nil)
            precondition(PermissionBridge.hookOutput(for: .deny, request: request) == Data("deny".utf8))
            bridge.publishSessions([])
            precondition(bridge.pendingRequests().isEmpty)
            precondition(!bridge.submit(.terminal, for: request))
            bridge.publishSessions([.pi("another", pid: getpid()), .pi("original", pid: getpid()+1)])
            // Span multiple bridge poll intervals; no session may inherit this request.
            precondition(changed.wait(timeout: .now() + 0.5) == .timedOut)
            precondition(hook.isRunning && bridge.pendingRequests().isEmpty)
            if cancel {
                hook.terminate()
            } else {
                bridge.publishSessions([session])
                precondition(bridge.pendingRequests() == [request])
                precondition(bridge.submit(.terminal, for: request))
                precondition(!bridge.submit(.terminal, for: request))
            }
            precondition(changed.wait(timeout: .now() + 3) == .success)
            hook.waitUntilExit()
            bridge.publishSessions([session])
            precondition(bridge.pendingRequests().isEmpty)
            precondition(output.fileHandleForReading.readDataToEndOfFile() == Data((cancel ? "" : "terminal").utf8))
        }
    }

    static func sessionDiscovery() throws {
        // Use a short, private socket path and the same signed test executable on both ends.
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession(client: .codex, id: "new")
        let scanned = DispatchSemaphore(value: 0)
        let matched = DispatchSemaphore(value: 0)
        bridge.start { [weak bridge] in
            guard let bridge, let request = bridge.pendingRequests().first else { return }
            precondition(request.session == session)
            matched.signal()
            precondition(bridge.submit(ApprovalChoice(rawValue: request.tool)!, for: request))
        } onMissingSession: { [weak bridge] done in
            bridge?.publishSessions([session])
            scanned.signal()
            done()
        }

        let script = root.appendingPathComponent("title")
        let received = root.appendingPathComponent("received")
        try Data("""
        #!/bin/sh
        [ "$1" = resolved ] || exit 1
        cat > "$0.input" && mv "$0.input" "$(dirname "$0")/received"
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        func send(_ id: String, _ choice: ApprovalChoice = .terminal) throws -> Process {
            let hook = Process()
            hook.executableURL = Bundle.main.executableURL
            hook.arguments = ["--test-hook", root.path]
            let input = Pipe()
            hook.standardInput = input
            hook.standardOutput = Pipe()
            try hook.run()
            input.fileHandleForWriting.write(Data("""
            {"hook_event_name":"PermissionRequest","session_id":"\(id)","cwd":"/tmp","tool_name":"\(choice.rawValue)","tool_input":{"value":1}}
            """.utf8))
            input.fileHandleForWriting.closeFile()
            return hook
        }
        for (id, shouldScan, shouldMatch) in [("new", true, true), ("new", false, true), ("unknown", true, false)] {
            let hook = try send(id)
            hook.waitUntilExit()
            precondition(hook.terminationStatus == 0 && bridge.pendingRequests().isEmpty)
            precondition((scanned.wait(timeout: .now()) == .success) == shouldScan)
            precondition((matched.wait(timeout: .now()) == .success) == shouldMatch)
            precondition(!FileManager.default.fileExists(atPath: received.path))
        }
        for choice in [ApprovalChoice.allow, .deny] {
            let hook = try send("new", choice)
            hook.waitUntilExit()
            let output = (hook.standardOutput as! Pipe).fileHandleForReading.readDataToEndOfFile()
            let json = try JSONSerialization.jsonObject(with: output) as! [String: Any]
            let result = json["hookSpecificOutput"] as! [String: Any]
            precondition((result["decision"] as? [String: String])?["behavior"] == choice.rawValue)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: received.path) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let original = try JSONSerialization.jsonObject(with: Data(contentsOf: received)) as! [String: Any]
            precondition(original["tool_name"] as? String == choice.rawValue && original["decision"] == nil)
            try FileManager.default.removeItem(at: received)
        }
    }

    static func foregroundBindings(_ dir: URL) throws {
        typealias Meta = DataCollector.ClaudeSessionMeta
        let pid = getpid()
        func meta(_ sid: String, bg: String? = nil, parked: String? = nil) -> Meta {
            Meta(pid: bg == nil ? pid : pid+1, sessionId: sid, cwd: "/same", name: "same",
                 kind: bg == nil ? "interactive" : "bg", status: "idle", jobId: bg, parkedJobId: parked)
        }
        func resolve(_ entries: [Meta]) -> String? {
            DataCollector.nativeSession(kind: "claude", pid: pid, target: "a", runtime: nil, claude: entries)
        }
        let front = meta("front", parked: "job"), bg = meta("managed", bg: "job")
        precondition(resolve([meta("direct")]) == "direct")
        precondition(resolve([front]) == nil)
        precondition(resolve([front, bg]) == "managed")
        precondition(resolve([front, bg, meta("other", bg: "job")]) == nil)
        precondition(resolve([front, meta("foreign", bg: "unrelated")]) == nil)
        let root = DataCollector.AgentRuntime.directory(home: dir)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for kind in ["pi", "opencode"] {
            let file = root.appendingPathComponent("\(kind)-\(pid).json")
            try Data(#"{"sessionID":"ses_test","state":"done","version":2,"epoch":"v2","terminalID":"target"}"#.utf8).write(to: file)
            let runtime = DataCollector.AgentRuntime.read(pid: pid, home: dir, pi: kind == "pi")
            for target in ["target", "other"] {
                let sid = DataCollector.nativeSession(kind: kind, pid: pid, target: target, runtime: runtime, claude: [])
                precondition(sid == (target == "target" ? "ses_test" : nil))
            }
            try Data(#"{"sessionID":"legacy","state":"idle"}"#.utf8).write(to: file)
            let legacy = DataCollector.AgentRuntime.read(pid: pid, home: dir, pi: kind == "pi")
            precondition(legacy?.sessionID == "legacy")
            precondition(DataCollector.nativeSession(kind: kind, pid: pid, target: "target", runtime: legacy, claude: []) == nil)
            for sample in [
                #"{"sessionID":"ses_test","state":"idle","version":2,"epoch":"v2"}"#,
                #"{"sessionID":"ses_test","state":"idle","version":2,"terminalID":"target"}"#,
                #"{"sessionID":"ses_test","state":"idle","terminalID":"target","epoch":"v2"}"#,
                #"{"sessionID":"ses_test","state":"idle","version":3,"terminalID":"target","epoch":"v3"}"#
            ] {
                try Data(sample.utf8).write(to: file, options: .atomic)
                let unverified = DataCollector.AgentRuntime.read(pid: pid, home: dir, pi: kind == "pi")
                precondition(DataCollector.nativeSession(kind: kind, pid: pid, target: "target", runtime: unverified, claude: []) == nil)
            }
        }
    }

    static func ghosttyOwnership(_ dir: URL) throws {
        let runtime = dir.appendingPathComponent("claude-title-owner1")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false)
        func read() -> String? { DataCollector.ghosttySession("owner1", tty: "ttys001", pid: getpid(), tmpDir: dir) }
        let tty = runtime.appendingPathComponent("tty")
        let pid = runtime.appendingPathComponent("codex_pid")
        precondition(read() == nil)
        try Data("/dev/ttys002".utf8).write(to: tty)
        precondition(read() == nil)
        try Data("/dev/ttys001".utf8).write(to: tty)
        precondition(read() == "owner1")
        try Data("\(getpid()+1)".utf8).write(to: pid)
        precondition(read() == nil)
        try Data("\(getpid())\n".utf8).write(to: pid)
        precondition(read() == "owner1")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: tty.path)
        precondition(read() == nil)
    }

    static func ghosttyApprovals() {
        let session = ApprovalSession(client: .codex, id: "same")
        func task(_ target: String?) -> AgentTaskItem {
            AgentTaskItem(id: target ?? "ttys001", sessionId: session.id, channel: .codex, modelName: "", reasoningEffort: "",
                          tabLabel: "", title: "", detail: "", state: .running, terminalApp: .ghostty,
                          terminalTargetId: target, orphanPid: nil, approvalSession: session)
        }
        precondition(DataCollector.uniqueApprovalSessions(in: [task("ok")]) == [session])
        precondition(DataCollector.uniqueApprovalSessions(in: [task(nil)]).isEmpty)
        precondition(DataCollector.uniqueApprovalSessions(in: [task("ok"), task(nil)]).isEmpty)
        let request = PendingApproval(id: UUID(), session: session, cwd: "/", tool: "test", details: "",
                                      createdAt: Date(), suggestionsData: nil, allowSimilarSummary: nil)
        precondition(DataCollector.applyingApprovals([request], to: [task(nil)]) == [task(nil)])
        precondition(DataCollector.applyingApprovals([request], to: [task("ok")]).first?.displayedState == .waiting)
    }

    static func recentReplies(_ dir: URL) throws {
        // Claude JSONL: deduplicates by message.id and returns newest 3
        let claude = dir.appendingPathComponent("claude.jsonl")
        let claudeLines = [
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"第一轮"}]}}"#,
            #"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"第二轮"}]}}"#,
            #"{"type":"assistant","message":{"id":"m3","content":[{"type":"text","text":"第三轮"}]}}"#,
            #"{"type":"assistant","message":{"id":"m4","content":[{"type":"text","text":"第四轮"}]}}"#,
            #"{"type":"assistant","message":{"id":"m4","content":[{"type":"text","text":"第四轮"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(claudeLines.utf8).write(to: claude)
        precondition(DataCollector.extractRecentAssistantReplies(fromJSONL: claude.path, kind: "claude", limit: 3) == ["第四轮", "第三轮", "第二轮"])

        // Codex JSONL: parses response_item + event_msg and deduplicates adjacent duplicates
        let codex = dir.appendingPathComponent("codex.jsonl")
        let codexLines = [
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"旧回复"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"中间回复"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"最新回复"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"最新回复"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(codexLines.utf8).write(to: codex)
        precondition(DataCollector.extractRecentAssistantReplies(fromJSONL: codex.path, kind: "codex", limit: 3) == ["最新回复", "中间回复", "旧回复"])

        // Pi JSONL
        let pi = dir.appendingPathComponent("pi.jsonl")
        let piLines = [
            #"{"type":"message","message":{"role":"user","content":[{"type":"text","text":"问"}]}}"#,
            #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Pi回复1"}]}}"#,
            #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Pi回复2"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(piLines.utf8).write(to: pi)
        precondition(DataCollector.extractRecentAssistantReplies(fromJSONL: pi.path, kind: "pi", limit: 3) == ["Pi回复2", "Pi回复1"])

        // OpenCode SQLite: session_message + session_part
        let ocDB = dir.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        precondition(sqlite3_open(ocDB.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func exec(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        exec("CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER)")
        exec("CREATE TABLE session_part(message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, data TEXT)")
        exec("INSERT INTO session_message VALUES ('m1','ses_1','assistant',1),('m2','ses_1','assistant',2),('m3','ses_1','user',3),('m4','ses_1','assistant',4)")
        exec(#"INSERT INTO session_part VALUES ('m1','ses_1',0,'text','{"type":"text","text":"OC-1"}'),('m2','ses_1',0,'text','{"type":"text","text":"OC-2a"}'),('m2','ses_1',1,'text','{"type":"text","text":"OC-2b"}'),('m4','ses_1',0,'text','{"type":"text","text":"OC-3"}')"#)
        precondition(DataCollector.extractOpenCodeAssistantReplies(dbURL: ocDB, sessionId: "ses_1", limit: 3) == ["OC-3", "OC-2a\nOC-2b", "OC-1"])

        // Paginated history (chronological oldest -> newest, lazy load upward)
        let p1 = DataCollector.extractJSONLSessionHistory(from: claude.path, kind: "claude", before: 0, limit: 2)
        precondition(p1.messages.map(\.text) == ["第三轮", "第四轮"] && p1.nextBefore == 2 && p1.hasMore)
        let p2 = DataCollector.extractJSONLSessionHistory(from: claude.path, kind: "claude", before: p1.nextBefore, limit: 2)
        precondition(p2.messages.map(\.text) == ["第一轮", "第二轮"] && p2.nextBefore == 4 && !p2.hasMore)

        let piPage = DataCollector.extractJSONLSessionHistory(from: pi.path, kind: "pi", before: 0, limit: 10)
        precondition(piPage.messages.map(\.role) == ["user", "assistant", "assistant"] && !piPage.hasMore)

        exec(#"INSERT INTO session_part VALUES ('m3','ses_1',0,'text','{"type":"text","text":"用户提问"}')"#)
        let ocP1 = DataCollector.extractOpenCodeSessionHistory(dbURL: ocDB, sessionId: "ses_1", before: 0, limit: 2)
        precondition(ocP1.messages.map(\.text) == ["用户提问", "OC-3"] && ocP1.hasMore && ocP1.nextBefore == 2)
        let ocP2 = DataCollector.extractOpenCodeSessionHistory(dbURL: ocDB, sessionId: "ses_1", before: ocP1.nextBefore, limit: 2)
        precondition(ocP2.messages.map(\.text) == ["OC-1", "OC-2a\nOC-2b"] && !ocP2.hasMore)
    }

    static func codexDisplayContinuity() throws {
        let sid = UUID().uuidString, otherSID = UUID().uuidString, target = UUID().uuidString
        let stem = "iterm-\(target):codex:42:100"
        func verified(_ sessionID: String) -> AgentTaskItem {
            AgentTaskItem(
                id: "\(stem):\(sessionID):lease:old", sessionId: sessionID, channel: .codex,
                modelName: "model", reasoningEffort: "high", tabLabel: "Tab 2 · old",
                title: "原任务", detail: "Codex 执行中", state: .done,
                terminalApp: .iterm2, terminalTargetId: target, orphanPid: nil,
                approvalSession: ApprovalSession(client: .codex, id: sessionID), agentKind: "codex"
            )
        }
        func unidentified() -> AgentTaskItem {
            AgentTaskItem(
                id: "\(stem)::", sessionId: "", channel: .codex, modelName: "", reasoningEffort: "",
                tabLabel: "Tab 2 · codex", title: "未确认当前会话", detail: "远程操作暂停。可从全部历史会话中查找记录。",
                state: .running, terminalApp: .iterm2, terminalTargetId: nil, orphanPid: nil, agentKind: "codex"
            )
        }
        let previous = verified(sid)
        let merged = DataCollector.codexDisplayOnly(unidentified(), previousTasks: [previous], processStem: stem, targetId: target)
        precondition(merged.sessionId == sid && merged.title == previous.title && merged.tabLabel == unidentified().tabLabel)
        precondition(merged.state == .running && merged.detail == DataCollector.codexSyncInterruptedDetail)
        precondition(merged.terminalTargetId == nil && merged.approvalSession == nil && merged.approvals.isEmpty)
        precondition(PermissionBridge.routes([merged]).isEmpty && DataCollector.uniqueApprovalSessions(in: [merged]).isEmpty)

        // A later sample may retain display identity, but never acquire a route from the carried card.
        let carried = DataCollector.codexDisplayOnly(unidentified(), previousTasks: [merged], processStem: stem, targetId: target)
        precondition(carried.sessionId == sid && carried.terminalTargetId == nil && carried.approvalSession == nil)
        let changedProcess = DataCollector.codexDisplayOnly(unidentified(), previousTasks: [previous], processStem: stem + "x", targetId: target)
        let changedTarget = DataCollector.codexDisplayOnly(unidentified(), previousTasks: [previous], processStem: stem, targetId: UUID().uuidString)
        precondition(changedProcess.sessionId.isEmpty && changedTarget.sessionId.isEmpty)
        var unverified = previous
        unverified.terminalTargetId = nil
        unverified.approvalSession = nil
        precondition(DataCollector.codexDisplayOnly(unidentified(), previousTasks: [unverified], processStem: stem, targetId: target).sessionId.isEmpty)
        precondition(DataCollector.codexDisplayOnly(unidentified(), previousTasks: [previous, verified(otherSID)], processStem: stem, targetId: target).sessionId.isEmpty)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedSessionsStore(fileURL: dir.appendingPathComponent("pins.json"))
        precondition(store.setPinned(previous, true).saved)
        let cards = store.merging([merged])
        precondition(cards.count == 1 && cards[0].id == merged.id && !cards[0].id.hasPrefix("pinned-"))
        precondition(store.merging([carried]).count == 1)
        precondition(store.merging([previous]).count == 1)
    }

    static func recoveryGuards() throws {
        typealias R = CodexRecovery
        let sid = UUID().uuidString, tab = UUID().uuidString, other = UUID().uuidString
        let view = R.View(pid:getpid(),slot:2,terminalID:tab,tty:"/dev/ttys016",instance:"instance",
                          sessionID:sid,epoch:"old",publisher:getpid())
        let profile = Data("[tui]\nstatus_line_provider = { server = \"claude_statusline\", tool = \"statusline_2\" }\n".utf8)
        precondition(R.validProfile(profile, slot:2) && !R.validProfile(profile, slot:1))
        precondition(!R.validProfile(profile + Data("extra = 1\n".utf8),slot:2))
        func context(active: Bool = false, focused: String? = nil, tmux: Bool = false,
                     panes: Int = 1, state: String = "idle", turn: Bool = false, bg: Int = 0, duplicate: Bool = false) throws -> Bool {
            let status: [String:Any] = ["status":state, "turn_open":turn, "background_tasks":bg]
            let row: [String:Any] = ["id":tab,"tty":view.tty,"is_tmux":tmux,"window_id":"window","tab_id":"two",
                                     "rows":40,"cols":120,"formatted":String(decoding:try JSONSerialization.data(withJSONObject:status),as:UTF8.self)]
            let list = String(decoding:try JSONSerialization.data(withJSONObject:duplicate ? [row,row]:[row]),as:UTF8.self)
            let tabs: [[String:Any]] = [["window_id":"window","id":"two","is_active":active,"sessions":panes]]
            return R.background(list,tabs:tabs,focus:"Current tab: one\nCurrent session: \(focused ?? other)",view:view,profile:profile) != nil
        }
        let normal = try context()
        precondition(normal)
        let rejected = try [context(active:true),context(focused:tab),context(focused:""),context(tmux:true),
                            context(panes:2),context(state:"waiting"),context(state:"working"),context(turn:true),
                            context(bg:1),context(duplicate:true)]
        precondition(!rejected.contains(true))
        let warning = "Status line timed out · /statusline"
        let idle = "› Ask Codex to do anything\n\(warning)\n← for agents · ? for shortcuts"
        let idleOneWarn = "› Ask Codex to do anything\n\(warning)\n← for agents · ? for shortcuts   ⚠ 1 warning · f2 to view"
        let idleMultiWarn = "› Ask Codex to do anything\n\(warning)\n← for agents · ? for shortcuts        ⚠ 2 warnings · f2 to view"
        let idleNulCells = "›\u{0}Ask Codex to do anything\n\u{0}Status\u{0}line\u{0}timed\u{0}out\u{0}·\u{0}/statusline\n\u{0}←\u{0}for\u{0}agents\u{0}·\u{0}?\u{0}for\u{0}shortcuts\u{0}\u{0}\u{0}⚠\u{0}2 warnings\u{0}·\u{0}f2\u{0}to\u{0}view"
        precondition(R.matches(.idle, text: idleOneWarn, sid: sid, slot: 2))
        precondition(R.matches(.idle, text: idleMultiWarn, sid: sid, slot: 2))
        precondition(R.matches(.idle, text: idleNulCells, sid: sid, slot: 2))
        precondition(!R.matches(.idle, text: idleNulCells.replacingOccurrences(of: "Ask Codex to do anything", with: "draft"), sid: sid, slot: 2))
        precondition(!R.matches(.idle, text: "› Ask Codex to do anything\n\(warning)\n← for agents · ? for shortcuts   ⚠ 0 warnings · f2 to view", sid: sid, slot: 2))
        let status = "› /status   show current session configuration and token usage\n› /status\n" + warning
        let header = ">_ Session status     v0.177.4\nOverview   Configuration   Session\n"
        let footer = "\n←/→ tabs · ↑/↓/j/k select · c copy all · esc close"
        let upgradedHeader = header.replacingOccurrences(of: "v0.177.4", with: "v0.180.0")
        precondition(R.matches(.overview, text: upgradedHeader+"Server: Local"+footer, sid: sid, slot: 2))
        for invalidHeader in [
            header.replacingOccurrences(of: "v0.177.4", with: "v0.180"),
            header.replacingOccurrences(of: "v0.177.4", with: "v0.180.0-extra"),
            header.replacingOccurrences(of: "v0.177.4", with: "v0.180.0 extra"),
            header.replacingOccurrences(of: ">_ Session status", with: "Session status")
        ] {
            precondition(!R.matches(.overview, text: invalidHeader+"Server: Local"+footer, sid: sid, slot: 2))
        }
        let selector = "Configure Status Line\n› Choose a status line provider\nenter select · esc back"
        let provider = "Select a status line provider\n› 1. Claude-style statusline (current)  claude_statusline / statusline_2\n2. Default status line\nenter select · esc back"
        let frames = [idle,status,header+"Server: Local"+footer,header+"Directory: test"+footer,
                      header+"Session: "+sid+footer,idle,
                      "› /statusline  configure which items appear in the status line\n› /statusline\n"+warning,
                      selector,provider,selector]
        let keys = ["/status","\r","\u{1b}[C","\u{1b}[C","\u{1b}","/statusline","\r","\r","\r","\u{1b}"]
        func run(_ samples: [String], missing: Int? = nil, changed: Int? = nil, stop: Int? = nil) -> [String] {
            var reads = 0, actions: [String] = []
            let result = R.run(sid:sid,slot:2,sample:{
                defer { reads += 1 }
                if reads == missing { return nil }
                return samples[reads / 2] + (reads == changed ? "!" : "")
            }, write:{ key in
                guard actions.count != stop else { return false }
                actions.append(key);return true
            },pause:{ _ in })
            precondition(result == (actions == keys))
            return actions
        }
        precondition(run(frames)==keys)
        for i in frames.indices {
            precondition(run(frames,missing:2*i) == Array(keys.prefix(i)))
            precondition(run(frames,missing:2*i+1) == Array(keys.prefix(i)))
            precondition(run(frames,changed:2*i+1) == Array(keys.prefix(i)))
            precondition(run(frames,stop:i) == Array(keys.prefix(i)))
        }
        for (index,bad) in [(0,idle.replacingOccurrences(of:"Ask Codex to do anything",with:"draft")),
                            (0,idle.replacingOccurrences(of:warning,with:"Status line loading")),
                            (1,status.replacingOccurrences(of:"› /status\n",with:"› /status and text\n")),
                            (4,header+"Session: "+other+footer),(4,header+"Session: "+sid+"\nSession: "+other+footer),
                            (6,frames[6].replacingOccurrences(of:"› /statusline\n",with:"› /statusline draft\n")),
                            (8,provider.replacingOccurrences(of:"statusline_2",with:"statusline_20")),
                            (8,provider.replacingOccurrences(of:"(current)",with:"(old)"))] {
            var badFrames = frames;badFrames[index] = bad
            precondition(run(badFrames) == Array(keys.prefix(index)))
        }
        func stopped(_ samples: [String?], allowWrite: Bool = true) -> (stage: String, reason: String) {
            var reads = 0, stage = "", reason = ""
            let result = R.run(sid:sid,slot:2,sample:{
                let value = reads < samples.count ? samples[reads] : nil
                reads += 1
                return value
            },write:{ _ in allowWrite },pause:{ _ in },onStop:{ stage = $0; reason = $1 })
            precondition(!result && !stage.isEmpty && !reason.isEmpty)
            return (stage,reason)
        }
        var stop = stopped([nil])
        precondition(stop.stage == "idle" && stop.reason == "first_sample_unavailable")
        stop = stopped(["not the idle page"])
        precondition(stop.stage == "idle" && stop.reason == "page_mismatch")
        stop = stopped([idle,nil])
        precondition(stop.stage == "idle" && stop.reason == "second_sample_unavailable")
        stop = stopped([idle,idle+"!"])
        precondition(stop.stage == "idle" && stop.reason == "frame_changed")
        stop = stopped([idle,idle],allowWrite:false)
        precondition(stop.stage == "idle" && stop.reason == "write_rejected")
        var invalidStage = "", invalidReason = ""
        precondition(!R.run(sid:"invalid",slot:2,sample:{ nil },write:{ _ in false },pause:{ _ in },onStop:{
            invalidStage = $0; invalidReason = $1
        }))
        precondition(invalidStage == "identity" && invalidReason == "invalid")

        let root = URL(fileURLWithPath:"/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let panel = PermissionBridge(root:root)
        precondition(panel.quietGeneration == nil)
        panel.start {} onMissingSession: { done in done() }
        guard let initial = panel.quietGeneration, let lease = panel.recoveryLease() else { fatalError("quiet guard") }
        defer { close(lease) }
        let deployment = open(root.appendingPathComponent("switch.lock").path,O_RDWR)
        precondition(deployment >= 0 && flock(deployment,LOCK_EX|LOCK_NB) != 0)
        close(deployment)
        precondition(panel.checkPanel(pid:getpid()))
        for _ in 0..<100 where panel.quietGeneration == nil { Thread.sleep(forTimeInterval:0.01) }
        precondition(panel.quietGeneration != nil && panel.quietGeneration != initial)
        print("Recovery: 10 stages, 40 interruptions, 8 bad frames, 10 unsafe targets and connection guard passed")
    }

    static func sharedCodexBindings() {
        typealias View = DataCollector.CodexRegistration
        let pid = getpid()
        let view = View(pid: pid, slot: 2, terminalID: "T", tty: "/dev/ttys009",
                        instance: "lease", sessionID: "original", epoch: "v1", publisher: 10)
        func lease(_ instance: String) -> View {
            View(pid: pid, slot: 2, terminalID: "T", tty: "/dev/ttys009",
                 instance: instance, sessionID: nil, epoch: nil, publisher: nil)
        }
        precondition(view.matches(lease("lease"), pid: pid, tty: "ttys009", target: "T"))
        precondition(!view.matches(lease("recycled"), pid: pid, tty: "ttys009", target: "T"))
        precondition(!view.matches(lease("lease"), pid: pid+1, tty: "ttys009", target: "T"))
        precondition(!view.matches(lease("lease"), pid: pid, tty: "ttys002", target: "T"))
        precondition(!view.matches(lease("lease"), pid: pid, tty: "ttys009", target: "Z"))
        let session = ApprovalSession(client: .codex, id: "original")
        func task(_ id: String, _ target: String) -> AgentTaskItem {
            AgentTaskItem(id: id, sessionId: "original", channel: .codex, modelName: "", reasoningEffort: "",
                          tabLabel: "", title: "", detail: "", state: .running, terminalApp: .iterm2,
                          terminalTargetId: target, orphanPid: nil, approvalSession: session, agentKind: "codex")
        }
        let a = task("a","T"), b = task("b","U")
        let request = PendingApproval(id: UUID(), session: session, cwd: "/", tool: "mock", details: "",
                                      createdAt: Date(), suggestionsData: nil, allowSimilarSummary: nil)
        precondition(PermissionBridge.routes([a,b])[session] == Set(["a","b"]))
        precondition(PermissionBridge.routes([a,a]).isEmpty)
        precondition(DataCollector.applyingApprovals([request], to: [a,b]).flatMap(\.approvals) == [request])
        precondition(DataCollector.applyingApprovals([request], to: [b]).flatMap(\.approvals) == [request])
        precondition(DataCollector.verifiedTask(in: [a,b], id: "a", target: "T") == a)
        precondition(DataCollector.verifiedTask(in: [a,b], id: "a", target: "U") == nil)
        precondition(DataCollector.verifiedTask(in: [task("replacement","T")], id: "a", target: "T") == nil)
    }

    static func piStalePinnedSession() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("observer-stale-pi-\(UUID().uuidString)", isDirectory: true)
        let cache = DataCollector.AgentRuntime.directory(home: home)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let sessionId = "11111111-1111-4111-8111-111111111111"
        let runtimeFile = cache.appendingPathComponent("pi-\(getpid()).json")
        try Data(#"{"sessionID":"\#(sessionId)","state":"running","provider":"catpaw"}"#.utf8)
            .write(to: runtimeFile, options: .atomic)
        func task(_ sid: String) -> AgentTaskItem {
            AgentTaskItem(
                id: "iterm-tab-7", sessionId: sid, channel: .catpaw,
                modelName: "m", reasoningEffort: "", tabLabel: "Pi · Tab 7 · ~",
                title: "任务", detail: "运行中", state: .running,
                terminalApp: .iterm2, terminalTargetId: "tab-7", orphanPid: nil,
                agentKind: "pi"
            )
        }

        let live = task(sessionId)
        let pinFile = home.appendingPathComponent("pins.json")
        let store = PinnedSessionsStore(fileURL: pinFile)
        precondition(store.setPinned(live, true).saved)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: runtimeFile.path
        )
        precondition(
            DataCollector.AgentRuntime.read(pid: getpid(), home: home, pi: true) == nil,
            "Stale Pi runtime must not supply task state"
        )
        // A pid-reused cache cannot confer a terminal or approval destination.
        precondition(DataCollector.nativeSession(kind: "pi", pid:getpid(), target:"tab-7", runtime:nil, claude:[]) == nil)
        let archived = store.merging([])
        precondition(archived.isEmpty, "Ended pinned sessions must not leave an archived card")
        let persisted = try JSONDecoder().decode([PinnedSessionEntry].self, from: Data(contentsOf: pinFile))
        precondition(
            persisted.count == 1 && persisted[0].tabLabel == live.tabLabel && persisted[0].detail == live.detail,
            "Ended sessions must not overwrite live pin metadata"
        )
        precondition(store.isPinned(live), "Pin entry survives while the session is not live")
        let merged = store.merging([live])
        precondition(merged.count == 1 && merged[0].id == live.id)

    }

    static func pinnedSessions() throws {
        func task(_ sid: String, kind: String = "codex", title: String = "title", state: TaskRunState = .running) -> AgentTaskItem {
            AgentTaskItem(
                id: "live-\(kind)-\(sid)", sessionId: sid, channel: .codex,
                modelName: "m", reasoningEffort: "high", tabLabel: "Tab \(sid)",
                title: title, detail: "detail", state: state,
                terminalApp: .iterm2, terminalTargetId: "target", orphanPid: nil,
                approvalSession: ApprovalSession(client: .codex, id: sid), agentKind: kind
            )
        }

        precondition(SessionPinning.key(agentKind: "codex", sessionId: "abc-123") == "codex:abc-123")
        precondition(SessionPinning.key(agentKind: "", sessionId: "abc") == nil)
        precondition(SessionPinning.key(agentKind: "codex", sessionId: "bad/key") == nil)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("observer-pinning-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pins.json")
        let store = PinnedSessionsStore(fileURL: file)
        let first = task("first", title: "旧标题")
        let second = task("second", kind: "pi")
        let ordinary = task("ordinary")
        precondition(store.setPinned(first, true).saved)
        precondition(store.setPinned(second, true).saved)
        precondition(store.isPinned(first) && store.isPinned(second) && !store.isPinned(ordinary))

        let live: [AgentTaskItem] = [ordinary, second, first]
        let ordered = store.merging(live)
        precondition(ordered.map { $0.sessionId } == ["first", "second", "ordinary"])
        precondition(store.merging(live).count == live.count, "Repeated merge must not duplicate live tasks")

        // Within pinned sessions, urgent states (waiting > failed > running > done)
        // float ahead of earlier-pinned idle sessions.
        let doneFirst = task("first", state: .done)
        let waitingSecond = task("second", kind: "pi", state: .waiting)
        let urgencyOrdered = store.merging([ordinary, doneFirst, waitingSecond])
        precondition(urgencyOrdered.map { $0.sessionId } == ["second", "first", "ordinary"],
                     "Urgent pinned task must sort ahead of idle pinned task")
        // Pinned sessions without a live task are omitted instead of rendered as archived cards.
        let endedAbsent = store.merging([task("second", kind: "pi", state: .done)])
        precondition(endedAbsent.map { $0.sessionId } == ["second"],
                     "Ended pinned sessions must not appear as archived cards")

        // An unpinned task with an active approval floats above pinned tasks without approvals,
        // and returns below pinned tasks once the approval is resolved.
        var ordinaryApproving = ordinary
        ordinaryApproving.approvals = [PendingApproval(
            id: UUID(), session: ApprovalSession(client: .codex, id: "ordinary"),
            cwd: "/tmp", tool: "bash", details: "ls", createdAt: Date(),
            suggestionsData: nil, allowSimilarSummary: nil
        )]
        let approvalOrdered = store.merging([ordinaryApproving, first, second])
        precondition(approvalOrdered.map { $0.sessionId } == ["ordinary", "first", "second"],
                     "Active approval must float above pinned tasks")
        let afterApproval = store.merging([ordinary, first, second])
        precondition(afterApproval.map { $0.sessionId } == ["first", "second", "ordinary"],
                     "Task must return below pinned tasks once approval is resolved")

        var updated = first
        updated = AgentTaskItem(
            id: updated.id, sessionId: updated.sessionId, channel: updated.channel,
            modelName: updated.modelName, reasoningEffort: updated.reasoningEffort,
            tabLabel: updated.tabLabel, title: "新标题", detail: updated.detail,
            state: .done, terminalApp: updated.terminalApp,
            terminalTargetId: updated.terminalTargetId, orphanPid: updated.orphanPid,
            approvalSession: updated.approvalSession, agentKind: updated.agentKind
        )
        _ = store.merging([updated])
        precondition(store.merging([]).isEmpty, "Ended pinned sessions must not leave archived cards")
        let persisted = try JSONDecoder().decode([PinnedSessionEntry].self, from: Data(contentsOf: file))
        precondition(persisted.first?.title == "新标题", "Live metadata still updates while pinned")

        let reloaded = PinnedSessionsStore(fileURL: file)
        precondition(reloaded.isPinned(first) && reloaded.isPinned(second), "Pins must survive reload")
        precondition(reloaded.unpin(key: "codex:first"))
        precondition(!reloaded.isPinned(first))
        precondition(reloaded.merging([]).isEmpty, "Unpin removes the pin entry")

        // A directory cannot be replaced by the JSON file: save must fail without changing memory state.
        let badStore = PinnedSessionsStore(fileURL: dir)
        let failed = badStore.setPinned(first, true)
        precondition(!failed.saved && !badStore.isPinned(first))
        precondition(!badStore.unpin(key: "missing"))
    }

    static func commands() {
        precondition(DataCollector.runCmd("/bin/echo", ["ok"]) == "ok\n")
        precondition(DataCollector.runCmd("/usr/bin/false", []) == nil)
        precondition(DataCollector.runCmd("/bin/sh", ["-c", "head -c 131072 /dev/zero >&2; echo ok"]) == "ok\n")
        let start = ProcessInfo.processInfo.systemUptime
        precondition(DataCollector.runCmd("/bin/sleep", ["3"], timeout: 0.1) == nil)
        precondition(ProcessInfo.processInfo.systemUptime - start < 2)
    }

    static func piForegroundHelpers() {
        typealias Front = DataCollector.ForegroundProcess
        func front(_ name: String, _ pid: Int32, _ parent: Int32, _ start: UInt64, group: Int32 = 600) -> Front {
            Front(kind: name, pid: pid, parent: parent, group: group, start: start)
        }
        let pi = front("pi", 600, 8, 10)
        let mc = front("mc", 700, 600, 20)
        let first = front("claude", 3, 700, 30) // PID wrapped; smaller is not older.
        let second = front("claude", 999, 701, 50)
        let relays: [Int32: Front] = [700: mc, 701: front("mc", 701, 600, 40)]
        func choose(_ group: [Front], _ bridges: [Int32: Front] = relays,
                    reject: Int32? = nil) -> Int32? {
            DataCollector.foregroundOwner(group, relays: bridges) { root, bridge, child in
                precondition(root.pid == pi.pid && bridge.pid == child.parent)
                return child.pid != reject
            }?.pid
        }
        // A model change may overlap two helpers, or return to a direct model.
        for group in [[pi], [first, pi], [pi, first], [second, pi, first], [pi, second], [pi]] {
            precondition(choose(group) == pi.pid)
        }
        let helpers = (0..<4).map { front("pi", 800 + Int32($0), 600, 25) }
        func withChildren(_ list: [Front], _ relay: [Int32: Front] = [:]) -> Int32? {
            DataCollector.foregroundOwner(list, relays: relay, verifyChild: { parent, child in
                parent.pid == pi.pid && helpers.contains { $0.pid == child.pid }
            }) { parent, mc, _ in parent.pid == mc.parent }?.pid
        }
        precondition(withChildren([pi] + helpers) == pi.pid)
        precondition(withChildren([pi,helpers[0],first], [700: front("mc",700,800,28)]) == pi.pid)
        precondition(withChildren([pi,helpers[0],first], relays) == pi.pid)
        precondition(withChildren([pi,front("pi",800,7,25)]) == nil)
        precondition(withChildren([pi,front("pi",800,600,9)]) == nil)
        precondition(withChildren([pi,front("pi",800,600,25,group:800)]) == nil)
        precondition(withChildren([pi,front("pi",900,600,25)]) == nil)
        let standalone = front("claude", 300, 7, 5, group: 300)
        precondition(choose([standalone]) == 300)
        precondition(choose([first]) == nil)
        precondition(choose([]) == nil)
        precondition(choose([pi, standalone]) == nil)
        precondition(choose([pi, first, standalone]) == nil)
        precondition(choose([pi, first, front("pi", 12, 600, 33)]) == nil)
        precondition(choose([pi, first, front("opencode", 12, 600, 33)]) == nil)
        precondition(choose([pi, first], [:]) == nil)
        precondition(choose([pi, first], [700: front("mc", 700, 12, 20)]) == nil)
        precondition(choose([pi, first], [700: front("mc", 700, 600, 20, group: 42)]) == nil)
        precondition(choose([pi, first], [700: front("mc", 700, 600, 31)]) == nil)
        precondition(choose([front("pi", 600, 8, 25), first]) == nil)
        precondition(choose([pi, front("claude", 3, 700, 30, group: 99)]) == nil)
        precondition(choose([front("pi", 600, 8, 10, group: 7), first]) == nil)
        precondition(choose([pi, first], reject: first.pid) == nil)
        precondition(choose([pi, first, second], reject: second.pid) == nil)
        precondition(DataCollector.nativeSession(kind: "pi", pid: pi.pid, target: "tab", runtime: nil, claude: []) == nil)

        let flags = ["-p", "--model", "test", "--no-session-persistence", "--tools", "",
                     "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands",
                     "--output-format", "stream-json"]
        precondition(DataCollector.catPawArguments(flags))
        precondition(DataCollector.catPawArguments(["--print"] + flags.dropFirst()))
        for i in flags.indices {
            var changed = flags
            changed[i] = i == 2 ? "" : "not-the-flag"
            precondition(!DataCollector.catPawArguments(changed))
        }
        precondition(!DataCollector.catPawArguments([]))
        precondition(!DataCollector.catPawArguments(["--system-prompt", flags.joined(separator: " ")]))
    }

    static func modelSwitching(_ dir: URL) throws {
        let home = dir.appendingPathComponent("model-home")
        let fm = FileManager.default
        for sub in [".claude", ".codex", ".pi/agent/extensions"] {
            try fm.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let files: [(String, String)] = [
            (".claude/settings.json", #"{"model":"deepseek-v4.1-flash[1M]","modelPicker":{"options":[{"model":"kimi-k3.1-pro[1M]","label":"kimi-k3.1-pro[1M]"},{"model":"friday/kimi-k3.1-pro","label":"[Friday] kimi-k3.1-pro"}]}}"#),
            (".codex/models_cache.json", #"{"models":[{"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list","priority":1,"supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}]},{"slug":"gpt-reserve","display_name":"GPT-Reserve","visibility":"hide","priority":2},{"slug":"gpt-6.2-sol","visibility":"list","priority":3}]}"#),
            (".pi/agent/models.json", #"{"providers":{"friday":{"models":[{"id":"kimi-k3.1-pro","name":"Kimi K3.1 Pro"}]},"openai-codex":{"modelOverrides":{"gpt-6.3-astra":{"contextWindow":872000}}}}}"#),
            (".pi/agent/models-store.json", #"{"openai-codex":{"models":[{"id":"gpt-6.3-astra","name":"GPT-6.3 Astra","reasoning":true,"thinkingLevelMap":{"minimal":"low","xhigh":"xhigh","max":"max"}}]}}"#),
            (".pi/agent/extensions/catpaw.ts", #"const ids = ["deepseek-v4.1-flash[1M]", "glm-5.4"];"#),
        ]
        for (path, body) in files {
            try body.write(to: home.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        // Catalogs read each client's own config; no entry may be invented when the file is missing.
        let claudeModels = DataCollector.modelCatalog(agentKind: "claude", home: home)
        precondition(claudeModels.map(\.id) == ["kimi-k3.1-pro[1M]", "friday/kimi-k3.1-pro", "deepseek-v4.1-flash[1M]"])
        precondition(claudeModels.first?.reasoningLevels == ["low", "medium", "high", "max"])

        let codexModels = DataCollector.modelCatalog(agentKind: "codex", home: home)
        precondition(codexModels.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol"])
        precondition(codexModels.first?.reasoningLevels == ["low", "medium", "high"])
        precondition(codexModels.last?.reasoningLevels == [])

        let piModels = DataCollector.modelCatalog(agentKind: "pi", home: home)
        precondition(piModels.map(\.id) ==
            ["friday/kimi-k3.1-pro", "openai-codex/gpt-6.3-astra",
             "catpaw/deepseek-v4.1-flash[1M]", "catpaw/glm-5.4"])
        precondition(piModels[0].reasoningLevels == [])
        precondition(piModels[1].reasoningLevels == ["off", "minimal", "low", "medium", "high", "xhigh", "max"])
        precondition(piModels[3].reasoningLevels == ["low", "medium", "high", "xhigh", "max"])
        precondition(DataCollector.modelCatalog(agentKind: "opencode", home: home).isEmpty)
        precondition(DataCollector.modelCatalog(agentKind: "", home: home).isEmpty)

        precondition(DataCollector.modelSwitchCommand(agentKind: "pi", model: "catpaw/glm-5.4") == "/model catpaw/glm-5.4")
        precondition(DataCollector.modelSwitchCommands(agentKind: "pi", model: "catpaw/glm-5.4", reasoning: "high") == ["/model catpaw/glm-5.4", "/thinking high"])
        precondition(DataCollector.modelSwitchCommands(agentKind: "codex", model: "gpt-6.3-astra", reasoning: "xhigh") == ["/model gpt-6.3-astra --reasoning=xhigh"])
        precondition(DataCollector.modelSwitchCommands(agentKind: "claude", model: "deepseek-v4.1-flash[1M]", reasoning: "max") == ["/model deepseek-v4.1-flash[1M]", "/effort max"])
        precondition(DataCollector.modelSwitchCommands(agentKind: "pi", model: "catpaw/glm-5.4", reasoning: "high; rm -rf /") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "pi", model: "glm-5.4") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "claude", model: "deepseek-v4.1-flash[1M]") == "/model deepseek-v4.1-flash[1M]")
        precondition(DataCollector.modelSwitchCommand(agentKind: "claude", model: "friday/kimi-k3.1-pro") == "/model friday/kimi-k3.1-pro")
        precondition(DataCollector.modelSwitchCommand(agentKind: "codex", model: "gpt-6.3-astra") == "/model gpt-6.3-astra")
        precondition(DataCollector.modelSwitchCommand(agentKind: "opencode", model: "friday/kimi-k3.1-pro") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "codex", model: "") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "codex", model: "gpt-6.3-astra; rm -rf /") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "claude", model: "gpt\n/model") == nil)
        precondition(DataCollector.modelSwitchCommand(agentKind: "claude", model: String(repeating: "a", count: 121)) == nil)

        let plain = DataCollector.buildITermSendArgs(sessionId: "term-1", text: "/model catpaw/glm-5.4")
        precondition(plain.count == 2 && plain[0].last == "/model catpaw/glm-5.4" && plain[1].last == "\r")
        let pasted = DataCollector.buildITermSendArgs(sessionId: "term-1", text: "/model catpaw/glm-5.4", bracketedPaste: true)
        precondition(pasted.count == 2 && pasted[0].last == "\u{1B}[200~/model catpaw/glm-5.4\u{1B}[201~" && pasted[1].last == "\r")

        precondition(DataCollector.piSkipThinkingMarkerURL(sessionId: "../escape", home: home) == nil)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        DataCollector.markPiSkipThinkingPrompt(sessionId: "sess-1", model: "catpaw/glm-5.4", ttlSeconds: 5, now: now, home: home)
        let markerURL = DataCollector.piSkipThinkingMarkerURL(sessionId: "sess-1", home: home)!
        let markerData = try Data(contentsOf: markerURL)
        let markerJSON = try JSONSerialization.jsonObject(with: markerData) as! [String: Any]
        precondition(markerJSON["model"] as? String == "catpaw/glm-5.4")
        precondition(markerJSON["expiresAt"] as? Int64 == 1_700_000_005_000)
        DataCollector.clearPiSkipThinkingPrompt(sessionId: "sess-1", home: home)
        precondition(!fm.fileExists(atPath: markerURL.path))
    }
}

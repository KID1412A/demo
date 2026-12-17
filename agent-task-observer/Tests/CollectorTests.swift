// swiftc -parse-as-library DataCollector.swift PermissionBridge.swift Tests/CollectorTests.swift -o /tmp/observer-tests
import Foundation
import SQLite3

@main
struct CollectorTests {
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
        try transcript(dir)
        try database(dir)
        try openCode(dir)
        try openCodeChanges(dir.appendingPathComponent("events"))
        try piRuntime(dir)
        ghosttyTabs()
        try ghosttyOwnership(dir)
        ghosttyApprovals()
        approvals()
        try openCodeApprovals()
        try piApprovals()
        try piApprovalRecovery()
        try sessionDiscovery()
        try recentReplies(dir)
        commands()
        print("Collector tests passed")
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

    static func piApprovals() throws {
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
            if request.tool == "edit" {
                precondition(request.canAllowSimilar && request.allowSimilarSummary?.contains("本任务同目标") == true)
            } else {
                precondition(!request.canAllowSimilar)
            }
            let decision: ApprovalChoice = request.tool == "edit" ? .allowSimilar : ApprovalChoice(rawValue: request.tool)!
            precondition(bridge.submit(decision, for: request))
            precondition(!bridge.submit(.allow, for: request))
        } onMissingSession: { done in done() }

        for (choice, expected) in [("edit", "allowSimilar"), ("allow", "allow"), ("deny", "deny"), ("terminal", "terminal")] {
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
            let data = Data("""
            {"hook_event_name":"PermissionRequest","session_id":"pi_view","cwd":"/tmp","tool_name":"\(choice)",
             "tool_input":{"risk":"普通文件修改","operation":"目标：/tmp/a.ts"}\(suggestions)}
            """.utf8)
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

    static func ghosttyTabs() {
        func agent(_ pid: pid_t, _ title: String, tty: String? = nil) -> DataCollector.GhosttyTTYAgent {
            DataCollector.GhosttyTTYAgent(pid: pid, tty: tty ?? "ttys\(pid)", agentKind: "codex",
                                          sessionId: "session-\(pid)", baseTitle: title, cwd: "/same", runState: nil)
        }
        func tab(_ id: String, _ name: String, cwd: String = "/same") -> DataCollector.GhosttyTab {
            DataCollector.GhosttyTab(winIdx: 1, tabIdx: 1, terminalId: id, name: name, workingDirectory: cwd)
        }
        var matcher = DataCollector.GhosttyMatcher()
        let a = agent(11, "project"), b = agent(22, "project")
        let tabs = [tab("a", "⮱ project"), tab("b", "⮰ project")]
        precondition(matcher.match([a, b], to: tabs).isEmpty)
        precondition(matcher.match([a, b], to: [tabs[0]]).isEmpty)
        precondition(matcher.match([a], to: tabs).isEmpty)
        precondition(matcher.match([a], to: [tab("other", "⮱ project", cwd: "/other")]).isEmpty)
        precondition(matcher.match([a], to: [tabs[0], tabs[0]]).isEmpty)
        precondition(matcher.match([a], to: [tab("conflict", "⮱ another")]).isEmpty)
        let exact = matcher.match([b, agent(11, "other")], to: [tabs[1], tab("a", "⮥ other")])
        precondition(exact[11]?.terminalId == "a" && exact[22]?.terminalId == "b")
        let reordered = matcher.match([a, b], to: tabs.reversed())
        precondition(reordered[11]?.terminalId == "a" && reordered[22]?.terminalId == "b")
        let recycled = matcher.match([agent(11, "project", tty: "ttys0"), agent(33, "project")], to: tabs)
        precondition(recycled.isEmpty)
        precondition(matcher.match([a], to: [tabs[0]])[11]?.terminalId == "a")
        precondition(matcher.match([], to: tabs).isEmpty)
        precondition(matcher.match([a, b], to: tabs).isEmpty)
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

    static func commands() {
        precondition(DataCollector.runCmd("/bin/echo", ["ok"]) == "ok\n")
        precondition(DataCollector.runCmd("/usr/bin/false", []) == nil)
        precondition(DataCollector.runCmd("/bin/sh", ["-c", "head -c 131072 /dev/zero >&2; echo ok"]) == "ok\n")
        let start = ProcessInfo.processInfo.systemUptime
        precondition(DataCollector.runCmd("/bin/sleep", ["3"], timeout: 0.1) == nil)
        precondition(ProcessInfo.processInfo.systemUptime - start < 2)
    }
}

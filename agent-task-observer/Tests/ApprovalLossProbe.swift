import Foundation

@main
struct ApprovalLossProbe {
    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, ["--test-hook", "--test-pi"].contains(args[1]) {
            let root = URL(fileURLWithPath: args[2])
            PermissionBridge(root: root).runHook(client: args[1] == "--test-pi" ? .pi : .codex,
                                                  titleHook: root.appendingPathComponent("unused-title-hook"))
            return
        }
        let home = URL(fileURLWithPath: FileManager.default.homeDirectoryForCurrentUser.path)
            .resolvingSymlinksInPath().path
        let temp = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path
        precondition(home.hasPrefix(temp + "/ato-approval-loss."))
        try codexMissingSample()
        try codexIdentityChangeIsFatal()
        try piMissingSample()
        print("PASS isolated approval lifecycle probes")
    }

    static func task(for session: ApprovalSession, id: String = "front-1") -> AgentTaskItem {
        let isPi = session.client == .pi
        return AgentTaskItem(id: id, sessionId: session.id,
                             channel: isPi ? .pi : .codex, modelName: "", reasoningEffort: "",
                             tabLabel: "", title: "", detail: "", state: .running,
                             terminalApp: .iterm2, terminalTargetId: "terminal-1",
                             orphanPid: nil, approvalSession: session,
                             agentKind: isPi ? "pi" : "codex")
    }

    static func waitUntil(_ predicate: () -> Bool, seconds: Double = 4) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if predicate() { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        preconditionFailure("timed out")
    }

    static func codexMissingSample() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession(client: .codex, id: "codex-main")
        // Session-only injection isolates lifecycle behavior from the live Mac.
        bridge.publishSessions([session])
        let matched = DispatchSemaphore(value: 0)
        bridge.start { matched.signal() } onMissingSession: { done in done() }
        let hook = Process(), input = Pipe(), output = Pipe()
        hook.executableURL = Bundle.main.executableURL
        hook.arguments = ["--test-hook", root.path]
        hook.standardInput = input
        hook.standardOutput = output
        try hook.run()
        input.fileHandleForWriting.write(Data(#"{"hook_event_name":"PermissionRequest","session_id":"codex-main","cwd":"/tmp","tool_name":"synthetic","tool_input":{"operation":"test only"}}"#.utf8))
        input.fileHandleForWriting.closeFile()
        precondition(matched.wait(timeout: .now() + 4) == .success)
        let original = bridge.pendingRequests().first!
        precondition(original.session == session)
        // A missing sample hides the request but must not close the original connection.
        bridge.publishSessions([])
        waitUntil { bridge.pendingRequests().isEmpty }
        precondition(hook.isRunning)
        precondition(!bridge.submit(.deny, for: original))
        // The exact original task may become visible and decidability returns with it.
        bridge.publishSessions([session])
        precondition(bridge.pendingRequests() == [original])
        precondition(bridge.submit(.deny, for: original))
        hook.waitUntilExit()
        let reply = try JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as! [String: Any]
        let specific = reply["hookSpecificOutput"] as! [String: Any]
        let decision = specific["decision"] as! [String: Any]
        precondition(decision["behavior"] as? String == "deny")
        print("PASS Codex transient loss: original approval is hidden, never submitted, then completed on the original connection")
    }

    static func codexIdentityChangeIsFatal() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession(client: .codex, id: "codex-main")
        bridge.publishTasks([task(for: session)])
        let matched = DispatchSemaphore(value: 0)
        bridge.start { matched.signal() } onMissingSession: { done in done() }
        let hook = Process(), input = Pipe(), output = Pipe()
        hook.executableURL = Bundle.main.executableURL
        hook.arguments = ["--test-hook", root.path]
        hook.standardInput = input
        hook.standardOutput = output
        try hook.run()
        input.fileHandleForWriting.write(Data(#"{"hook_event_name":"PermissionRequest","session_id":"codex-main","cwd":"/tmp","tool_name":"synthetic","tool_input":{"operation":"test only"}}"#.utf8))
        input.fileHandleForWriting.closeFile()
        precondition(matched.wait(timeout: .now() + 4) == .success)
        let original = bridge.pendingRequests().first!
        bridge.publishTasks([])
        waitUntil { bridge.pendingRequests().isEmpty }
        // A different task identity is not a transient loss of the original route.
        bridge.publishTasks([task(for: session, id: "front-2")])
        waitUntil { !hook.isRunning }
        precondition(bridge.pendingRequests().isEmpty)
        precondition(!bridge.submit(.deny, for: original))
        hook.waitUntilExit()
        precondition(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        print("PASS Codex identity change: original approval is invalidated without a decision")
    }

    static func piMissingSample() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = PermissionBridge(root: root)
        let session = ApprovalSession.pi("pi-main", pid: getpid())
        // Reuse the production test's session-only injection for the Pi control.
        bridge.publishSessions([session])
        let matched = DispatchSemaphore(value: 0)
        bridge.start { matched.signal() } onMissingSession: { done in done() }
        let hook = Process(), input = Pipe(), output = Pipe()
        hook.executableURL = Bundle.main.executableURL
        hook.arguments = ["--test-pi", root.path]
        hook.standardInput = input
        hook.standardOutput = output
        try hook.run()
        input.fileHandleForWriting.write(Data(#"{"hook_event_name":"PermissionRequest","session_id":"pi-main","cwd":"/tmp","tool_name":"synthetic","tool_input":{"risk":"test only","operation":"no business action"}}"#.utf8))
        input.fileHandleForWriting.closeFile()
        precondition(matched.wait(timeout: .now() + 4) == .success)
        let original = bridge.pendingRequests().first!
        bridge.publishSessions([])
        Thread.sleep(forTimeInterval: 0.35)
        // Pi hides the request while unverified but keeps its original connection.
        precondition(bridge.pendingRequests().isEmpty && hook.isRunning)
        bridge.publishSessions([session])
        precondition(bridge.pendingRequests() == [original])
        precondition(bridge.submit(.terminal, for: original))
        hook.waitUntilExit()
        precondition(output.fileHandleForReading.readDataToEndOfFile() == Data("terminal".utf8))
        print("CONTROL Pi: the same missing sample only hides the request; it survives and can return terminal on the original connection")
    }
}

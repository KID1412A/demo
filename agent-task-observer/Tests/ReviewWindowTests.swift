// Run in a fresh short HOME with CFFIXED_USER_HOME set, linked to the testable ObserverKit build.
import AppKit
import SwiftUI
@testable import ObserverKit

final class MockFriday: URLProtocol {
    static var active = false
    static var pending: MockFriday?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(request.url?.host == "review.invalid")
        Self.active = true
        Self.pending = self
    }
    override func stopLoading() { Self.active = false }
    func complete() {
        let reply = #"{"choices":[{"message":{"content":"[{\"title\":\"窗口验收\",\"result\":\"隔离响应\",\"sources\":[0]}]"}}]}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
        Self.pending = nil
        Self.active = false
    }
}

@main
struct WindowTests {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        guard home.path.hasPrefix("/tmp/ow."), home.path == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else { exit(78) }
        if CommandLine.arguments.contains("--ax") {
            // Only inspect this test process and its own windows.
            guard AXIsProcessTrusted() else { print("AX unavailable"); exit(9) }
            inspect()
        }
        if CommandLine.arguments.contains("--hook") {
            PermissionBridge.live.runHook(client: .pi)
            return
        }
        // The CLI test executable can retain a preference domain across runs on macOS.
        UserDefaults.standard.set(ReviewModel.longCat.rawValue, forKey: "review.summaryModel")
        for channel in ReviewModel.TrustChannel.allCases { channel.setTrusted(false) }
        let dir = home.appendingPathComponent(".pi/agent/sessions/demo")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let data = """
        {"type":"session","id":"test","cwd":"/demo"}
        {"type":"message","timestamp":"\(ISO8601DateFormatter().string(from: Date()))","message":{"role":"user","content":"窗口测试样例"}}
        """
        try Data(data.utf8).write(to: dir.appendingPathComponent("test.jsonl"), options: .withoutOverwriting)
        try Data(#"{"app_id":"fake","api_url":"https://review.invalid/api"}"#.utf8).write(to: home.appendingPathComponent(".claude/friday.json"), options: .withoutOverwriting)
        _ = URLProtocol.registerClass(MockFriday.self)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await exercise() } catch { print(error); exit(1) }
            exit(0)
        }
        NSApp.run()
    }

    static func inspect() -> Never {
        let app = AXUIElementCreateApplication(getppid())
        let kind = CommandLine.arguments[2], name = CommandLine.arguments[3]
        func get(_ obj: AXUIElement,_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(obj,key as CFString,&value)
            return value
        }
        var names = [String]()
        func visit(_ element: AXUIElement, _ depth: Int) {
            guard depth < 28 else { return }
            let role = get(element,"AXRole") as? String
            let labels = ["AXTitle","AXDescription","AXValue"].compactMap { get(element,$0) as? String }
            if role == "AXButton" { names += labels }
            let exact = ["LongCat-Flash-Chat", "deepseek-v4.1-flash", "取消", "生成"].contains(name)
            if labels.contains(where:{ exact ? $0 == name : $0.contains(name) }) {
                if kind == "read" { exit(0) }
                if (role == "AXButton" || role == "AXCheckBox"), get(element,"AXEnabled") as? Bool == true, AXUIElementPerformAction(element,"AXPress" as CFString) == .success { exit(0) }
            }
            for child in get(element,"AXChildren") as? [AXUIElement] ?? [] { visit(child,depth+1) }
        }
        for _ in 0..<12 {
            names = []
            for window in get(app,"AXWindows") as? [AXUIElement] ?? [] {
                let review = (get(window,"AXTitle") as? String) == "工作回顾"
                let center = (get(window,"AXTitle") as? String) == "任务中心"
                if center ? kind == "center" : review == (kind != "panel" && kind != "center") { visit(window,0) }
            }
            usleep(80000)
        }
        print("No element",name,names.prefix(15))
        exit(2)
    }
    @MainActor static func press(_ title:String,_ win:NSWindow,read:Bool = false) async {
        let probe = Process()
        probe.executableURL = Bundle.main.executableURL
        let target = win.title == "任务中心" ? "center" : (read ? "read" : (win is NSPanel ? "panel" : "board"))
        probe.arguments = ["--ax",target,title]
        try! probe.run()
        while probe.isRunning { try? await Task.sleep(for:.milliseconds(25)) }
        if probe.terminationStatus != 0 { exit(probe.terminationStatus) }
    }
    @MainActor static func exercise() async throws {
        let bridge = PermissionBridge.live
        let task = AgentTaskItem(id:"test", sessionId:"test", channel:.pi, modelName:"test", reasoningEffort:"",
                                 tabLabel:"demo", title:"Test approval", detail:"", state:.running, terminalApp:.iterm2,
                                 terminalTargetId:"test", orphanPid:nil, approvalSession:.pi("test",pid:getpid()), agentKind:"pi")
        bridge.start(onPendingChange: {}, onMissingSession: { done in done() })
        var idle = task
        idle.state = .done
        precondition(AttentionKind.classify(idle, reply:"任务已完成") == nil)
        precondition(AttentionKind.classify(idle, reply:"请确认下一步") == .confirm)
        precondition(AttentionKind.classify(idle, reply:"请补充场景") == .answer)
        precondition(AttentionKind.classify(idle, reply:"等待验收") == .verify)
        precondition(AttentionKind.classify(idle, reply:"当前阻塞") == .blocked)
        precondition(AttentionKind.classify(task, reply:"请确认下一步") == nil)
        idle.state = .failed
        precondition(AttentionKind.classify(idle, reply:"请确认") == .failure)
        idle.terminalTargetId = nil
        idle.approvalSession = nil
        precondition(AttentionKind.classify(idle, reply:"已阻塞") == nil)
        let modes = ["standard","zoom","summary","detail","floating","maximized","mini","topBanner","bottomBanner","center"]
        for mode in modes {
            for existing in [true,false] {
                for decision in ["allow","deny"] {
                    let model = ObserverModel()
                    let panel = ResizableFloatingPanel()
                    let controller = WorkReviewWindow()
                    let root = ObserverRootView(model: model, onMinimize: {}, onToggleMaximize: {}, onExpand: {}, onClose: {})
                    let view = NSHostingView(rootView: root)
                    view.sizingOptions = []
                    panel.contentView = view
                    panel.setFrame(NSRect(x: 10,y: 90,width: 630,height: 580), display: true)
                    panel.orderFrontRegardless()
                    model.isMaximized = mode == "maximized"
                    model.windowStyle = mode == "topBanner" ? .topBanner : mode == "bottomBanner" ? .bottomBanner : mode == "standard" ? .custom : .standard
                    panel.level = WindowGeometry.windowLevel(isDocked:false,isMaximized:model.isMaximized,style:model.windowStyle)
                    let frame = NSScreen.main!.visibleFrame
                    panel.setFrame(model.isMaximized ? frame : NSRect(x:10,y:90,width:model.windowStyle.isBanner ? frame.width-20 : 630,height:580),display:true)
                    model.snapshot = .init(quotas:[],tasks:[task],updatedAt:Date())
                    bridge.publishSessions(DataCollector.uniqueApprovalSessions(in:[task]))
                    let child = Process(), input = Pipe(), output = Pipe()
                    child.executableURL = Bundle.main.executableURL
                    child.arguments = ["--hook"]
                    child.standardInput = input
                    child.standardOutput = output
                    func enqueue() async throws {
                        try child.run()
                        input.fileHandleForWriting.write(Data(#"{"hook_event_name":"PermissionRequest","session_id":"test","cwd":"/tmp","tool_name":"edit","tool_input":{"risk":"普通文件修改","operation":"目标：/tmp/example.ts"}}"#.utf8))
                        input.fileHandleForWriting.closeFile()
                        for _ in 0..<100 {
                            if !bridge.pendingRequests().isEmpty { break }
                            try await Task.sleep(for:.milliseconds(20))
                        }
                        model.refreshApprovals()
                    }
                    if existing { try await enqueue() }
                    controller.show(model:model) { panel.orderFrontRegardless() }
                    let board = controller.window!
                    controller.show(model:model) { panel.orderFrontRegardless() }
                    precondition(board === controller.window && panel.attachedSheet == nil && NSApp.modalWindow == nil)
                    if mode == "zoom" { board.zoom(nil) }
                    if mode == "mini" { board.miniaturize(nil) }
                    if mode == "detail" { await press("会话详情：窗口验收",board) }
                    if mode == "summary" {
                        if existing && decision == "allow" {
                            await press("窗口测试样例",board,read:true)
                            await press("AI 归纳任务",board)
                        } else {
                            await press("已全部归纳",board,read:true)
                            precondition(!MockFriday.active)
                            await press("重新归纳",board)
                            await press("仅归纳：窗口验收",board,read:true)
                        }
                        await press("生成",board)
                        try await Task.sleep(for:.milliseconds(150))
                        precondition(MockFriday.active)
                    }
                    var centerWindow: NSWindow?
                    if mode == "center" {
                        await press("待处理", panel)
                        try await Task.sleep(for:.milliseconds(200))
                        centerWindow = NSApp.windows.first { $0.title == "任务中心" && $0.isVisible }
                        guard centerWindow != nil else { print("missing task center"); exit(7) }
                    }
                    if !existing { try await enqueue() }
                    guard let request = model.pendingApprovals.first?.request else { print("missing approval"); exit(3) }
                    precondition(model.reviewActivity["pi:test"] == "待审批")
                    if mode != "mini" && mode != "center" { await press("返回审批",board) }
                    try await Task.sleep(for:.milliseconds(100))
                    precondition(panel.attachedSheet == nil && panel.isVisible)
                    // AX can press a covered button. Check z-order separately before sending the decision.
                    let numbers = NSWindow.windowNumbers(options: [])?.map { $0.intValue } ?? []
                    if mode != "mini" && mode != "center" {
                        guard let a = numbers.firstIndex(of: panel.windowNumber),
                              let b = numbers.firstIndex(of: board.windowNumber), a < b else {
                            print("panel obscured",mode)
                            exit(6)
                        }
                    }
                    await press(decision == "allow" ? "仅允许本次" : "拒绝", centerWindow ?? panel)
                    for _ in 0..<100 {
                        if !child.isRunning { break }
                        try await Task.sleep(for:.milliseconds(25))
                    }
                    guard !child.isRunning,child.terminationStatus == 0,
                          output.fileHandleForReading.readDataToEndOfFile() == Data(decision.utf8),
                          !bridge.submit(.allow,for:request) else { print("wrong decision",mode,decision); exit(4) }
                    if mode == "summary" {
                        precondition(MockFriday.active)
                        MockFriday.pending?.complete()
                        try await Task.sleep(for:.milliseconds(200))
                        await press("窗口验收", board, read:true)
                        await press("重新归纳", board, read:true)
                    }
                    if mode == "detail" { await press("关闭详情", board, read:true) }
                    centerWindow?.close()
                    if board.isMiniaturized { board.deminiaturize(nil) }
                    board.close()
                    try await Task.sleep(for:.milliseconds(200))
                    precondition(controller.window == nil)
                    panel.orderOut(nil)
                }
            }
            print("PASS", mode, "existing + new; allow + deny")
        }
        let controller = WorkReviewWindow()
        let model = ObserverModel()
        controller.show(model: model) {}
        let board = controller.window!
        await press("已全部归纳", board, read: true)
        await press("归纳模型：Friday / LongCat-Flash-Chat", board)
        await press("deepseek-v4.1-flash", board)
        await press("归纳模型：Friday / deepseek-v4.1-flash", board, read: true)
        await press("AI 归纳任务", board)
        await press("向 Friday · deepseek-v4.1-flash", board, read: true)
        await press("信任此渠道", board)
        await press("取消", board)
        precondition(!MockFriday.active && ReviewModel.deepSeek.requiresConfirmation())
        board.close()
        try await Task.sleep(for:.milliseconds(250))
        controller.show(model:model) {}
        await press("归纳模型：Friday / deepseek-v4.1-flash", controller.window!, read:true)
        await press("窗口测试样例", controller.window!, read:true)
        let reopened = controller.window!
        await press("AI 归纳任务", reopened)
        await press("信任此渠道", reopened)
        precondition(ReviewModel.deepSeek.requiresConfirmation() && !MockFriday.active)
        await press("生成", reopened)
        try await Task.sleep(for:.milliseconds(300))
        precondition(MockFriday.active && !ReviewModel.longCat.requiresConfirmation())
        MockFriday.pending?.complete()
        await press("已全部归纳", reopened, read:true)
        reopened.close()
        try await Task.sleep(for:.milliseconds(250))
        controller.show(model:model) {}
        let trusted = controller.window!
        await press("重新归纳", trusted)
        try await Task.sleep(for:.milliseconds(300))
        precondition(MockFriday.active)
        MockFriday.pending?.complete()
        await press("已全部归纳", trusted, read:true)
        await press("归纳模型：Friday", trusted)
        await press("LongCat-Flash-Chat", trusted)
        await press("归纳模型：Friday / LongCat-Flash-Chat", trusted, read:true)
        await press("重新归纳", trusted)
        try await Task.sleep(for:.milliseconds(300))
        precondition(MockFriday.active)
        MockFriday.pending?.complete()
        await press("已全部归纳", trusted, read:true)
        await press("归纳模型：Friday", trusted)
        await press("撤销信任：Friday", trusted)
        await press("LongCat-Flash-Chat", trusted)
        await press("重新归纳", trusted)
        await press("信任此渠道", trusted, read:true)
        precondition(!MockFriday.active && ReviewModel.longCat.requiresConfirmation())
        trusted.close()
        print("PASS model switch, cache isolation, confirmation, persistence, trust and revocation")
    }
}

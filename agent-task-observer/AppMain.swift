import AppKit
import SwiftUI

enum ObserverLayout {
    static let defaultWidth: CGFloat = 400
    static let defaultHeight: CGFloat = 480
    static let minSize = NSSize(width: 300, height: 260)
    static let peekWidth: CGFloat = 26
    static let dockHeight: CGFloat = 138
    static let snapThreshold: CGFloat = 24
    static let expandMargin: CGFloat = 14
}

@MainActor
final class ResizableFloatingPanel: NSPanel {
    var onDragFinished: (() -> Void)?
    var onResizeFinished: (() -> Void)?
    var isDockedProvider: (() -> Bool)?
    var onDockedClick: (() -> Void)?
    var onDockedPressChanged: ((Bool) -> Void)?
    var allowsKeyFocus: Bool = false
    private var startFrame: NSRect?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: ObserverLayout.defaultWidth, height: ObserverLayout.defaultHeight),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        minSize = ObserverLayout.minSize
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            startFrame = frame
            if isDockedProvider?() == true {
                onDockedPressChanged?(true)
            }
        }
        if event.type == .leftMouseUp, isDockedProvider?() == true {
            startFrame = nil
            onDockedPressChanged?(false)
            onDockedClick?()
            return
        }
        super.sendEvent(event)
        if event.type == .leftMouseUp, let old = startFrame {
            startFrame = nil
            let sizeChanged = abs(frame.width - old.width) > 1 || abs(frame.height - old.height) > 1
            let posChanged = hypot(frame.origin.x - old.origin.x, frame.origin.y - old.origin.y) > 2
            if sizeChanged {
                onResizeFinished?()
            } else if posChanged {
                onDragFinished?()
            }
        }
    }
}

enum SleepSchedule {
    static let enabledKey = "AgentTaskObserver.preventIdleSleep"
    static let scheduleEnabledKey = "AgentTaskObserver.sleepScheduleEnabled"
    static let startMinuteKey = "AgentTaskObserver.sleepStartMinute"
    static let endMinuteKey = "AgentTaskObserver.sleepEndMinute"

    static let defaultStartMinute = 9 * 60   // 09:00
    static let defaultEndMinute = 22 * 60    // 22:00

    static func formatMinute(_ minute: Int) -> String {
        let clamped = ((minute % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func rangeLabel(startMinute: Int, endMinute: Int) -> String {
        "\(formatMinute(startMinute))–\(formatMinute(endMinute))"
    }

    static func isActive(enabled: Bool, scheduleEnabled: Bool, startMinute: Int, endMinute: Int, minuteOfDay: Int) -> Bool {
        guard enabled else { return false }
        guard scheduleEnabled else { return true }
        let s = ((startMinute % 1440) + 1440) % 1440
        let e = ((endMinute % 1440) + 1440) % 1440
        let now = ((minuteOfDay % 1440) + 1440) % 1440
        if s == e { return true }
        if s < e { return now >= s && now < e }
        return now >= s || now < e
    }

    static func currentMinuteOfDay(date: Date = Date(), calendar: Calendar = .current) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = ObserverModel()
    private var panel: ResizableFloatingPanel!
    private var frameBeforeMaximize: NSRect?
    private var savedNormalRect: NSRect?
    private var lastDockedAt: Date = .distantPast

    private let frameKey = "AgentTaskObserver.normalFrame"
    private let dockKey  = "AgentTaskObserver.dockEdge"
    private var sleepAssertion: NSObjectProtocol?
    private var sleepScheduleTimer: Timer?

    private var preventIdleSleep: Bool {
        UserDefaults.standard.object(forKey: SleepSchedule.enabledKey) as? Bool ?? true
    }

    private var sleepScheduleEnabled: Bool {
        UserDefaults.standard.object(forKey: SleepSchedule.scheduleEnabledKey) as? Bool ?? false
    }

    private var sleepStartMinute: Int {
        UserDefaults.standard.object(forKey: SleepSchedule.startMinuteKey) as? Int ?? SleepSchedule.defaultStartMinute
    }

    private var sleepEndMinute: Int {
        UserDefaults.standard.object(forKey: SleepSchedule.endMinuteKey) as? Int ?? SleepSchedule.defaultEndMinute
    }

    private func setPreventIdleSleep(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: SleepSchedule.enabledKey)
        evaluateSleepSchedule()
    }

    private func saveSleepSchedule(scheduleEnabled: Bool, startMinute: Int, endMinute: Int) {
        let d = UserDefaults.standard
        d.set(scheduleEnabled, forKey: SleepSchedule.scheduleEnabledKey)
        d.set(startMinute, forKey: SleepSchedule.startMinuteKey)
        d.set(endMinute, forKey: SleepSchedule.endMinuteKey)
        if scheduleEnabled && !preventIdleSleep {
            d.set(true, forKey: SleepSchedule.enabledKey)
        }
        evaluateSleepSchedule()
    }

    private func evaluateSleepSchedule() {
        let enabled = preventIdleSleep
        let schedOn = sleepScheduleEnabled
        let startMin = sleepStartMinute
        let endMin = sleepEndMinute
        let active = SleepSchedule.isActive(
            enabled: enabled,
            scheduleEnabled: schedOn,
            startMinute: startMin,
            endMinute: endMin,
            minuteOfDay: SleepSchedule.currentMinuteOfDay()
        )
        model.preventIdleSleep = enabled
        model.sleepScheduleEnabled = schedOn
        model.sleepStartMinute = startMin
        model.sleepEndMinute = endMin
        model.isSleepAssertionActive = active
        applySleepAssertion(active)
    }

    private func applySleepAssertion(_ active: Bool) {
        if active {
            if sleepAssertion == nil {
                sleepAssertion = ProcessInfo.processInfo.beginActivity(
                    options: .idleSystemSleepDisabled,
                    reason: "Keep AgentTaskObserver and remote approval server online while screen is locked"
                )
            }
        } else if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    private func showSleepScheduleDialog() {
        let alert = NSAlert()
        alert.messageText = "锁屏防休眠时间段设置"
        alert.informativeText = "启用后，仅在指定时间段内阻止 Mac 闲置休眠（支持跨午夜，如 22:00–06:00）；时段外自动允许系统休眠。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 86))
        let toggle = NSButton(checkboxWithTitle: "仅在以下时间段内开启锁屏防休眠", target: nil, action: nil)
        toggle.frame = NSRect(x: 0, y: 58, width: 320, height: 22)
        toggle.state = sleepScheduleEnabled ? .on : .off

        let slots = stride(from: 0, to: 1440, by: 30).map { $0 }
        let startLabel = NSTextField(labelWithString: "开始时间：")
        startLabel.frame = NSRect(x: 0, y: 28, width: 68, height: 22)
        let startPopup = NSPopUpButton(frame: NSRect(x: 68, y: 26, width: 86, height: 26), pullsDown: false)
        for m in slots { startPopup.addItem(withTitle: SleepSchedule.formatMinute(m)) }
        startPopup.selectItem(at: max(0, min(slots.count - 1, sleepStartMinute / 30)))

        let endLabel = NSTextField(labelWithString: "结束时间：")
        endLabel.frame = NSRect(x: 164, y: 28, width: 68, height: 22)
        let endPopup = NSPopUpButton(frame: NSRect(x: 232, y: 26, width: 86, height: 26), pullsDown: false)
        for m in slots { endPopup.addItem(withTitle: SleepSchedule.formatMinute(m)) }
        endPopup.selectItem(at: max(0, min(slots.count - 1, sleepEndMinute / 30)))

        let hint = NSTextField(labelWithString: "未勾选时，只要顶部防休眠开关打开即全天生效。")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 0, y: 2, width: 320, height: 18)

        container.addSubview(toggle)
        container.addSubview(startLabel)
        container.addSubview(startPopup)
        container.addSubview(endLabel)
        container.addSubview(endPopup)
        container.addSubview(hint)
        alert.accessoryView = container

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let sMin = slots[max(0, startPopup.indexOfSelectedItem)]
            let eMin = slots[max(0, endPopup.indexOfSelectedItem)]
            saveSleepSchedule(scheduleEnabled: toggle.state == .on, startMinute: sMin, endMinute: eMin)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installEditMenu()

        panel = ResizableFloatingPanel()
        panel.onDragFinished = { [weak self] in self?.handleDragFinished() }
        panel.onResizeFinished = { [weak self] in self?.handleResizeFinished() }
        panel.isDockedProvider = { [weak self] in self?.model.isDocked ?? false }
        panel.onDockedClick = { [weak self] in self?.expandFromEdge() }
        panel.onDockedPressChanged = { [weak self] pressed in self?.model.isDockPressed = pressed }

        let root = ObserverRootView(
            model: model,
            onMinimize: { [weak self] in self?.dockToNearestEdge() },
            onToggleMaximize: { [weak self] in self?.toggleMaximize() },
            onExpand: { [weak self] in self?.expandFromEdge() },
            onClose: { NSApp.terminate(nil) },
            onInputActiveChanged: { [weak self] active in self?.setInputActive(active) },
            onOpenWebUI: {
                if let url = URL(string: WebServer.live.accessURL(for: .localOnly)) {
                    NSWorkspace.shared.open(url)
                }
            },
            onCopyWebURL: {
                let url = WebServer.live.accessURL()
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(url, forType: .string)
                return url
            },
            webModeProvider: { WebServer.live.mode },
            onSelectWebMode: { mode in WebServer.live.setMode(mode) },
            preventIdleSleepProvider: { [weak self] in self?.preventIdleSleep ?? true },
            onTogglePreventIdleSleep: { [weak self] in
                guard let self else { return }
                self.setPreventIdleSleep(!self.preventIdleSleep)
            },
            onConfigureSleepSchedule: { [weak self] in
                self?.showSleepScheduleDialog()
            }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        restoreFrame()
        PermissionBridge.live.start { [weak model] in
            Task { @MainActor in model?.refreshApprovals() }
        } onMissingSession: { [weak model] done in
            Task { @MainActor in model?.refresh(onCollected: done) }
        }
        model.start()
        WebServer.live.onUpdateSleep = { [weak self] enabled, scheduleEnabled, startMinute, endMinute in
            guard let self else { return }
            let d = UserDefaults.standard
            d.set(enabled, forKey: SleepSchedule.enabledKey)
            d.set(scheduleEnabled, forKey: SleepSchedule.scheduleEnabledKey)
            d.set(startMinute, forKey: SleepSchedule.startMinuteKey)
            d.set(endMinute, forKey: SleepSchedule.endMinuteKey)
            self.evaluateSleepSchedule()
        }
        WebServer.live.start(model: model)
        evaluateSleepSchedule()
        sleepScheduleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluateSleepSchedule() }
        }
        panel.orderFrontRegardless()
    }

    func applicationWillTerminate(_ notification: Notification) {
        sleepScheduleTimer?.invalidate()
        sleepScheduleTimer = nil
        applySleepAssertion(false)
    }

    func applicationDidHide(_ notification: Notification) {
        model.updatePolling()
    }

    func applicationDidUnhide(_ notification: Notification) {
        model.updatePolling()
        model.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.isDocked {
            expandFromEdge()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.orderFrontRegardless()
        return true
    }

    private func screenFrame(for point: NSPoint? = nil) -> NSRect {
        let probe = point ?? NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let matched = NSScreen.screens.first(where: { $0.frame.contains(probe) }) {
            return matched.visibleFrame
        }
        if let nearest = NSScreen.screens.min(by: {
            hypot($0.frame.midX - probe.x, $0.frame.midY - probe.y) <
            hypot($1.frame.midX - probe.x, $1.frame.midY - probe.y)
        }) {
            return nearest.visibleFrame
        }
        return (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func restoreFrame() {
        let defaults = UserDefaults.standard
        let savedDock = DockEdge(rawValue: defaults.string(forKey: dockKey) ?? "none") ?? .none
        if let str = defaults.string(forKey: frameKey), !str.isEmpty {
            let rect = NSRectFromString(str)
            if rect.width >= ObserverLayout.minSize.width && rect.height >= ObserverLayout.minSize.height {
                let screen = screenFrame(for: NSPoint(x: rect.midX, y: rect.midY))
                let clampedX = min(max(rect.origin.x, screen.minX), screen.maxX - rect.width)
                let clampedY = min(max(rect.origin.y, screen.minY), screen.maxY - rect.height)
                let normal = NSRect(x: clampedX, y: clampedY, width: rect.width, height: rect.height)
                savedNormalRect = normal
                panel.setFrame(normal, display: true)
                if savedDock != .none {
                    dock(to: savedDock, on: screen)
                }
                return
            }
        }
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaultRect = NSRect(
            x: screen.minX + 24,
            y: screen.maxY - ObserverLayout.defaultHeight - 48,
            width: ObserverLayout.defaultWidth,
            height: ObserverLayout.defaultHeight
        )
        savedNormalRect = defaultRect
        panel.setFrame(defaultRect, display: true)
    }

    private func saveNormalFrame(_ rect: NSRect) {
        savedNormalRect = rect
        UserDefaults.standard.set(NSStringFromRect(rect), forKey: frameKey)
    }

    private func saveDock(_ edge: DockEdge) {
        UserDefaults.standard.set(edge.rawValue, forKey: dockKey)
    }

    private func handleDragFinished() {
        guard !model.isDocked, !model.isMaximized else { return }
        let screen = screenFrame()
        let f = panel.frame
        if f.minX - screen.minX <= ObserverLayout.snapThreshold {
            saveNormalFrame(f)
            dock(to: .left, on: screen)
        } else if screen.maxX - f.maxX <= ObserverLayout.snapThreshold {
            saveNormalFrame(f)
            dock(to: .right, on: screen)
        } else {
            saveNormalFrame(f)
        }
    }

    private func handleResizeFinished() {
        guard !model.isDocked, !model.isMaximized else { return }
        saveNormalFrame(panel.frame)
    }

    private func toggleMaximize() {
        if model.isDocked { expandFromEdge() }
        let screen = screenFrame()
        if model.isMaximized {
            model.isMaximized = false
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.minSize = ObserverLayout.minSize
            let restore = frameBeforeMaximize ?? savedNormalRect ?? NSRect(
                x: screen.minX + 24,
                y: screen.maxY - ObserverLayout.defaultHeight - 48,
                width: ObserverLayout.defaultWidth,
                height: ObserverLayout.defaultHeight
            )
            panel.setFrame(restore, display: true, animate: false)
        } else {
            frameBeforeMaximize = panel.frame
            saveNormalFrame(panel.frame)
            model.isMaximized = true
            panel.level = .normal
            panel.isMovableByWindowBackground = false
            panel.setFrame(screen, display: true, animate: false)
        }
    }

    private func dockToNearestEdge() {
        if model.isMaximized {
            model.isMaximized = false
            panel.level = .floating
            if let r = frameBeforeMaximize { panel.setFrame(r, display: false) }
        }
        saveNormalFrame(panel.frame)
        let screen = screenFrame()
        let distLeft = abs(panel.frame.minX - screen.minX)
        let distRight = abs(screen.maxX - panel.frame.maxX)
        dock(to: distLeft <= distRight ? .left : .right, on: screen)
    }

    private func setInputActive(_ active: Bool) {
        panel.allowsKeyFocus = active
        if active {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else if panel.isKeyWindow {
            panel.resignKey()
        }
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    private func dock(to edge: DockEdge, on screen: NSRect? = nil) {
        guard edge != .none else { return }
        setInputActive(false)
        let scr = screen ?? screenFrame()
        let dockH = ObserverLayout.dockHeight
        let y = min(max(panel.frame.midY - dockH / 2, scr.minY), scr.maxY - dockH)
        let targetX: CGFloat = (edge == .left) ? scr.minX : (scr.maxX - ObserverLayout.peekWidth)

        lastDockedAt = Date()
        model.dockEdge = edge
        panel.isMovableByWindowBackground = false
        panel.minSize = NSSize(width: ObserverLayout.peekWidth, height: dockH)
        let target = NSRect(x: targetX, y: y, width: ObserverLayout.peekWidth, height: dockH)
        panel.setFrame(target, display: true, animate: false)
        saveDock(edge)
    }

    private func expandFromEdge() {
        guard Date().timeIntervalSince(lastDockedAt) > 0.25 else { return }
        let screen = screenFrame(for: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        let base = savedNormalRect ?? NSRect(x: 0, y: 0, width: ObserverLayout.defaultWidth, height: ObserverLayout.defaultHeight)
        let w = min(max(base.width, ObserverLayout.minSize.width), screen.width - 28)
        let h = min(max(base.height, ObserverLayout.minSize.height), screen.height - 28)
        let y = min(max(panel.frame.midY - h / 2, screen.minY), screen.maxY - h)
        let targetX: CGFloat = (model.dockEdge == .left)
            ? screen.minX + ObserverLayout.expandMargin
            : screen.maxX - w - ObserverLayout.expandMargin

        model.isDockPressed = false
        model.dockEdge = .none
        model.refresh()
        panel.isMovableByWindowBackground = true
        panel.minSize = ObserverLayout.minSize
        let target = NSRect(x: targetX, y: y, width: w, height: h)
        panel.setFrame(target, display: true, animate: false)
        saveDock(.none)
        saveNormalFrame(target)
    }
}

@main
struct AgentTaskObserverEntry {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--permission-hook" {
            if arguments.count == 3, let client = ApprovalSession.Client(rawValue: arguments[2]) {
                PermissionBridge.live.runHook(client: client)
            }
            return
        }
        if arguments.contains("--self-test") {
            let sample = Data("""
            {"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"git status"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"git status:*"}],"behavior":"allow","destination":"localSettings"}]}
            """.utf8)
            let req = PermissionBridge.makeRequest(sample, client: .claude)
            precondition(req?.canAllowSimilar == true && req?.allowSimilarSummary == "Bash(git status:*)", "Expected parsed permission_suggestions")
            let out = req.flatMap { PermissionBridge.hookOutput(for: .allowSimilar, request: $0) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let decision = (out?["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any]
            precondition(decision?["behavior"] as? String == "allow" && (decision?["updatedPermissions"] as? [Any])?.count == 1, "Expected updatedPermissions in allowSimilar output")
            // Self-test must not send conversation text for a topic summary.
            MainActor.assumeIsolated {
                let m = ObserverModel()
                let t1 = AgentTaskItem(id: "1", sessionId: "s1", channel: .codex, modelName: "m", reasoningEffort: "", tabLabel: "", title: "t1", detail: "", state: .running, terminalApp: .iterm2, terminalTargetId: nil, orphanPid: nil)
                let t2 = AgentTaskItem(id: "2", sessionId: "s2", channel: .catpaw, modelName: "m", reasoningEffort: "", tabLabel: "", title: "t2", detail: "", state: .waiting, terminalApp: .ghostty, terminalTargetId: nil, orphanPid: nil)
                m.snapshot = DashboardSnapshot(quotas: [], tasks: [t1, t2], updatedAt: Date())
                m.toggleStateFilter(.running)
                precondition(m.hasActiveFilter && m.filteredTasks.map(\.id) == ["1"] && m.taskCount(for: .iterm2) == 1 && m.taskCount(for: .ghostty) == 0, "Expected state filter to narrow tasks and counts")
                m.toggleStateFilter(.running)
                precondition(!m.hasActiveFilter && m.filteredTasks.count == 2, "Expected second click to clear state filter")
                m.toggleStateFilter(.waiting)
                m.clearAllFilters()
                precondition(!m.hasActiveFilter && m.selectedState == nil, "Expected clearAllFilters to reset selectedState")
            }
            precondition(DataCollector.buildITermSendArgs(sessionId: "sid-1", text: "  \n ").isEmpty, "Expected empty text to produce no send args")
            let sendArgs = DataCollector.buildITermSendArgs(sessionId: "sid-1", text: " -continue\r\n")
            precondition(
                sendArgs == [
                    ["session", "send", "--session", "sid-1", "--", "-continue"],
                    ["session", "send", "--session", "sid-1", "--", "\r"]
                ],
                "Expected two-step it2 session send args with -- terminator"
            )
            if let webURL = Bundle.main.url(forResource: "web", withExtension: "html"),
               let html = try? String(contentsOf: webURL, encoding: .utf8) {
                for state in [TaskRunState.running, .waiting, .done, .failed] {
                    precondition(html.contains(state.rawValue), "Expected web.html to match TaskRunState.\(state) (\(state.rawValue))")
                }
            }
            precondition(SleepSchedule.isActive(enabled: false, scheduleEnabled: false, startMinute: 540, endMinute: 1320, minuteOfDay: 600) == false)
            precondition(SleepSchedule.isActive(enabled: true, scheduleEnabled: false, startMinute: 540, endMinute: 1320, minuteOfDay: 60) == true)
            precondition(SleepSchedule.isActive(enabled: true, scheduleEnabled: true, startMinute: 540, endMinute: 1320, minuteOfDay: 600) == true)
            precondition(SleepSchedule.isActive(enabled: true, scheduleEnabled: true, startMinute: 540, endMinute: 1320, minuteOfDay: 1380) == false)
            precondition(SleepSchedule.isActive(enabled: true, scheduleEnabled: true, startMinute: 1320, endMinute: 360, minuteOfDay: 60) == true)
            precondition(SleepSchedule.isActive(enabled: true, scheduleEnabled: true, startMinute: 1320, endMinute: 360, minuteOfDay: 720) == false)
            let snap = DataCollector.collect(detailed: false)
            precondition(snap.quotas.count == 3, "Expected 3 platform quotas")
            let qSummary = snap.quotas.map { "\($0.channel.rawValue)=\($0.statusText)" }.joined(separator: ", ")
            let itermCount = snap.tasks.filter { $0.terminalApp == .iterm2 }.count
            let ghosttyCount = snap.tasks.filter { $0.terminalApp == .ghostty }.count
            print("SELF-TEST OK | quotas=[\(qSummary)] | tasks=\(snap.tasks.count) (iTerm2=\(itermCount), Ghostty=\(ghosttyCount))")
            return
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}

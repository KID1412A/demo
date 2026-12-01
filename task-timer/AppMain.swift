import AppKit
import Combine
import SwiftUI

@MainActor
final class FloatingAlarmPanel: NSPanel {
    var onDragFinished: (() -> Void)?
    var isDockedProvider: (() -> Bool)?
    var onDockedClick: (() -> Void)?
    var allowKeyProvider: (() -> Bool)?
    private var dragStartOrigin: NSPoint?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: AlarmLayout.width, height: AlarmLayout.baseHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { allowKeyProvider?() ?? false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            dragStartOrigin = frame.origin
        }
        if event.type == .leftMouseUp, isDockedProvider?() == true {
            dragStartOrigin = nil
            onDockedClick?()
            return
        }
        super.sendEvent(event)
        if event.type == .leftMouseUp, let start = dragStartOrigin {
            dragStartOrigin = nil
            if hypot(frame.origin.x - start.x, frame.origin.y - start.y) > 2 {
                onDragFinished?()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = TimerStore()
    private var panel: FloatingAlarmPanel!
    private var cancellables: Set<AnyCancellable> = []
    private var lastDockedAt: Date = .distantPast

    private let posXKey = "TaskTimer.posX"
    private let posYKey = "TaskTimer.posY"
    private let dockKey = "TaskTimer.dockEdge"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        panel = FloatingAlarmPanel()
        panel.onDragFinished = { [weak self] in self?.handleDragFinished() }
        panel.isDockedProvider = { [weak self] in self?.store.isDocked ?? false }
        panel.onDockedClick = { [weak self] in self?.expandFromEdge() }
        panel.allowKeyProvider = { [weak self] in self?.store.isAddingTask ?? false }

        store.onAlertTriggered = { [weak self] in
            guard let self else { return }
            if self.store.isDocked { self.expandFromEdge() }
            self.updatePanelHeight()
            self.panel.orderFrontRegardless()
        }

        let rootView = AlarmRootView(
            store: store,
            onDockTap: { [weak self] in self?.dockToNearestEdge() },
            onExpandTap: { [weak self] in self?.expandFromEdge() },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(x: 0, y: 0, width: AlarmLayout.width, height: AlarmLayout.baseHeight)
        panel.contentView = hosting

        store.$isAddingTask.combineLatest(store.$activeAlert)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.updatePanelHeight() }
            .store(in: &cancellables)

        restorePosition()
        store.start()
        panel.orderFrontRegardless()
    }

    private func desiredHeight() -> CGFloat {
        if store.isDocked { return AlarmLayout.baseHeight }
        if let alert = store.activeAlert,
           alert.content.count > 22 || alert.content.contains("\n") || !alert.shellCommand.isEmpty {
            return AlarmLayout.baseHeight + AlarmLayout.scrollExtraHeight
        }
        if store.isAddingTask {
            return AlarmLayout.baseHeight + AlarmLayout.addExtraHeight
        }
        return AlarmLayout.baseHeight
    }

    private func updatePanelHeight() {
        guard !store.isDocked else { return }
        let newH = desiredHeight()
        let old = panel.frame
        // Disable background window-drag while the form is open so TextFields/Buttons never get swallowed
        panel.isMovableByWindowBackground = !store.isAddingTask
        if abs(old.height - newH) > 1 {
            let screen = currentScreenFrame()
            // Keep top edge anchored, but clamp inside screen visibleFrame so bottom buttons are never clipped
            var newOriginY = old.maxY - newH
            if newOriginY < screen.minY + 8 {
                newOriginY = min(screen.minY + 8, screen.maxY - newH)
            }
            let target = NSRect(x: old.origin.x, y: newOriginY, width: AlarmLayout.width, height: newH)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
            }
        }
        if store.isAddingTask {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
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

    private func currentScreenFrame() -> NSRect {
        screenFrame(for: nil)
    }

    private func restorePosition() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil, defaults.object(forKey: posYKey) != nil {
            let x = CGFloat(defaults.double(forKey: posXKey))
            let y = CGFloat(defaults.double(forKey: posYKey))
            let savedDock = DockEdge(rawValue: defaults.string(forKey: dockKey) ?? "none") ?? .none
            let probeX = savedDock == .none ? x + AlarmLayout.width / 2 : x + AlarmLayout.peekWidth / 2
            let screen = screenFrame(for: NSPoint(x: probeX, y: y + 60))
            let clampedY = min(max(y, screen.minY), screen.maxY - AlarmLayout.baseHeight)
            if savedDock != .none {
                panel.setFrameOrigin(NSPoint(x: x, y: clampedY))
                dock(to: savedDock, on: screen, animated: false)
                return
            }
            let clampedX = min(max(x, screen.minX), screen.maxX - AlarmLayout.width)
            panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        } else {
            let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            panel.setFrameOrigin(NSPoint(
                x: screen.maxX - AlarmLayout.width - 24,
                y: screen.maxY - AlarmLayout.baseHeight - 280
            ))
        }
    }

    private func savePosition(origin: NSPoint? = nil) {
        let pt = origin ?? panel.frame.origin
        let defaults = UserDefaults.standard
        defaults.set(Double(pt.x), forKey: posXKey)
        defaults.set(Double(pt.y), forKey: posYKey)
        defaults.set(store.dockEdge.rawValue, forKey: dockKey)
    }

    private func handleDragFinished() {
        guard !store.isDocked else { return }
        let screen = currentScreenFrame()
        let f = panel.frame
        if f.minX - screen.minX <= AlarmLayout.snapThreshold {
            dock(to: .left, on: screen, animated: true)
        } else if screen.maxX - f.maxX <= AlarmLayout.snapThreshold {
            dock(to: .right, on: screen, animated: true)
        } else {
            savePosition()
        }
    }

    private func dockToNearestEdge() {
        let screen = currentScreenFrame()
        let distLeft = abs(panel.frame.minX - screen.minX)
        let distRight = abs(screen.maxX - panel.frame.maxX)
        dock(to: distLeft <= distRight ? .left : .right, on: screen, animated: true)
    }

    private func dock(to edge: DockEdge, on screen: NSRect? = nil, animated: Bool) {
        guard edge != .none else { return }
        let scr = screen ?? currentScreenFrame()
        let dockH: CGFloat = 120
        let y = min(max(panel.frame.midY - dockH / 2, scr.minY), scr.maxY - dockH)
        let targetX: CGFloat = (edge == .left)
            ? scr.minX
            : scr.maxX - AlarmLayout.peekWidth

        lastDockedAt = Date()
        store.dockEdge = edge
        store.isAddingTask = false
        panel.isMovableByWindowBackground = false
        let target = NSRect(x: targetX, y: y, width: AlarmLayout.peekWidth, height: dockH)
        panel.setFrame(target, display: true, animate: false)
        savePosition(origin: target.origin)
    }

    private func expandFromEdge() {
        guard Date().timeIntervalSince(lastDockedAt) > 0.25 else { return }
        let screen = screenFrame(for: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        let h = desiredHeight()
        let y = min(max(panel.frame.midY - h / 2, screen.minY), screen.maxY - h)
        let targetX: CGFloat = (store.dockEdge == .left)
            ? screen.minX + AlarmLayout.expandMargin
            : screen.maxX - AlarmLayout.width - AlarmLayout.expandMargin

        store.dockEdge = .none
        panel.isMovableByWindowBackground = true
        let target = NSRect(x: targetX, y: y, width: AlarmLayout.width, height: h)
        panel.setFrame(target, display: true, animate: false)
        savePosition(origin: target.origin)
    }
}

@main
struct TaskTimerEntry {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            let cal = Calendar(identifier: .gregorian)
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            for unit in IntervalUnit.allCases {
                let next = unit.nextDate(from: base, value: 2)
                precondition(next > base, "IntervalUnit \(unit) failed")
            }
            let fmt = TimerStore.formatCountdown(base.addingTimeInterval(3665), from: base)
            precondition(fmt == "01:01:05", "Countdown format mismatch: \(fmt)")

            // Verify China holiday & makeup workday & overnight time window
            let nationalDay = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 10, minute: 0))!
            let makeupSat   = cal.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 10, minute: 0))!
            let lateNight   = cal.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 23, minute: 30))!
            let noon        = cal.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12, minute: 0))!
            precondition(!ScheduleValidator.isDayAllowed(nationalDay, rule: .skipCNHolidays, cal: cal), "2026-10-01 must be skipped")
            precondition(ScheduleValidator.isDayAllowed(makeupSat, rule: .skipCNHolidays, cal: cal), "2026-10-10 makeup workday must be allowed")
            precondition(ScheduleValidator.isTimeAllowed(lateNight, startMin: 22 * 60, endMin: 7 * 60, cal: cal), "Overnight 22:00-07:00 must allow 23:30")
            precondition(!ScheduleValidator.isTimeAllowed(noon, startMin: 22 * 60, endMin: 7 * 60, cal: cal), "Overnight 22:00-07:00 must reject 12:00")

            // Verify task update preserves fire date on content-only edit and reschedules on interval change
            MainActor.assumeIsolated {
                let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("tasktimer-selftest-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                let s = TimerStore(storageURL: tmpURL)
                s.addTask(content: "old", value: 10, unit: .minute, repeating: false, shell: "", dayRule: .everyday, limitTimeWindow: false, windowStartMinute: 540, windowEndMinute: 1080)
                let orig = s.tasks[0]
                s.updateTask(id: orig.id, content: "renamed", value: 10, unit: .minute, repeating: true, shell: "echo ok", dayRule: .everyday, limitTimeWindow: false, windowStartMinute: 540, windowEndMinute: 1080)
                precondition(s.tasks[0].content == "renamed" && s.tasks[0].isRepeating && s.tasks[0].shellCommand == "echo ok", "Content/flags update failed")
                precondition(s.tasks[0].nextFireDate == orig.nextFireDate, "Content-only update should keep nextFireDate")
                s.updateTask(id: orig.id, content: "renamed", value: 2, unit: .hour, repeating: true, shell: "echo ok", dayRule: .everyday, limitTimeWindow: false, windowStartMinute: 540, windowEndMinute: 1080)
                precondition(s.tasks[0].intervalValue == 2 && s.tasks[0].unit == .hour && s.tasks[0].nextFireDate > orig.nextFireDate, "Schedule update should recalculate nextFireDate")
            }
            print("SELF-TEST OK | units=6 | holidays+overnight+update verified | countdown=\(fmt)")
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

import AppKit
import CoreImage
import SwiftUI

enum ObserverLayout {
    static let defaultWidth: CGFloat = 400
    static let defaultHeight: CGFloat = 480
    static let bannerSingleRowHeight: CGFloat = 158
    static let bannerTwoRowHeight: CGFloat = 250
    static let bannerApprovalExtraHeight: CGFloat = 132
    static let bannerMargin: CGFloat = 8
    static let resizeHitThickness: CGFloat = 7
    static let minSize = NSSize(width: 300, height: 156)
    static let peekWidth: CGFloat = 26
    static let dockHeight: CGFloat = 138
    static let snapThreshold: CGFloat = 24
    static let expandMargin: CGFloat = 14
}

enum WindowStyleMode: String, CaseIterable {
    case standard = "standard"
    case topBanner = "topBanner"
    case bottomBanner = "bottomBanner"
    case custom = "custom"

    static let presets: [WindowStyleMode] = [.standard, .topBanner, .bottomBanner]

    var label: String {
        switch self {
        case .standard: return "标准浮窗"
        case .topBanner: return "顶部横幅"
        case .bottomBanner: return "底部横幅"
        case .custom: return "自由尺寸"
        }
    }

    var iconName: String {
        switch self {
        case .standard: return "macwindow"
        case .topBanner: return "rectangle.topthird.inset.filled"
        case .bottomBanner: return "rectangle.bottomthird.inset.filled"
        case .custom: return "arrow.up.left.and.arrow.down.right"
        }
    }

    var isPreset: Bool { self != .custom }
    var isBanner: Bool { self == .topBanner || self == .bottomBanner }
    var floatsAboveOthers: Bool { isPreset }
}

enum BannerLayoutMode: Equatable, Hashable {
    case auto
    case singleRow
    case columns(Int)

    static let defaultsKey = "AgentTaskObserver.bannerLayout"
    static let allOptions: [BannerLayoutMode] = [.auto, .singleRow] + (1...10).map { .columns($0) }

    init?(rawValue: String) {
        if rawValue == "auto" {
            self = .auto
        } else if rawValue == "singleRow" {
            self = .singleRow
        } else if rawValue.hasPrefix("cols:"), let n = Int(rawValue.dropFirst(5)), (1...10).contains(n) {
            self = .columns(n)
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .auto: return "auto"
        case .singleRow: return "singleRow"
        case .columns(let n): return "cols:\(min(max(n, 1), 10))"
        }
    }

    var label: String {
        switch self {
        case .auto: return "自动"
        case .singleRow: return "单行平铺"
        case .columns(let n): return "每行 \(n) 个"
        }
    }
}

struct ResizeEdge: OptionSet, Equatable {
    let rawValue: Int
    static let left   = ResizeEdge(rawValue: 1 << 0)
    static let right  = ResizeEdge(rawValue: 1 << 1)
    static let bottom = ResizeEdge(rawValue: 1 << 2)
    static let top    = ResizeEdge(rawValue: 1 << 3)
}

enum WindowGeometry {
    static func hitTestResizeEdge(
        point: NSPoint,
        bounds: NSSize,
        thickness: CGFloat = ObserverLayout.resizeHitThickness
    ) -> ResizeEdge {
        guard point.x >= 0, point.x <= bounds.width,
              point.y >= 0, point.y <= bounds.height else { return [] }
        var edge: ResizeEdge = []
        if point.x <= thickness {
            edge.insert(.left)
        } else if point.x >= bounds.width - thickness {
            edge.insert(.right)
        }
        if point.y <= thickness {
            edge.insert(.bottom)
        } else if point.y >= bounds.height - thickness {
            edge.insert(.top)
        }
        return edge
    }

    static func resizedFrame(
        from startFrame: NSRect,
        edge: ResizeEdge,
        deltaX: CGFloat,
        deltaY: CGFloat,
        minSize: NSSize = ObserverLayout.minSize,
        visibleScreen: NSRect
    ) -> NSRect {
        var minX = startFrame.minX
        var maxX = startFrame.maxX
        var minY = startFrame.minY
        var maxY = startFrame.maxY

        if edge.contains(.left) {
            minX = min(max(minX + deltaX, visibleScreen.minX), maxX - minSize.width)
        } else if edge.contains(.right) {
            maxX = max(min(maxX + deltaX, visibleScreen.maxX), minX + minSize.width)
        }

        if edge.contains(.bottom) {
            minY = min(max(minY + deltaY, visibleScreen.minY), maxY - minSize.height)
        } else if edge.contains(.top) {
            maxY = max(min(maxY + deltaY, visibleScreen.maxY), minY + minSize.height)
        }

        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func bannerColumns(for width: CGFloat, layout: BannerLayoutMode) -> Int {
        switch layout {
        case .auto:
            return max(1, Int((width + 10) / 340))
        case .singleRow:
            return 1
        case .columns(let n):
            return min(max(n, 1), 10)
        }
    }

    static func bannerHeight(
        for taskCount: Int,
        width: CGFloat,
        layout: BannerLayoutMode = .auto,
        hasPendingApprovals: Bool
    ) -> CGFloat {
        let rows: Int
        if layout == .singleRow {
            rows = 1
        } else {
            let cols = bannerColumns(for: width, layout: layout)
            rows = max(1, (max(1, taskCount) + cols - 1) / cols)
        }
        let base = rows <= 1 ? ObserverLayout.bannerSingleRowHeight : ObserverLayout.bannerTwoRowHeight
        return base + (hasPendingApprovals ? ObserverLayout.bannerApprovalExtraHeight : 0)
    }

    static func anchoredBannerFrame(
        for style: WindowStyleMode,
        preserving current: NSRect,
        on screen: NSRect,
        taskCount: Int = 1,
        bannerLayout: BannerLayoutMode = .auto,
        hasPendingApprovals: Bool = false
    ) -> NSRect {
        let margin = ObserverLayout.bannerMargin
        let w = max(ObserverLayout.minSize.width, screen.width - margin * 2)
        let bannerH = bannerHeight(
            for: taskCount,
            width: w,
            layout: bannerLayout,
            hasPendingApprovals: hasPendingApprovals
        )
        let h = min(bannerH, max(ObserverLayout.minSize.height, screen.height - margin * 2))
        let minX = screen.minX + margin
        let maxX = max(minX, screen.maxX - w - margin)
        let x = min(max(current.minX, minX), maxX)
        let minY = screen.minY + margin
        let maxY = max(minY, screen.maxY - h - margin)
        let y: CGFloat
        if style == .bottomBanner {
            y = min(max(current.minY, minY), maxY)
        } else {
            y = min(max(current.maxY - h, minY), maxY)
        }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    static func presetFrame(
        for style: WindowStyleMode,
        on screen: NSRect,
        currentFrame: NSRect? = nil,
        taskCount: Int = 1,
        bannerLayout: BannerLayoutMode = .auto,
        hasPendingApprovals: Bool = false
    ) -> NSRect {
        let margin = ObserverLayout.bannerMargin
        switch style {
        case .topBanner:
            let w = max(ObserverLayout.minSize.width, screen.width - margin * 2)
            let bannerH = bannerHeight(
                for: taskCount,
                width: w,
                layout: bannerLayout,
                hasPendingApprovals: hasPendingApprovals
            )
            let h = min(bannerH, max(ObserverLayout.minSize.height, screen.height - margin * 2))
            return NSRect(x: screen.minX + margin, y: screen.maxY - h - margin, width: w, height: h)
        case .bottomBanner:
            let w = max(ObserverLayout.minSize.width, screen.width - margin * 2)
            let bannerH = bannerHeight(
                for: taskCount,
                width: w,
                layout: bannerLayout,
                hasPendingApprovals: hasPendingApprovals
            )
            let h = min(bannerH, max(ObserverLayout.minSize.height, screen.height - margin * 2))
            return NSRect(x: screen.minX + margin, y: screen.minY + margin, width: w, height: h)
        case .standard, .custom:
            let w = min(ObserverLayout.defaultWidth, max(ObserverLayout.minSize.width, screen.width - 28))
            let h = min(ObserverLayout.defaultHeight, max(ObserverLayout.minSize.height, screen.height - 28))
            if let current = currentFrame {
                let x = min(max(current.minX, screen.minX + 12), max(screen.minX + 12, screen.maxX - w - 12))
                let y = min(max(current.maxY - h, screen.minY + 12), max(screen.minY + 12, screen.maxY - h - 12))
                return NSRect(x: x, y: y, width: w, height: h)
            }
            return NSRect(
                x: screen.minX + 24,
                y: max(screen.minY + 12, screen.maxY - h - 48),
                width: w,
                height: h
            )
        }
    }

    static func windowLevel(isDocked: Bool, isMaximized: Bool, style: WindowStyleMode) -> NSWindow.Level {
        if isDocked { return .floating }
        if isMaximized { return .normal }
        return style.floatsAboveOthers ? .floating : .normal
    }

    static func autoColumns(
        for width: CGFloat,
        isMaximized: Bool,
        isBanner: Bool = false,
        bannerLayout: BannerLayoutMode = .auto,
        maxColumns: Int
    ) -> Int {
        if isMaximized { return max(1, maxColumns) }
        if isBanner { return bannerColumns(for: width, layout: bannerLayout) }
        return max(1, min(6, Int((width + 10) / 330)))
    }

    enum PointerReleaseOutcome: Equatable {
        case none
        case dragFinished
        case resizeFinished
    }

    static func pointerReleaseOutcome(
        from startFrame: NSRect,
        to endFrame: NSRect,
        isEdgeResize: Bool
    ) -> PointerReleaseOutcome {
        let sizeChanged = abs(endFrame.width - startFrame.width) > 1 || abs(endFrame.height - startFrame.height) > 1
        if isEdgeResize {
            return sizeChanged ? .resizeFinished : .none
        }
        if sizeChanged {
            return .none
        }
        let posChanged = hypot(endFrame.origin.x - startFrame.origin.x, endFrame.origin.y - startFrame.origin.y) > 2
        return posChanged ? .dragFinished : .none
    }
}

@MainActor
final class ResizableFloatingPanel: NSPanel {
    var onDragFinished: (() -> Void)?
    var onResizeFinished: (() -> Void)?
    var isDockedProvider: (() -> Bool)?
    var canResizeProvider: (() -> Bool)?
    var visibleScreenProvider: (() -> NSRect)?
    var onDockedClick: (() -> Void)?
    var onDockedPressChanged: ((Bool) -> Void)?
    var allowsKeyFocus: Bool = false
    private var startFrame: NSRect?
    private var activeResizeEdge: ResizeEdge = []
    private var hoveringResizeEdge: ResizeEdge = []
    private var resizeStartMouse: NSPoint = .zero
    private var resizeStartFrame: NSRect = .zero
    private var resizeTrackingArea: NSTrackingArea?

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
        acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    func cancelPendingDragTracking() {
        startFrame = nil
    }

    func installResizeTrackingArea() {
        guard let view = contentView else { return }
        if let existing = resizeTrackingArea {
            view.removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        view.addTrackingArea(area)
        resizeTrackingArea = area
    }

    private func cursor(for edge: ResizeEdge) -> NSCursor {
        let horiz = edge.contains(.left) || edge.contains(.right)
        let vert = edge.contains(.top) || edge.contains(.bottom)
        if horiz && vert {
            if #available(macOS 15.0, *) {
                let pos: NSCursor.FrameResizePosition
                if edge.contains(.top) && edge.contains(.left) {
                    pos = .topLeft
                } else if edge.contains(.top) && edge.contains(.right) {
                    pos = .topRight
                } else if edge.contains(.bottom) && edge.contains(.left) {
                    pos = .bottomLeft
                } else {
                    pos = .bottomRight
                }
                return NSCursor.frameResize(position: pos, directions: .all)
            }
            return .crosshair
        }
        if horiz { return .resizeLeftRight }
        if vert { return .resizeUpDown }
        return .arrow
    }

    private func updateHoverCursor(for event: NSEvent) {
        guard activeResizeEdge.isEmpty else { return }
        guard canResizeProvider?() == true else {
            if !hoveringResizeEdge.isEmpty {
                hoveringResizeEdge = []
                NSCursor.arrow.set()
            }
            return
        }
        let edge = WindowGeometry.hitTestResizeEdge(point: event.locationInWindow, bounds: frame.size)
        if edge != hoveringResizeEdge {
            if !edge.isEmpty {
                cursor(for: edge).set()
            } else if !hoveringResizeEdge.isEmpty {
                NSCursor.arrow.set()
            }
            hoveringResizeEdge = edge
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverCursor(for: event)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if activeResizeEdge.isEmpty && !hoveringResizeEdge.isEmpty {
            hoveringResizeEdge = []
            NSCursor.arrow.set()
        }
        super.mouseExited(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved {
            updateHoverCursor(for: event)
            super.sendEvent(event)
            return
        }
        if event.type == .mouseExited {
            if activeResizeEdge.isEmpty && !hoveringResizeEdge.isEmpty {
                hoveringResizeEdge = []
                NSCursor.arrow.set()
            }
            super.sendEvent(event)
            return
        }
        if event.type == .leftMouseDown {
            if canResizeProvider?() == true {
                let edge = WindowGeometry.hitTestResizeEdge(point: event.locationInWindow, bounds: frame.size)
                if !edge.isEmpty {
                    activeResizeEdge = edge
                    resizeStartFrame = frame
                    resizeStartMouse = NSEvent.mouseLocation
                    cursor(for: edge).set()
                    return
                }
            }
            startFrame = frame
            if isDockedProvider?() == true {
                onDockedPressChanged?(true)
            }
        }
        if event.type == .leftMouseDragged, !activeResizeEdge.isEmpty {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - resizeStartMouse.x
            let dy = currentMouse.y - resizeStartMouse.y
            let screen = visibleScreenProvider?()
                ?? (self.screen ?? NSScreen.main)?.visibleFrame
                ?? resizeStartFrame.insetBy(dx: -2000, dy: -2000)
            let next = WindowGeometry.resizedFrame(
                from: resizeStartFrame,
                edge: activeResizeEdge,
                deltaX: dx,
                deltaY: dy,
                minSize: ObserverLayout.minSize,
                visibleScreen: screen
            )
            setFrame(next, display: true)
            return
        }
        if event.type == .leftMouseUp, !activeResizeEdge.isEmpty {
            let outcome = WindowGeometry.pointerReleaseOutcome(
                from: resizeStartFrame,
                to: frame,
                isEdgeResize: true
            )
            activeResizeEdge = []
            hoveringResizeEdge = []
            NSCursor.arrow.set()
            if outcome == .resizeFinished {
                onResizeFinished?()
            }
            return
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
            if WindowGeometry.pointerReleaseOutcome(from: old, to: frame, isEdgeResize: false) == .dragFinished {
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

// The review is a sibling window, never a sheet or child of the approval panel.
@MainActor
final class WorkReviewWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?

    static func activity(_ tasks: [AgentTaskItem]) -> [String: String] {
        var byKey = [String: [AgentTaskItem]]()
        for task in tasks where task.approvalSession != nil || task.terminalTargetId != nil {
            guard let key = SessionPinning.key(for: task) else { continue }
            byKey[key, default: []].append(task)
        }
        return byKey.compactMapValues { instances in
            if instances.contains(where: { !$0.approvals.isEmpty }) { return "待审批" }
            guard instances.count == 1, let task = instances.first else { return nil }
            return task.state == .done ? "空闲" : task.state.rawValue
        }
    }

    func show(model: ObserverModel, showPanel: @escaping () -> Void) {
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 740),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable],
                               backing: .buffered, defer: false)
            win.title = "工作回顾"
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.level = .normal
            // Zoom in the same Space so the observer can always be brought forward.
            win.collectionBehavior = [.fullScreenNone]
            let host = NSHostingView(rootView: WorkReviewView(model: model, showPanel: showPanel))
            host.sizingOptions = []
            win.contentView = host
            win.contentMinSize = NSSize(width: 820, height: 500)
            if let screen = win.screen ?? NSScreen.main {
                let area = screen.visibleFrame
                win.setFrame(NSRect(origin: area.origin, size: NSSize(width: min(1160, area.width),
                                                                      height: min(760, area.height))), display: false)
            }
            win.center()
            win.setFrameAutosaveName("AgentTaskObserver.WorkReview")
            window = win
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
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
    private let styleKey = "AgentTaskObserver.windowStyle"
    private var sleepAssertion: NSObjectProtocol?
    private var sleepScheduleTimer: Timer?
    private let reviewWindow = WorkReviewWindow()
    private var pairingQRWindow: NSPanel?
    private var pairingQRCode: String?
    private var pairingQRURL: String?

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

    private func makeQRCodeImage(for text: String, size: CGFloat = 220) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator"),
              let data = text.data(using: .utf8) else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: ciImage)
        let src = NSImage(size: rep.size)
        src.addRepresentation(rep)
        let quiet: CGFloat = 14
        let out = NSImage(size: NSSize(width: size, height: size))
        out.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: size, height: size).fill()
        NSGraphicsContext.current?.imageInterpolation = .none
        src.draw(in: NSRect(x: quiet, y: quiet, width: size - quiet * 2, height: size - quiet * 2),
                 from: NSRect(origin: .zero, size: rep.size),
                 operation: .sourceOver, fraction: 1.0)
        out.unlockFocus()
        return out
    }

    @objc private func copyPairingQRLink() {
        guard let url = pairingQRURL, !url.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url, forType: .string)
    }

    @objc private func closePairingQRWindow() {
        pairingQRWindow?.close()
        pairingQRWindow = nil
        pairingQRCode = nil
        pairingQRURL = nil
    }

    private func showPairingQRCodeDialog() {
        closePairingQRWindow()
        let mode = WebServer.live.mode
        let url = WebServer.live.accessURL(for: mode)
        let code = URLComponents(string: url)?.queryItems?.first(where: { $0.name == "pair" })?.value
        pairingQRCode = code
        pairingQRURL = url

        var tip = "打开手机 App，点击「扫码配对」扫描下方二维码，配对成功后此窗口将自动关闭（一次性配对码 2 分钟内有效）。"
        if mode == .localOnly {
            tip += "\n提示：当前为仅本机 / USB 模式（127.0.0.1），若走局域网或 VPN，请先切换为「私有模式」。"
        }

        let width: CGFloat = 320
        let height: CGFloat = mode == .localOnly ? 416 : 388
        let win = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "手机扫码配对（\(mode.label)）"
        win.isFloatingPanel = true
        win.level = .floating
        win.isReleasedWhenClosed = false
        win.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let tipHeight: CGFloat = mode == .localOnly ? 72 : 44
        let tipField = NSTextField(wrappingLabelWithString: tip)
        tipField.frame = NSRect(x: 20, y: height - 16 - tipHeight, width: width - 40, height: tipHeight)
        tipField.font = .systemFont(ofSize: 12)
        tipField.textColor = .secondaryLabelColor
        content.addSubview(tipField)

        let qrSize: CGFloat = 220
        let qrY = height - 16 - tipHeight - 12 - qrSize
        let imageView = NSImageView(frame: NSRect(x: (width - qrSize) / 2, y: qrY, width: qrSize, height: qrSize))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = makeQRCodeImage(for: url, size: qrSize)
        content.addSubview(imageView)

        let urlField = NSTextField(labelWithString: url)
        urlField.frame = NSRect(x: 16, y: 52, width: width - 32, height: 24)
        urlField.alignment = .center
        urlField.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        urlField.textColor = .secondaryLabelColor
        urlField.lineBreakMode = .byTruncatingMiddle
        urlField.isSelectable = true
        content.addSubview(urlField)

        let copyBtn = NSButton(title: "拷贝链接", target: self, action: #selector(copyPairingQRLink))
        copyBtn.bezelStyle = .rounded
        copyBtn.frame = NSRect(x: width - 190, y: 14, width: 88, height: 28)
        content.addSubview(copyBtn)

        let closeBtn = NSButton(title: "关闭", target: self, action: #selector(closePairingQRWindow))
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"
        closeBtn.frame = NSRect(x: width - 94, y: 14, width: 74, height: 28)
        content.addSubview(closeBtn)

        win.contentView = content
        pairingQRWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installEditMenu()

        panel = ResizableFloatingPanel()
        panel.onDragFinished = { [weak self] in self?.handleDragFinished() }
        panel.onResizeFinished = { [weak self] in self?.handleResizeFinished() }
        panel.isDockedProvider = { [weak self] in self?.model.isDocked ?? false }
        panel.canResizeProvider = { [weak self] in
            guard let self else { return false }
            return !self.model.isDocked && !self.model.isMaximized
        }
        panel.visibleScreenProvider = { [weak self] in
            self?.screenFrame() ?? (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        }
        panel.onDockedClick = { [weak self] in self?.expandFromEdge() }
        panel.onDockedPressChanged = { [weak self] pressed in self?.model.isDockPressed = pressed }

        let root = ObserverRootView(
            model: model,
            onMinimize: { [weak self] in self?.dockToNearestEdge() },
            onToggleMaximize: { [weak self] in self?.toggleMaximize() },
            onExpand: { [weak self] in self?.expandFromEdge() },
            onClose: { NSApp.terminate(nil) },
            onSelectWindowStyle: { [weak self] style in self?.applyStylePreset(style) },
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
            onShowPairingQR: { [weak self] in
                self?.showPairingQRCodeDialog()
            },
            onShowReview: { [weak self] in
                guard let self else { return }
                self.reviewWindow.show(model: self.model) { [weak self] in
                    guard let self else { return }
                    if self.model.isDocked { self.expandFromEdge() }
                    if self.model.hasPendingApprovals && self.model.hasActiveFilter {
                        let visible = Set(self.model.filteredTasks.map(\.id))
                        if self.model.pendingApprovals.contains(where: { !visible.contains($0.task.id) }) {
                            self.model.clearAllFilters()
                        }
                    }
                    self.panel.orderFrontRegardless()
                }
            },
            webModeProvider: { WebServer.live.mode },
            onSelectWebMode: { mode in WebServer.live.setMode(mode) },
            onRotateToken: { WebServer.live.rotateToken() },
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
        panel.installResizeTrackingArea()

        restoreFrame()
        model.onBannerLayoutChanged = { [weak self] in
            self?.syncBannerHeight()
        }
        PermissionBridge.live.start { [weak model] in
            Task { @MainActor in model?.refreshApprovals() }
        } onMissingSession: { [weak model] done in
            Task { @MainActor in model?.refresh(onCollected: done) }
        }
        model.start()
        CodexRecovery.live.start()
        WebServer.live.onUpdateSleep = { [weak self] enabled, scheduleEnabled, startMinute, endMinute in
            guard let self else { return }
            let d = UserDefaults.standard
            d.set(enabled, forKey: SleepSchedule.enabledKey)
            d.set(scheduleEnabled, forKey: SleepSchedule.scheduleEnabledKey)
            d.set(startMinute, forKey: SleepSchedule.startMinuteKey)
            d.set(endMinute, forKey: SleepSchedule.endMinuteKey)
            self.evaluateSleepSchedule()
        }
        WebServer.live.onPairSucceeded = { [weak self] code in
            Task { @MainActor in
                guard let self, self.pairingQRCode == code else { return }
                self.closePairingQRWindow()
            }
        }
        WebServer.live.start(model: model)
        evaluateSleepSchedule()
        sleepScheduleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluateSleepSchedule() }
        }
        panel.orderFrontRegardless()
    }

    func applicationWillTerminate(_ notification: Notification) {
        CodexRecovery.live.stop()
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
        let savedStyle = WindowStyleMode(rawValue: defaults.string(forKey: styleKey) ?? "") ?? .standard
        model.windowStyle = savedStyle
        if let str = defaults.string(forKey: frameKey), !str.isEmpty {
            let rect = NSRectFromString(str)
            if rect.width >= ObserverLayout.minSize.width && rect.height >= ObserverLayout.minSize.height {
                let screen = screenFrame(for: NSPoint(x: rect.midX, y: rect.midY))
                let normal: NSRect
                if savedStyle.isBanner {
                    normal = WindowGeometry.anchoredBannerFrame(
                        for: savedStyle,
                        preserving: rect,
                        on: screen,
                        taskCount: model.filteredTasks.count,
                        bannerLayout: model.bannerLayout,
                        hasPendingApprovals: model.hasPendingApprovals
                    )
                } else {
                    let w = min(rect.width, screen.width)
                    let h = min(rect.height, screen.height)
                    let clampedX = min(max(rect.origin.x, screen.minX), screen.maxX - w)
                    let clampedY = min(max(rect.origin.y, screen.minY), screen.maxY - h)
                    normal = NSRect(x: clampedX, y: clampedY, width: w, height: h)
                }
                savedNormalRect = normal
                applyWindowLevel()
                panel.setFrame(normal, display: true)
                if savedDock != .none {
                    dock(to: savedDock, on: screen)
                }
                return
            }
        }
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaultRect = WindowGeometry.presetFrame(
            for: savedStyle,
            on: screen,
            taskCount: model.filteredTasks.count,
            bannerLayout: model.bannerLayout,
            hasPendingApprovals: model.hasPendingApprovals
        )
        savedNormalRect = defaultRect
        applyWindowLevel()
        panel.setFrame(defaultRect, display: true)
    }

    private func saveNormalFrame(_ rect: NSRect) {
        savedNormalRect = rect
        UserDefaults.standard.set(NSStringFromRect(rect), forKey: frameKey)
    }

    private func saveDock(_ edge: DockEdge) {
        UserDefaults.standard.set(edge.rawValue, forKey: dockKey)
    }

    private func saveStyle(_ style: WindowStyleMode) {
        UserDefaults.standard.set(style.rawValue, forKey: styleKey)
    }

    private func applyWindowLevel() {
        panel.level = WindowGeometry.windowLevel(
            isDocked: model.isDocked,
            isMaximized: model.isMaximized,
            style: model.windowStyle
        )
    }

    private func syncBannerHeight() {
        guard !model.isDocked, !model.isMaximized, model.windowStyle.isBanner else { return }
        let cur = panel.frame
        let screen = screenFrame()
        let target = WindowGeometry.anchoredBannerFrame(
            for: model.windowStyle,
            preserving: cur,
            on: screen,
            taskCount: model.filteredTasks.count,
            bannerLayout: model.bannerLayout,
            hasPendingApprovals: model.hasPendingApprovals
        )
        if abs(cur.height - target.height) > 1 || abs(cur.origin.y - target.origin.y) > 1 || abs(cur.width - target.width) > 1 {
            panel.cancelPendingDragTracking()
            panel.setFrame(target, display: true, animate: false)
            saveNormalFrame(target)
        }
    }

    private func applyStylePreset(_ style: WindowStyleMode) {
        if model.isDocked {
            model.isDockPressed = false
            model.dockEdge = .none
            saveDock(.none)
        }
        if model.isMaximized {
            model.isMaximized = false
        }
        let screen = screenFrame()
        let anchor = (model.windowStyle == .standard) ? panel.frame : savedNormalRect
        let target = WindowGeometry.presetFrame(
            for: style,
            on: screen,
            currentFrame: anchor,
            taskCount: model.filteredTasks.count,
            bannerLayout: model.bannerLayout,
            hasPendingApprovals: model.hasPendingApprovals
        )
        model.windowStyle = style
        saveStyle(style)
        panel.isMovableByWindowBackground = true
        panel.minSize = ObserverLayout.minSize
        applyWindowLevel()
        panel.cancelPendingDragTracking()
        panel.setFrame(target, display: true, animate: false)
        saveNormalFrame(target)
        panel.orderFrontRegardless()
    }

    private func handleDragFinished() {
        guard !model.isDocked, !model.isMaximized else { return }
        let screen = screenFrame()
        let f = panel.frame
        let canSnapDock = !model.windowStyle.isBanner && f.width < screen.width - ObserverLayout.snapThreshold * 4
        if canSnapDock && f.minX - screen.minX <= ObserverLayout.snapThreshold {
            saveNormalFrame(f)
            dock(to: .left, on: screen)
        } else if canSnapDock && screen.maxX - f.maxX <= ObserverLayout.snapThreshold {
            saveNormalFrame(f)
            dock(to: .right, on: screen)
        } else {
            saveNormalFrame(f)
        }
    }

    private func handleResizeFinished() {
        guard !model.isDocked, !model.isMaximized else { return }
        if model.windowStyle != .custom {
            model.windowStyle = .custom
            saveStyle(.custom)
            applyWindowLevel()
        }
        saveNormalFrame(panel.frame)
    }

    private func toggleMaximize() {
        if model.isDocked { expandFromEdge() }
        let screen = screenFrame()
        if model.isMaximized {
            model.isMaximized = false
            panel.isMovableByWindowBackground = true
            panel.minSize = ObserverLayout.minSize
            applyWindowLevel()
            let restore = frameBeforeMaximize ?? savedNormalRect ?? WindowGeometry.presetFrame(for: model.windowStyle, on: screen)
            panel.cancelPendingDragTracking()
            panel.setFrame(restore, display: true, animate: false)
        } else {
            frameBeforeMaximize = panel.frame
            saveNormalFrame(panel.frame)
            model.isMaximized = true
            panel.isMovableByWindowBackground = false
            applyWindowLevel()
            panel.cancelPendingDragTracking()
            panel.setFrame(screen, display: true, animate: false)
        }
    }

    private func dockToNearestEdge() {
        if model.isMaximized {
            model.isMaximized = false
            if let r = frameBeforeMaximize {
                panel.cancelPendingDragTracking()
                panel.setFrame(r, display: false)
            }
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
        applyWindowLevel()
        panel.minSize = NSSize(width: ObserverLayout.peekWidth, height: dockH)
        let target = NSRect(x: targetX, y: y, width: ObserverLayout.peekWidth, height: dockH)
        panel.cancelPendingDragTracking()
        panel.setFrame(target, display: true, animate: false)
        saveDock(edge)
    }

    private func expandFromEdge() {
        guard Date().timeIntervalSince(lastDockedAt) > 0.25 else { return }
        let screen = screenFrame(for: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        let target: NSRect
        if model.windowStyle.isBanner {
            if let base = savedNormalRect {
                target = WindowGeometry.anchoredBannerFrame(
                    for: model.windowStyle,
                    preserving: base,
                    on: screen,
                    taskCount: model.filteredTasks.count,
                    bannerLayout: model.bannerLayout,
                    hasPendingApprovals: model.hasPendingApprovals
                )
            } else {
                target = WindowGeometry.presetFrame(
                    for: model.windowStyle,
                    on: screen,
                    taskCount: model.filteredTasks.count,
                    bannerLayout: model.bannerLayout,
                    hasPendingApprovals: model.hasPendingApprovals
                )
            }
        } else {
            let base = savedNormalRect ?? NSRect(x: 0, y: 0, width: ObserverLayout.defaultWidth, height: ObserverLayout.defaultHeight)
            let w = min(max(base.width, ObserverLayout.minSize.width), screen.width - 28)
            let h = min(max(base.height, ObserverLayout.minSize.height), screen.height - 28)
            let y = min(max(panel.frame.midY - h / 2, screen.minY), screen.maxY - h)
            let targetX: CGFloat = (model.dockEdge == .left)
                ? screen.minX + ObserverLayout.expandMargin
                : screen.maxX - w - ObserverLayout.expandMargin
            target = NSRect(x: targetX, y: y, width: w, height: h)
        }

        model.isDockPressed = false
        model.dockEdge = .none
        model.refresh()
        panel.isMovableByWindowBackground = true
        panel.minSize = ObserverLayout.minSize
        applyWindowLevel()
        panel.cancelPendingDragTracking()
        panel.setFrame(target, display: true, animate: false)
        saveDock(.none)
        saveNormalFrame(target)
    }
}

@main
struct AgentTaskObserverEntry {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--check-bindings" {
            exit(DataCollector.checkBindings() ? 0 : 1)
        }
        if arguments.dropFirst().first == "--check-pi-fallback" {
            exit(DataCollector.checkPiClients() ? 0 : 1)
        }
        if arguments.dropFirst().first == "--approval-health" {
            guard arguments.count == 3, let pid = pid_t(arguments[2]), pid > 1,
                  PermissionBridge.live.checkPanel(pid: pid) else { exit(1) }
            return
        }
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

            // Window resize hit-testing, geometry clamping, presets and floating-level rules
            let box = NSSize(width: 400, height: 480)
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 3, y: 200), bounds: box) == .left)
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 396, y: 200), bounds: box) == .right)
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 200, y: 4), bounds: box) == .bottom)
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 200, y: 476), bounds: box) == .top)
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 2, y: 478), bounds: box) == [.left, .top])
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 398, y: 2), bounds: box) == [.right, .bottom])
            precondition(WindowGeometry.hitTestResizeEdge(point: NSPoint(x: 200, y: 240), bounds: box).isEmpty)

            let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
            let start = NSRect(x: 500, y: 200, width: 400, height: 480)
            let shrunkLeft = WindowGeometry.resizedFrame(from: start, edge: .left, deltaX: 250, deltaY: 0, visibleScreen: screen)
            precondition(shrunkLeft.width == ObserverLayout.minSize.width && shrunkLeft.maxX == start.maxX, "Left resize must honor minSize and anchor right edge")
            let clampedRight = WindowGeometry.resizedFrame(from: start, edge: [.right, .top], deltaX: 900, deltaY: 900, visibleScreen: screen)
            precondition(clampedRight.maxX == screen.maxX && clampedRight.maxY == screen.maxY && clampedRight.minX == start.minX && clampedRight.minY == start.minY, "Corner resize must clamp to screen bounds")

            let topBannerOneRow = WindowGeometry.presetFrame(for: .topBanner, on: screen, taskCount: 4, hasPendingApprovals: false)
            let topBannerTwoRow = WindowGeometry.presetFrame(for: .topBanner, on: screen, taskCount: 6, hasPendingApprovals: false)
            let topBannerExpanded = WindowGeometry.presetFrame(for: .topBanner, on: screen, taskCount: 6, hasPendingApprovals: true)
            let topBannerSingleRow = WindowGeometry.presetFrame(for: .topBanner, on: screen, taskCount: 9, bannerLayout: .singleRow, hasPendingApprovals: false)
            let topBannerFixedSix = WindowGeometry.presetFrame(for: .topBanner, on: screen, taskCount: 6, bannerLayout: .columns(6), hasPendingApprovals: false)
            precondition(topBannerOneRow.width == screen.width - ObserverLayout.bannerMargin * 2 && topBannerOneRow.height == ObserverLayout.bannerSingleRowHeight && topBannerOneRow.maxY == screen.maxY - ObserverLayout.bannerMargin)
            precondition(topBannerTwoRow.height == ObserverLayout.bannerTwoRowHeight && topBannerTwoRow.maxY == topBannerOneRow.maxY)
            precondition(topBannerExpanded.height == ObserverLayout.bannerTwoRowHeight + ObserverLayout.bannerApprovalExtraHeight && topBannerExpanded.maxY == topBannerTwoRow.maxY && topBannerExpanded.minY < topBannerTwoRow.minY, "Top banner must expand downward with top edge anchored")
            precondition(topBannerSingleRow.height == ObserverLayout.bannerSingleRowHeight, "Single-row banner layout must stay one row tall")
            precondition(topBannerFixedSix.height == ObserverLayout.bannerSingleRowHeight, "Fixed 6-column layout with 6 tasks must fit in one row")
            let bottomBannerTwoRow = WindowGeometry.presetFrame(for: .bottomBanner, on: screen, taskCount: 5, hasPendingApprovals: false)
            let bottomBannerExpanded = WindowGeometry.presetFrame(for: .bottomBanner, on: screen, taskCount: 5, hasPendingApprovals: true)
            precondition(bottomBannerTwoRow.width == screen.width - ObserverLayout.bannerMargin * 2 && bottomBannerTwoRow.height == ObserverLayout.bannerTwoRowHeight && bottomBannerTwoRow.minY == screen.minY + ObserverLayout.bannerMargin)
            precondition(bottomBannerExpanded.height == ObserverLayout.bannerTwoRowHeight + ObserverLayout.bannerApprovalExtraHeight && bottomBannerExpanded.minY == bottomBannerTwoRow.minY && bottomBannerExpanded.maxY > bottomBannerTwoRow.maxY, "Bottom banner must expand upward with bottom edge anchored")

            // Moving a banner away from the screen edge must be preserved across approval expand/collapse
            let movedTopBanner = NSRect(x: 8, y: 650, width: topBannerOneRow.width, height: ObserverLayout.bannerSingleRowHeight)
            let movedTopExpanded = WindowGeometry.anchoredBannerFrame(for: .topBanner, preserving: movedTopBanner, on: screen, taskCount: 4, hasPendingApprovals: true)
            precondition(movedTopExpanded.maxY == movedTopBanner.maxY && movedTopExpanded.height == ObserverLayout.bannerSingleRowHeight + ObserverLayout.bannerApprovalExtraHeight, "Moved top banner must expand downward from user's top edge instead of snapping back to screen top")
            let movedTopCollapsed = WindowGeometry.anchoredBannerFrame(for: .topBanner, preserving: movedTopExpanded, on: screen, taskCount: 4, hasPendingApprovals: false)
            precondition(movedTopCollapsed.origin == movedTopBanner.origin && movedTopCollapsed.size == movedTopBanner.size, "Moved top banner must collapse back to user's exact moved position")
            let movedBottomBanner = NSRect(x: 8, y: 120, width: bottomBannerTwoRow.width, height: ObserverLayout.bannerSingleRowHeight)
            let movedBottomExpanded = WindowGeometry.anchoredBannerFrame(for: .bottomBanner, preserving: movedBottomBanner, on: screen, taskCount: 4, hasPendingApprovals: true)
            precondition(movedBottomExpanded.minY == movedBottomBanner.minY && movedBottomExpanded.height == ObserverLayout.bannerSingleRowHeight + ObserverLayout.bannerApprovalExtraHeight, "Moved bottom banner must expand upward from user's bottom edge")
            let movedBottomCollapsed = WindowGeometry.anchoredBannerFrame(for: .bottomBanner, preserving: movedBottomExpanded, on: screen, taskCount: 4, hasPendingApprovals: false)
            precondition(movedBottomCollapsed.origin == movedBottomBanner.origin && movedBottomCollapsed.size == movedBottomBanner.size, "Moved bottom banner must collapse back to user's exact moved position")

            precondition(BannerLayoutMode(rawValue: "auto") == .auto)
            precondition(BannerLayoutMode(rawValue: "singleRow") == .singleRow)
            precondition(BannerLayoutMode(rawValue: "cols:6") == .columns(6))
            precondition(BannerLayoutMode(rawValue: "cols:99") == nil)

            precondition(WindowGeometry.windowLevel(isDocked: false, isMaximized: false, style: .standard) == .floating)
            precondition(WindowGeometry.windowLevel(isDocked: false, isMaximized: false, style: .topBanner) == .floating)
            precondition(WindowGeometry.windowLevel(isDocked: false, isMaximized: false, style: .bottomBanner) == .floating)
            precondition(WindowGeometry.windowLevel(isDocked: false, isMaximized: false, style: .custom) == .normal)
            precondition(WindowGeometry.windowLevel(isDocked: false, isMaximized: true, style: .topBanner) == .normal)
            precondition(WindowGeometry.windowLevel(isDocked: true, isMaximized: false, style: .custom) == .floating)
            precondition(WindowGeometry.autoColumns(for: 400, isMaximized: false, maxColumns: 3) == 1)
            precondition(WindowGeometry.autoColumns(for: 1424, isMaximized: false, isBanner: false, maxColumns: 3) == 4)
            precondition(WindowGeometry.autoColumns(for: 1424, isMaximized: false, isBanner: true, maxColumns: 3) == 4)
            precondition(WindowGeometry.autoColumns(for: 2040, isMaximized: false, isBanner: true, maxColumns: 3) == 6)
            precondition(WindowGeometry.autoColumns(for: 1424, isMaximized: false, isBanner: true, bannerLayout: .columns(6), maxColumns: 3) == 6)
            precondition(WindowGeometry.autoColumns(for: 1424, isMaximized: true, maxColumns: 3) == 3)

            // Programmatic frame changes during a click must never be misclassified as user edge resize or drag
            precondition(WindowGeometry.pointerReleaseOutcome(from: start, to: topBannerTwoRow, isEdgeResize: false) == .none, "Programmatic preset resize must not trigger resizeFinished")
            precondition(WindowGeometry.pointerReleaseOutcome(from: start, to: shrunkLeft, isEdgeResize: true) == .resizeFinished, "Edge resize with changed size must trigger resizeFinished")
            precondition(WindowGeometry.pointerReleaseOutcome(from: start, to: start, isEdgeResize: true) == .none, "Unchanged edge resize must not trigger resizeFinished")
            let moved = start.offsetBy(dx: 40, dy: -20)
            precondition(WindowGeometry.pointerReleaseOutcome(from: start, to: moved, isEdgeResize: false) == .dragFinished, "Moved window without size change must trigger dragFinished")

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

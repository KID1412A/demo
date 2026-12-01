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

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            startFrame = frame
        }
        if event.type == .leftMouseUp, isDockedProvider?() == true {
            startFrame = nil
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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = ObserverModel()
    private var panel: ResizableFloatingPanel!
    private var frameBeforeMaximize: NSRect?
    private var savedNormalRect: NSRect?
    private var lastDockedAt: Date = .distantPast

    private let frameKey = "AgentTaskObserver.normalFrame"
    private let dockKey  = "AgentTaskObserver.dockEdge"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        panel = ResizableFloatingPanel()
        panel.onDragFinished = { [weak self] in self?.handleDragFinished() }
        panel.onResizeFinished = { [weak self] in self?.handleResizeFinished() }
        panel.isDockedProvider = { [weak self] in self?.model.isDocked ?? false }
        panel.onDockedClick = { [weak self] in self?.expandFromEdge() }

        let root = ObserverRootView(
            model: model,
            onMinimize: { [weak self] in self?.dockToNearestEdge() },
            onToggleMaximize: { [weak self] in self?.toggleMaximize() },
            onExpand: { [weak self] in self?.expandFromEdge() },
            onClose: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        restoreFrame()
        model.start()
        panel.orderFrontRegardless()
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

    private func dock(to edge: DockEdge, on screen: NSRect? = nil) {
        guard edge != .none else { return }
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

        model.dockEdge = .none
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
        if CommandLine.arguments.contains("--self-test") {
            let snap = DataCollector.collect()
            precondition(snap.quotas.count == 3, "Expected 3 platform quotas")
            let qSummary = snap.quotas.map { "\($0.channel.rawValue)=\($0.statusText)" }.joined(separator: ", ")
            print("SELF-TEST OK | quotas=[\(qSummary)] | tasks=\(snap.tasks.count)")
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

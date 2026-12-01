import AppKit
import ServiceManagement

private let lifetime: TimeInterval = 0.55

private func trailLifetime(for ghostCount: Int) -> TimeInterval {
    lifetime * (1 + Double(max(0, ghostCount - 5)) / 32)
}

private func clampedGhostCount(_ count: Int) -> Int {
    min(32, max(3, count))
}

private func clampedBrightness(_ brightness: Int) -> Int {
    min(1000, max(50, brightness))
}

private func launchAtLoginSelected(_ status: SMAppService.Status) -> Bool {
    status == .enabled || status == .requiresApproval
}

private struct TrailSample {
    let point: NSPoint
    let time: TimeInterval
    let cursor: NSCursor
}

private func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
    hypot(a.x - b.x, a.y - b.y)
}

private func pathLength(_ points: [NSPoint]) -> CGFloat {
    guard points.count > 1 else { return 0 }
    return zip(points.dropFirst(), points).reduce(0) { $0 + distance($1.0, $1.1) }
}

// Find a point a given distance back along the path and its older sample index.
private func pointBehind(_ wanted: CGFloat, in points: [NSPoint]) -> (NSPoint, Int)? {
    guard points.count > 1 else { return nil }
    var remaining = wanted
    for index in stride(from: points.count - 1, through: 1, by: -1) {
        let newer = points[index]
        let older = points[index - 1]
        let segment = distance(newer, older)
        if segment == 0 { continue }
        if remaining <= segment {
            let fraction = remaining / segment
            let point = NSPoint(x: newer.x + (older.x - newer.x) * fraction,
                                y: newer.y + (older.y - newer.y) * fraction)
            return (point, index - 1)
        }
        remaining -= segment
    }
    return nil
}

private func opacity(layer: Int, age: TimeInterval, brightness: Int = 100, ghostCount: Int = 5) -> CGFloat {
    let fade = max(0, 1 - age / trailLifetime(for: ghostCount))
    let preservedLayers = min(layer, 4)
    let extraLayers = max(0, layer - 4)
    let extraLayerSpan = max(1, ghostCount - 5)
    let tailFade = pow(0.08, CGFloat(extraLayers) / CGFloat(extraLayerSpan))
    return min(1, 0.34 * pow(0.84, CGFloat(preservedLayers)) * tailFade
        * CGFloat(fade) * CGFloat(brightness) / 100)
}

private final class TrailView: NSView {
    var samples: [TrailSample] = []
    var drawingTime: TimeInterval = 0
    var screenOrigin: NSPoint = .zero
    var ghostCount = 5
    var brightness = 100
    var customColor: NSColor?

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let newest = samples.last else { return }
        let imageSize = newest.cursor.image.size
        let gap = max(imageSize.width, imageSize.height) + 12
        let spacing = max(14, max(imageSize.width, imageSize.height) * 0.7)

        let points = samples.map { $0.point }
        let firstGhostDistance = gap
        let lastGhostDistance = max(firstGhostDistance, pathLength(points) - spacing)
        for layer in (0..<ghostCount).reversed() {
            let fraction = ghostCount > 1 ? CGFloat(layer) / CGFloat(ghostCount - 1) : 0
            let pathDistance = firstGhostDistance + (lastGhostDistance - firstGhostDistance) * fraction
            guard let (globalPoint, index) = pointBehind(pathDistance, in: points) else { continue }
            let sample = samples[index]
            let alpha = opacity(layer: layer, age: drawingTime - sample.time,
                                brightness: brightness, ghostCount: ghostCount)
            if alpha <= 0.01 { continue }

            let image = sample.cursor.image
            let hotspot = sample.cursor.hotSpot // Apple defines this from the image's top-left.
            let rect = NSRect(x: globalPoint.x - hotspot.x - screenOrigin.x,
                              y: globalPoint.y - (image.size.height - hotspot.y) - screenOrigin.y,
                              width: image.size.width,
                              height: image.size.height)
            if let customColor, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                customColor.withAlphaComponent(alpha).setFill()
                rect.fill(using: .sourceIn)
                context.endTransparencyLayer()
                context.restoreGState()
            } else {
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            }
        }
    }
}

private final class GhostApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var toggleItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var loginApprovalItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var countSlider: NSSlider!
    private var countField: NSTextField!
    private var brightnessSlider: NSSlider!
    private var brightnessField: NSTextField!
    private var colorWell: NSColorWell!
    private var monitor: Any?
    private var timer: Timer?
    private var overlays: [(NSPanel, TrailView)] = []
    private var samples: [TrailSample] = []
    private var hadVisibleSamples = false
    private var ghostCount = clampedGhostCount(UserDefaults.standard.object(forKey: "ghostCount") == nil
        ? 5 : UserDefaults.standard.integer(forKey: "ghostCount"))
    private var brightness = clampedBrightness(UserDefaults.standard.object(forKey: "ghostBrightness") == nil
        ? 100 : UserDefaults.standard.integer(forKey: "ghostBrightness"))
    private var customColor: NSColor? = {
        guard let data = UserDefaults.standard.data(forKey: "ghostColor") else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data)
    }()
    private var enabled = UserDefaults.standard.object(forKey: "ghostEnabled") == nil
        ? true : UserDefaults.standard.bool(forKey: "ghostEnabled")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        makeMenu()
        rebuildOverlays()
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildOverlays),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged,
                                           .rightMouseDragged, .otherMouseDragged]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            DispatchQueue.main.async { self?.recordPointer() }
        }
        let refresh = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(refresh, forMode: .common)
        timer = refresh
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
    }

    private func makeMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.motionlines",
                                            accessibilityDescription: "鼠标拖尾")
            ?? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "鼠标拖尾")
        let menu = NSMenu()
        menu.delegate = self
        toggleItem = NSMenuItem(title: "关闭拖尾", action: #selector(toggleGhosts), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        let settingsItem = NSMenuItem(title: "拖尾设置…", action: #selector(showSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        loginItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        loginApprovalItem = NSMenuItem(title: "需在系统登录项中允许…",
                                       action: #selector(openLoginSettings), keyEquivalent: "")
        loginApprovalItem.target = self
        menu.addItem(loginApprovalItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        toggleItem.title = enabled ? "关闭拖尾" : "开启拖尾"
        let loginStatus = SMAppService.mainApp.status
        loginItem.state = launchAtLoginSelected(loginStatus) ? .on : .off
        loginApprovalItem.isHidden = loginStatus != .requiresApproval
    }

    @objc private func toggleGhosts() {
        enabled.toggle()
        UserDefaults.standard.set(enabled, forKey: "ghostEnabled")
        if !enabled { samples.removeAll() }
        refresh()
    }

    @objc private func showSettings() {
        if settingsWindow == nil { makeSettingsWindow() }
        syncSettingsControls()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func makeSettingsWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 260),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "拖尾设置"
        window.isReleasedWhenClosed = false
        window.center()

        countSlider = NSSlider(value: Double(ghostCount), minValue: 3, maxValue: 32,
                               target: self, action: #selector(countSliderChanged(_:)))
        countSlider.isContinuous = true
        countSlider.numberOfTickMarks = 5
        countSlider.allowsTickMarkValuesOnly = false
        countField = NSTextField(string: "")
        countField.alignment = .right
        countField.target = self
        countField.action = #selector(countFieldChanged(_:))
        countField.widthAnchor.constraint(equalToConstant: 60).isActive = true

        brightnessSlider = NSSlider(value: Double(brightness), minValue: 50, maxValue: 1000,
                                    target: self, action: #selector(brightnessSliderChanged(_:)))
        brightnessSlider.isContinuous = true
        brightnessSlider.numberOfTickMarks = 5
        brightnessSlider.allowsTickMarkValuesOnly = false
        brightnessField = NSTextField(string: "")
        brightnessField.alignment = .right
        brightnessField.target = self
        brightnessField.action = #selector(brightnessFieldChanged(_:))
        brightnessField.widthAnchor.constraint(equalToConstant: 60).isActive = true

        colorWell = NSColorWell()
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        colorWell.widthAnchor.constraint(equalToConstant: 70).isActive = true
        let resetButton = NSButton(title: "恢复默认", target: self, action: #selector(resetColor))

        let stack = NSStackView(views: [
            settingRow("拖尾个数", slider: countSlider, field: countField, suffix: "个"),
            settingRow("拖尾亮度", slider: brightnessSlider, field: brightnessField, suffix: "%"),
            settingRow("拖尾颜色", view: NSStackView(views: [colorWell, resetButton]))
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor)
        ])
        settingsWindow = window
    }

    private func settingRow(_ title: String, slider: NSSlider, field: NSTextField, suffix: String) -> NSView {
        let suffixLabel = NSTextField(labelWithString: suffix)
        let row = NSStackView(views: [NSTextField(labelWithString: title), slider, field, suffixLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setCustomSpacing(16, after: slider)
        row.widthAnchor.constraint(equalToConstant: 512).isActive = true
        let titleLabel = row.arrangedSubviews[0]
        titleLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        slider.widthAnchor.constraint(equalToConstant: 300).isActive = true
        return row
    }

    private func settingRow(_ title: String, view: NSView) -> NSView {
        let row = NSStackView(views: [NSTextField(labelWithString: title), view])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.widthAnchor.constraint(equalToConstant: 512).isActive = true
        let titleLabel = row.arrangedSubviews[0]
        titleLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        return row
    }

    private func syncSettingsControls() {
        countSlider?.doubleValue = Double(ghostCount)
        countField?.stringValue = "\(ghostCount)"
        brightnessSlider?.doubleValue = Double(brightness)
        brightnessField?.stringValue = "\(brightness)"
        colorWell?.color = customColor ?? .white
    }

    @objc private func countSliderChanged(_ sender: NSSlider) {
        applyGhostCount(Int(sender.doubleValue.rounded()))
    }

    @objc private func countFieldChanged(_ sender: NSTextField) {
        applyGhostCount(sender.integerValue)
    }

    private func applyGhostCount(_ count: Int) {
        ghostCount = clampedGhostCount(count)
        UserDefaults.standard.set(ghostCount, forKey: "ghostCount")
        syncSettingsControls()
        refresh()
    }

    @objc private func brightnessSliderChanged(_ sender: NSSlider) {
        applyBrightness(Int(sender.doubleValue.rounded()))
    }

    @objc private func brightnessFieldChanged(_ sender: NSTextField) {
        applyBrightness(sender.integerValue)
    }

    private func applyBrightness(_ value: Int) {
        brightness = clampedBrightness(value)
        UserDefaults.standard.set(brightness, forKey: "ghostBrightness")
        syncSettingsControls()
        refresh()
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        customColor = sender.color
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: sender.color, requiringSecureCoding: true) {
            UserDefaults.standard.set(data, forKey: "ghostColor")
        }
        refresh()
    }

    @objc private func resetColor() {
        customColor = nil
        UserDefaults.standard.removeObject(forKey: "ghostColor")
        refresh()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if launchAtLoginSelected(service.status) {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法修改登录时启动"
            alert.informativeText = "\(error.localizedDescription)\n如系统要求批准，请打开“系统设置 → 通用 → 登录项与扩展”并允许此 App。"
            alert.runModal()
        }
    }

    @objc private func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func rebuildOverlays() {
        for (panel, _) in overlays { panel.close() }
        overlays.removeAll()
        for screen in NSScreen.screens {
            let panel = NSPanel(contentRect: screen.frame,
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = TrailView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.screenOrigin = screen.frame.origin
            panel.contentView = view
            panel.orderFrontRegardless()
            overlays.append((panel, view))
        }
        refresh()
    }

    private func recordPointer() {
        guard enabled else { return }
        let point = NSEvent.mouseLocation
        if let last = samples.last {
            let moved = distance(point, last.point)
            if moved < 3 { return }
            if moved > 350 { samples.removeAll() } // Break an implausible jump instead of drawing across screens.
        }
        let cursor = NSCursor.currentSystem ?? .arrow
        samples.append(TrailSample(point: point, time: ProcessInfo.processInfo.systemUptime,
                                   cursor: cursor))
        if samples.count > 120 { samples.removeFirst(samples.count - 120) }
        refresh()
    }

    private func refresh() {
        let now = ProcessInfo.processInfo.systemUptime
        samples.removeAll { now - $0.time > trailLifetime(for: ghostCount) }
        let visible = !samples.isEmpty
        if !visible && !hadVisibleSamples { return }
        hadVisibleSamples = visible
        for (_, view) in overlays {
            view.samples = samples
            view.drawingTime = now
            view.ghostCount = ghostCount
            view.brightness = brightness
            view.customColor = customColor
            view.needsDisplay = true
        }
    }
}

private func selfTest() {
    let path = [NSPoint(x: 0, y: 0), NSPoint(x: 20, y: 0), NSPoint(x: 20, y: 20)]
    let hit = pointBehind(30, in: path)
    precondition(hit != nil && distance(hit!.0, NSPoint(x: 10, y: 0)) < 0.001)
    precondition(hit!.1 == 0)
    precondition(pointBehind(50, in: path) == nil)
    precondition(opacity(layer: 0, age: 0) > opacity(layer: 1, age: 0))
    precondition(opacity(layer: 0, age: lifetime) == 0)
    precondition(clampedGhostCount(2) == 3 && clampedGhostCount(33) == 32)
    precondition(opacity(layer: 31, age: 0, ghostCount: 32) > 0.01)
    precondition(clampedBrightness(10) == 50 && clampedBrightness(1250) == 1000)
    precondition(opacity(layer: 0, age: 0, brightness: 1000) == 1)
    precondition(launchAtLoginSelected(.enabled) && launchAtLoginSelected(.requiresApproval))
    precondition(!launchAtLoginSelected(.notRegistered) && !launchAtLoginSelected(.notFound))
    let colorData = try! NSKeyedArchiver.archivedData(withRootObject: NSColor.red, requiringSecureCoding: true)
    precondition((try! NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: colorData)) != nil)
    print("CursorGhostTrail self-test passed")
}

if CommandLine.arguments.contains("--self-test") {
    selfTest()
} else {
    let app = NSApplication.shared
    let delegate = GhostApp()
    app.delegate = delegate
    app.run()
}

import AppKit
import Darwin
import SwiftUI

// MARK: - System Metrics Sampler

struct SystemSnapshot {
    let cpuPercent: Double
    let memUsedGB: Double
    let memTotalGB: Double
    let diskUsedGB: Double
    let diskTotalGB: Double

    var memRatio: Double { memTotalGB > 0 ? min(max(memUsedGB / memTotalGB, 0), 1) : 0 }
    var diskRatio: Double { diskTotalGB > 0 ? min(max(diskUsedGB / diskTotalGB, 0), 1) : 0 }
    var cpuRatio: Double { min(max(cpuPercent / 100.0, 0), 1) }
}

final class SystemMetricsSampler {
    private var prevCPU: host_cpu_load_info?

    init() {
        prevCPU = readCPUTicks()
    }

    func sample() -> SystemSnapshot {
        let cpu = sampleCPU()
        let (memUsed, memTotal) = sampleMemoryGB()
        let (diskUsed, diskTotal) = sampleDiskGB()
        return SystemSnapshot(
            cpuPercent: cpu,
            memUsedGB: memUsed,
            memTotalGB: memTotal,
            diskUsedGB: diskUsed,
            diskTotalGB: diskTotal
        )
    }

    private func readCPUTicks() -> host_cpu_load_info? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? info : nil
    }

    private func sampleCPU() -> Double {
        guard let cur = readCPUTicks() else { return 0 }
        defer { prevCPU = cur }
        guard let prev = prevCPU else { return 0 }

        let user = Double(cur.cpu_ticks.0 &- prev.cpu_ticks.0)
        let sys  = Double(cur.cpu_ticks.1 &- prev.cpu_ticks.1)
        let idle = Double(cur.cpu_ticks.2 &- prev.cpu_ticks.2)
        let nice = Double(cur.cpu_ticks.3 &- prev.cpu_ticks.3)
        let total = user + sys + idle + nice
        guard total > 0 else { return 0 }
        return min(max(((user + sys + nice) / total) * 100.0, 0), 100)
    }

    private func sampleMemoryGB() -> (Double, Double) {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let gb = 1_073_741_824.0 // 1024^3

        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, totalBytes / gb) }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        // Matches macOS Activity Monitor: App Memory (internal - purgeable) + Wired + Compressed
        let appPages = vm.internal_page_count >= vm.purgeable_count
            ? (vm.internal_page_count - vm.purgeable_count)
            : 0
        let usedPages = UInt64(appPages) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
        let usedBytes = Double(usedPages) * Double(pageSize)
        return (min(usedBytes, totalBytes) / gb, totalBytes / gb)
    }

    private func sampleDiskGB() -> (Double, Double) {
        let rootURL = URL(fileURLWithPath: "/")
        let gb = 1_000_000_000.0 // macOS Finder / Storage uses decimal GB
        guard let values = try? rootURL.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return (0, 0)
        }
        let total = Double(values.volumeTotalCapacity ?? 0)
        let avail: Double
        if let important = values.volumeAvailableCapacityForImportantUsage {
            avail = Double(important)
        } else {
            avail = Double(values.volumeAvailableCapacity ?? 0)
        }
        let used = max(total - avail, 0)
        return (used / gb, total / gb)
    }
}

// MARK: - Observable ViewModel

enum DockEdge: String {
    case none, left, right
}

@MainActor
final class MonitorModel: ObservableObject {
    @Published var snapshot = SystemSnapshot(cpuPercent: 0, memUsedGB: 0, memTotalGB: 0, diskUsedGB: 0, diskTotalGB: 0)
    @Published var dockEdge: DockEdge = .none

    private let sampler = SystemMetricsSampler()
    private var timer: Timer?

    var isDocked: Bool { dockEdge != .none }

    func start() {
        // Quick initial warm-up so CPU% is accurate immediately
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refresh()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        snapshot = sampler.sample()
    }
}

// MARK: - Chassis UI

struct ChassisView: View {
    @ObservedObject var model: MonitorModel
    let onPowerButtonTap: () -> Void
    let onExpandTap: () -> Void
    let onQuit: () -> Void

    var body: some View {
        ZStack {
            if model.isDocked {
                dockedStrip
            } else {
                fullChassis
            }
        }
        .frame(width: ChassisLayout.width, height: ChassisLayout.height)
        .contextMenu {
            if model.isDocked {
                Button("展开面板", action: onExpandTap)
            } else {
                Button("贴边收起", action: onPowerButtonTap)
            }
            Divider()
            Button("退出 ResourceObserver", action: onQuit)
        }
    }

    // Mid-tower PC case with top I/O panel, brushed metal bezel, tempered-glass 3-bay interior, and feet
    private var fullChassis: some View {
        VStack(spacing: 0) {
            // Top chamfered cap (top dust filter strip)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.30, green: 0.32, blue: 0.36), Color(red: 0.18, green: 0.19, blue: 0.22)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(height: 5)
                .padding(.horizontal, 12)
                .overlay(
                    HStack(spacing: 3) {
                        ForEach(0..<10, id: \.self) { _ in
                            Capsule()
                                .fill(Color.black.opacity(0.55))
                                .frame(width: 7, height: 1.5)
                        }
                    }
                )

            // Main aluminum chassis shell
            VStack(spacing: 0) {
                topIOPanel

                // Tempered-glass side window housing 3 hardware bays
                ZStack {
                    // Dark interior cavity
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.06, green: 0.07, blue: 0.09), Color(red: 0.09, green: 0.10, blue: 0.13)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                    // Subtle diagonal glass reflection sheen
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .white.opacity(0.045), location: 0.35),
                            .init(color: .white.opacity(0.015), location: 0.45),
                            .init(color: .clear, location: 0.65)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .allowsHitTesting(false)

                    // 3 stacked hardware bays separated by solid metal shelves
                    VStack(spacing: 0) {
                        bayRow(
                            icon: "cpu",
                            accent: Color(red: 0.24, green: 0.82, blue: 0.98),
                            label: "CPU",
                            valueText: String(format: "%.0f%%", model.snapshot.cpuPercent),
                            ratio: model.snapshot.cpuRatio
                        )
                        metalShelf
                        bayRow(
                            icon: "memorychip",
                            accent: Color(red: 0.66, green: 0.54, blue: 1.0),
                            label: "MEM",
                            valueText: String(format: "%.1f/%.0fG", model.snapshot.memUsedGB, model.snapshot.memTotalGB),
                            ratio: model.snapshot.memRatio
                        )
                        metalShelf
                        bayRow(
                            icon: "internaldrive",
                            accent: Color(red: 1.0, green: 0.70, blue: 0.24),
                            label: "DISK",
                            valueText: String(format: "%.0f/%.0fG", model.snapshot.diskUsedGB, model.snapshot.diskTotalGB),
                            ratio: model.snapshot.diskRatio
                        )
                    }

                    // Inner glass bezel & 4 corner thumbscrews
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        .allowsHitTesting(false)

                    cornerScrews
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.24, green: 0.26, blue: 0.30),
                                Color(red: 0.15, green: 0.16, blue: 0.19),
                                Color(red: 0.19, green: 0.20, blue: 0.24)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.white.opacity(0.08), Color.black.opacity(0.5)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.2
                    )
            )
            .shadow(color: .black.opacity(0.55), radius: 9, x: 0, y: 5)

            // Bottom trapezoid rubber/aluminum case feet
            HStack {
                caseFoot
                Spacer()
                caseFoot
            }
            .padding(.horizontal, 18)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
    }

    // Front/Top I/O panel: USB ports, status LEDs, power button (collapse trigger)
    private var topIOPanel: some View {
        HStack(spacing: 6) {
            // Two mini USB-A ports + power/HDD activity LEDs
            HStack(spacing: 4) {
                usbPort
                usbPort
                VStack(spacing: 3) {
                    Circle()
                        .fill(Color(red: 0.20, green: 0.92, blue: 0.55))
                        .frame(width: 4, height: 4)
                        .shadow(color: .green.opacity(0.9), radius: 2.5)
                    Circle()
                        .fill(Color.orange.opacity(0.85))
                        .frame(width: 3.5, height: 3.5)
                }
                .padding(.leading, 2)
            }

            Spacer()

            // Tactile metallic power button -> quits ResourceObserver
            Button(action: onQuit) {
                ZStack {
                    // Recessed metallic ring
                    Circle()
                        .fill(Color.black.opacity(0.6))
                        .frame(width: 24, height: 24)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(red: 0.28, green: 0.31, blue: 0.36),
                                    Color(red: 0.12, green: 0.13, blue: 0.16)
                                ],
                                center: .topLeading,
                                startRadius: 1,
                                endRadius: 13
                            )
                        )
                        .frame(width: 21, height: 21)
                        .overlay(
                            Circle()
                                .strokeBorder(Color(red: 0.30, green: 0.85, blue: 1.0).opacity(0.75), lineWidth: 1.1)
                        )
                        .shadow(color: Color.cyan.opacity(0.45), radius: 3)
                    Image(systemName: "power")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Color(red: 0.42, green: 0.92, blue: 1.0))
                }
            }
            .buttonStyle(.plain)
            .help("主机电源键：点击退出 ResourceObserver")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    private var usbPort: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.black.opacity(0.8))
                .frame(width: 11, height: 5.5)
                .overlay(
                    RoundedRectangle(cornerRadius: 1.5)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
                )
            Rectangle()
                .fill(Color(red: 0.16, green: 0.55, blue: 0.95).opacity(0.85))
                .frame(width: 8, height: 1.5)
                .offset(y: -1)
        }
    }

    private var cornerScrews: some View {
        VStack {
            HStack {
                screwDot
                Spacer()
                screwDot
            }
            Spacer()
            HStack {
                screwDot
                Spacer()
                screwDot
            }
        }
        .padding(4)
        .allowsHitTesting(false)
    }

    private var screwDot: some View {
        Circle()
            .fill(Color(red: 0.35, green: 0.38, blue: 0.43))
            .frame(width: 4, height: 4)
            .overlay(Circle().strokeBorder(Color.black.opacity(0.7), lineWidth: 0.6))
    }

    // Thick interior metallic bay shelf with vent slots
    private var metalShelf: some View {
        ZStack {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(0.26))
                    .frame(height: 1)
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.22, green: 0.24, blue: 0.28),
                                Color(red: 0.30, green: 0.33, blue: 0.38),
                                Color(red: 0.20, green: 0.22, blue: 0.26)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: 4)
                Rectangle()
                    .fill(Color.black.opacity(0.85))
                    .frame(height: 1.5)
            }
            HStack(spacing: 6) {
                ForEach(0..<8, id: \.self) { _ in
                    Capsule()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: 10, height: 1.4)
                }
            }
        }
    }

    private func bayRow(icon: String, accent: Color, label: String, valueText: String, ratio: Double) -> some View {
        HStack(spacing: 8) {
            // Hardware bay icon module
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(0.20), accent.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 28, height: 28)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(accent.opacity(0.45), lineWidth: 0.8)
                    )
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(accent)
                    .shadow(color: accent.opacity(0.5), radius: 2)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(label)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.52))
                    Spacer(minLength: 2)
                    Text(valueText)
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.95))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                }

                // Segmented LED meter bar
                segmentedBar(ratio: ratio, accent: accent)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxHeight: .infinity)
    }

    private static let levelGreen  = Color(red: 0.22, green: 0.85, blue: 0.48)
    private static let levelYellow = Color(red: 0.98, green: 0.78, blue: 0.20)
    private static let levelRed    = Color(red: 1.0,  green: 0.34, blue: 0.28)

    private func levelColor(for ratio: Double) -> Color {
        let activeCount = Int(round(ratio * 12.0))
        if activeCount <= 4 { return Self.levelGreen }
        if activeCount <= 8 { return Self.levelYellow }
        return Self.levelRed
    }

    private func segmentedBar(ratio: Double, accent: Color) -> some View {
        let segments = 12
        let activeCount = Int(round(ratio * Double(segments)))
        return HStack(spacing: 2) {
            ForEach(0..<segments, id: \.self) { idx in
                let isLit = idx < activeCount
                let segColor: Color = {
                    if idx < 4 { return Self.levelGreen }
                    if idx < 8 { return Self.levelYellow }
                    return Self.levelRed
                }()
                RoundedRectangle(cornerRadius: 1)
                    .fill(isLit ? segColor : Color.white.opacity(0.09))
                    .frame(height: 5)
                    .shadow(color: isLit ? segColor.opacity(0.55) : .clear, radius: 1.5)
            }
        }
    }

    private var caseFoot: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(red: 0.34, green: 0.36, blue: 0.40))
                .frame(width: 28, height: 2)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.16, green: 0.17, blue: 0.20), Color(red: 0.07, green: 0.08, blue: 0.10)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 32, height: 6)
                .overlay(
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                )
        }
    }

    // Exposed metallic side bezel strip when docked to left/right edge
    private var dockedStrip: some View {
        HStack(spacing: 0) {
            if model.dockEdge == .left {
                Spacer(minLength: 0)
                dockHandle(chevron: "chevron.right")
            } else {
                dockHandle(chevron: "chevron.left")
                Spacer(minLength: 0)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onExpandTap() }
    }

    private func dockHandle(chevron: String) -> some View {
        let cpuColor  = levelColor(for: model.snapshot.cpuRatio)
        let memColor  = levelColor(for: model.snapshot.memRatio)
        let diskColor = levelColor(for: model.snapshot.diskRatio)

        return VStack(spacing: 10) {
            Image(systemName: chevron)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.88))

            // 3 stacked status LEDs matching CPU / MEM / DISK order (green / yellow / red)
            VStack(spacing: 6) {
                dockStatusSegment(color: cpuColor)
                dockStatusSegment(color: memColor)
                dockStatusSegment(color: diskColor)
            }
        }
        .frame(width: ChassisLayout.peekWidth, height: ChassisLayout.height - 34)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.24, green: 0.26, blue: 0.30), Color(red: 0.13, green: 0.14, blue: 0.17)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.white.opacity(0.26), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 6, x: 0, y: 2)
        .help("点击展开 ResourceObserver（上到下：CPU / 内存 / 磁盘）")
    }

    private func dockStatusSegment(color: Color) -> some View {
        Capsule()
            .fill(color)
            .frame(width: 5, height: 22)
            .shadow(color: color.opacity(0.75), radius: 3)
    }
}

// MARK: - Floating Always-On-Top Panel

enum ChassisLayout {
    static let width: CGFloat = 204
    static let height: CGFloat = 228
    static let peekWidth: CGFloat = 22
    static let snapThreshold: CGFloat = 24
    static let expandMargin: CGFloat = 14
}

@MainActor
final class ChassisPanel: NSPanel {
    var onDragFinished: (() -> Void)?
    private var dragStartOrigin: NSPoint?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: ChassisLayout.width, height: ChassisLayout.height),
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

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            dragStartOrigin = frame.origin
        }
        super.sendEvent(event)
        if event.type == .leftMouseUp, let start = dragStartOrigin {
            dragStartOrigin = nil
            let moved = hypot(frame.origin.x - start.x, frame.origin.y - start.y)
            if moved > 2 {
                onDragFinished?()
            }
        }
    }
}

// MARK: - App Delegate & Docking Controller

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = MonitorModel()
    private var panel: ChassisPanel!

    private let posXKey = "ResourceObserver.posX"
    private let posYKey = "ResourceObserver.posY"
    private let dockKey = "ResourceObserver.dockEdge"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        panel = ChassisPanel()
        panel.onDragFinished = { [weak self] in
            self?.handleDragFinished()
        }

        let rootView = ChassisView(
            model: model,
            onPowerButtonTap: { [weak self] in self?.dockToNearestEdge() },
            onExpandTap: { [weak self] in self?.expandFromEdge() },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: ChassisLayout.width, height: ChassisLayout.height)
        panel.contentView = hosting

        restorePosition()
        model.start()
        panel.orderFrontRegardless()
    }

    private func currentScreenFrame() -> NSRect {
        (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func restorePosition() {
        let screen = currentScreenFrame()
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil, defaults.object(forKey: posYKey) != nil {
            let x = CGFloat(defaults.double(forKey: posXKey))
            let y = CGFloat(defaults.double(forKey: posYKey))
            let clampedY = min(max(y, screen.minY), screen.maxY - ChassisLayout.height)
            let savedDock = DockEdge(rawValue: defaults.string(forKey: dockKey) ?? "none") ?? .none
            if savedDock != .none {
                panel.setFrameOrigin(NSPoint(x: x, y: clampedY))
                dock(to: savedDock, animated: false)
                return
            }
            let clampedX = min(max(x, screen.minX), screen.maxX - ChassisLayout.width)
            panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        } else {
            let origin = NSPoint(
                x: screen.maxX - ChassisLayout.width - 24,
                y: screen.maxY - ChassisLayout.height - 48
            )
            panel.setFrameOrigin(origin)
        }
    }

    private func savePosition() {
        let defaults = UserDefaults.standard
        defaults.set(Double(panel.frame.origin.x), forKey: posXKey)
        defaults.set(Double(panel.frame.origin.y), forKey: posYKey)
        defaults.set(model.dockEdge.rawValue, forKey: dockKey)
    }

    private func handleDragFinished() {
        guard !model.isDocked else { return }
        let screen = currentScreenFrame()
        let f = panel.frame
        if f.minX - screen.minX <= ChassisLayout.snapThreshold {
            dock(to: .left, animated: true)
        } else if screen.maxX - f.maxX <= ChassisLayout.snapThreshold {
            dock(to: .right, animated: true)
        } else {
            savePosition()
        }
    }

    private func dockToNearestEdge() {
        let screen = currentScreenFrame()
        let distLeft = abs(panel.frame.minX - screen.minX)
        let distRight = abs(screen.maxX - panel.frame.maxX)
        dock(to: distLeft <= distRight ? .left : .right, animated: true)
    }

    private func dock(to edge: DockEdge, animated: Bool) {
        guard edge != .none else { return }
        let screen = currentScreenFrame()
        let y = min(max(panel.frame.origin.y, screen.minY), screen.maxY - ChassisLayout.height)
        let targetX: CGFloat = (edge == .left)
            ? screen.minX - (ChassisLayout.width - ChassisLayout.peekWidth)
            : screen.maxX - ChassisLayout.peekWidth

        model.dockEdge = edge
        panel.isMovableByWindowBackground = false
        movePanel(to: NSPoint(x: targetX, y: y), animated: animated)
        savePosition()
    }

    private func expandFromEdge() {
        let screen = currentScreenFrame()
        let y = min(max(panel.frame.origin.y, screen.minY), screen.maxY - ChassisLayout.height)
        let targetX: CGFloat = (model.dockEdge == .left)
            ? screen.minX + ChassisLayout.expandMargin
            : screen.maxX - ChassisLayout.width - ChassisLayout.expandMargin

        model.dockEdge = .none
        panel.isMovableByWindowBackground = true
        movePanel(to: NSPoint(x: targetX, y: y), animated: true)
        savePosition()
    }

    private func movePanel(to origin: NSPoint, animated: Bool) {
        let targetFrame = NSRect(origin: origin, size: panel.frame.size)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }
}

// MARK: - Entry Point

if CommandLine.arguments.contains("--self-test") {
    let sampler = SystemMetricsSampler()
    Thread.sleep(forTimeInterval: 0.25)
    let snap = sampler.sample()
    precondition(snap.cpuPercent >= 0 && snap.cpuPercent <= 100, "Invalid CPU%: \(snap.cpuPercent)")
    precondition(snap.memTotalGB > 0 && snap.memUsedGB > 0 && snap.memUsedGB <= snap.memTotalGB,
                 "Invalid Mem: \(snap.memUsedGB)/\(snap.memTotalGB)")
    precondition(snap.diskTotalGB > 0 && snap.diskUsedGB > 0 && snap.diskUsedGB <= snap.diskTotalGB,
                 "Invalid Disk: \(snap.diskUsedGB)/\(snap.diskTotalGB)")
    print(String(format: "SELF-TEST OK | CPU: %.1f%% | MEM: %.1f / %.0f GB | DISK: %.0f / %.0f GB",
                 snap.cpuPercent, snap.memUsedGB, snap.memTotalGB, snap.diskUsedGB, snap.diskTotalGB))
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}

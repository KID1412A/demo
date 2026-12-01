import SwiftUI

enum AlarmLayout {
    static let width: CGFloat = 292
    static let baseHeight: CGFloat = 358
    static let scrollExtraHeight: CGFloat = 178
    static let addExtraHeight: CGFloat = 264
    static let peekWidth: CGFloat = 24
    static let snapThreshold: CGFloat = 24
    static let expandMargin: CGFloat = 14
}

struct AlarmRootView: View {
    @ObservedObject var store: TimerStore
    let onDockTap: () -> Void
    let onExpandTap: () -> Void
    let onQuit: () -> Void

    @State private var editingTaskId: UUID? = nil
    @State private var draftContent = ""
    @State private var draftValue = "5"
    @State private var draftUnit: IntervalUnit = .minute
    @State private var draftRepeating = false
    @State private var draftDayRule: DayRule = .everyday
    @State private var draftLimitWindow = false
    @State private var draftStartHour = 9
    @State private var draftStartMin = 0
    @State private var draftEndHour = 18
    @State private var draftEndMin = 0
    @State private var draftShell = ""
    @State private var validationHint = ""
    @State private var scrollUnrolled = false

    private var needsScrollBanner: Bool {
        guard let alert = store.activeAlert else { return false }
        return alert.content.count > 22 || alert.content.contains("\n") || !alert.shellCommand.isEmpty
    }

    var body: some View {
        ZStack(alignment: .top) {
            if store.isDocked {
                dockedStrip
            } else {
                VStack(spacing: 0) {
                    alarmClockBody
                    if let alert = store.activeAlert, needsScrollBanner {
                        scrollCanvas(alert: alert)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else if store.isAddingTask {
                        addTaskDrawer
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(width: AlarmLayout.width, alignment: .top)
            }
        }
        .onChange(of: store.activeAlert) { _, newVal in
            if newVal != nil {
                scrollUnrolled = false
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    scrollUnrolled = true
                }
            } else {
                scrollUnrolled = false
            }
        }
        .onChange(of: store.isAddingTask) { _, isOpen in
            if !isOpen {
                editingTaskId = nil
                validationHint = ""
            }
        }
        .contextMenu {
            if store.isDocked {
                Button("展开闹钟", action: onExpandTap)
            } else {
                Button("贴边收起", action: onDockTap)
            }
            Divider()
            Button("退出 TaskTimer", action: onQuit)
        }
    }

    // MARK: - Alarm Clock Exterior (Dome Twin Bells + Top Button + Body + Feet)

    private var alarmClockBody: some View {
        VStack(spacing: 0) {
            // Exterior twin dome bells + center snooze/dock button (strictly outside & behind body)
            HStack(alignment: .bottom, spacing: 0) {
                alarmBellDome(angle: -16)
                Spacer()
                Button(action: onDockTap) {
                    VStack(spacing: 0) {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [Color(red: 0.94, green: 0.78, blue: 0.44), Color(red: 0.58, green: 0.43, blue: 0.18)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 34, height: 7)
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.6))
                        Rectangle()
                            .fill(Color(red: 0.72, green: 0.58, blue: 0.30).opacity(0.85))
                            .frame(width: 6, height: 6)
                    }
                }
                .buttonStyle(.plain)
                .help("闹钟顶钮：点击贴边收起")
                Spacer()
                alarmBellDome(angle: 16)
            }
            .padding(.horizontal, 34)
            .offset(y: 2)
            .zIndex(0)

            // Main rounded metallic clock body (always above exterior hardware)
            VStack(spacing: 8) {
                HStack {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if store.isAddingTask {
                                closeTaskForm()
                            } else {
                                openNewTaskForm()
                            }
                        }
                    }) {
                        HStack(spacing: 3) {
                            Image(systemName: store.isAddingTask ? "xmark.circle.fill" : "plus.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text(store.isAddingTask ? "收起" : "新建")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundColor(Color(red: 0.98, green: 0.78, blue: 0.30))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    HStack(spacing: 7) {
                        Circle()
                            .fill(statusLEDColor)
                            .frame(width: 7, height: 7)
                            .shadow(color: statusLEDColor.opacity(0.9), radius: 3)

                        Button(action: onDockTap) {
                            ZStack {
                                Circle()
                                    .fill(Color(red: 0.98, green: 0.76, blue: 0.22).opacity(0.88))
                                    .frame(width: 15, height: 15)
                                Image(systemName: "minus")
                                    .font(.system(size: 8, weight: .black))
                                    .foregroundColor(.black.opacity(0.75))
                            }
                        }
                        .buttonStyle(.plain)
                        .help("贴边收起到屏幕侧边")

                        Button(action: onQuit) {
                            ZStack {
                                Circle()
                                    .fill(Color(red: 0.98, green: 0.36, blue: 0.32).opacity(0.88))
                                    .frame(width: 15, height: 15)
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .black))
                                    .foregroundColor(.black.opacity(0.75))
                            }
                        }
                        .buttonStyle(.plain)
                        .help("关闭并退出 TaskTimer")
                    }
                }

                if let alert = store.activeAlert {
                    ringingFace(alert: alert)
                } else {
                    countdownFace
                }

                // Always-visible Task List section with header & cancel actions
                taskListSection
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.22, green: 0.24, blue: 0.29),
                                Color(red: 0.11, green: 0.12, blue: 0.15)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                store.activeAlert != nil ? Color.red.opacity(0.85) : Color(red: 0.90, green: 0.74, blue: 0.42).opacity(0.55),
                                Color.white.opacity(0.10)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 2
                    )
            )
            .shadow(color: .black.opacity(0.55), radius: 10, x: 0, y: 5)
            .zIndex(1)

            // Twin angled alarm clock feet (behind body)
            HStack {
                clockFoot(angle: 18)
                Spacer()
                clockFoot(angle: -18)
            }
            .padding(.horizontal, 42)
            .offset(y: -3)
            .zIndex(0)
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }

    private func alarmBellDome(angle: Double) -> some View {
        VStack(spacing: 0) {
            UnevenRoundedRectangle(
                topLeadingRadius: 22,
                bottomLeadingRadius: 4,
                bottomTrailingRadius: 4,
                topTrailingRadius: 22,
                style: .continuous
            )
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.96, green: 0.82, blue: 0.48),
                        Color(red: 0.74, green: 0.56, blue: 0.24),
                        Color(red: 0.48, green: 0.35, blue: 0.14)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: 44, height: 15)
            .overlay(
                UnevenRoundedRectangle(
                    topLeadingRadius: 22,
                    bottomLeadingRadius: 4,
                    bottomTrailingRadius: 4,
                    topTrailingRadius: 22,
                    style: .continuous
                )
                .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8)
            )
            Rectangle()
                .fill(Color(red: 0.66, green: 0.52, blue: 0.25))
                .frame(width: 6, height: 5)
        }
        .rotationEffect(.degrees(angle), anchor: .bottom)
    }

    private func clockFoot(angle: Double) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Color(red: 0.74, green: 0.58, blue: 0.28), Color(red: 0.48, green: 0.36, blue: 0.16)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: 14, height: 10)
            .rotationEffect(.degrees(angle), anchor: .top)
    }

    private var statusLEDColor: Color {
        if store.activeAlert != nil { return Color(red: 1.0, green: 0.32, blue: 0.28) }
        if let next = store.nextActiveTask {
            return next.nextFireDate.timeIntervalSince(store.now) <= 60
                ? Color(red: 0.98, green: 0.78, blue: 0.20)
                : Color(red: 0.22, green: 0.86, blue: 0.48)
        }
        return Color.gray.opacity(0.6)
    }

    private var countdownFace: some View {
        VStack(spacing: 3) {
            if let next = store.nextActiveTask {
                Text(TimerStore.formatCountdown(next.nextFireDate, from: store.now))
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(red: 0.98, green: 0.84, blue: 0.44))
                    .shadow(color: Color.orange.opacity(0.35), radius: 4)
                Text(next.content)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("00:00")
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.28))
                Text("暂无进行中的定时任务")
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.55))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private func ringingFace(alert: RingingAlert) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "bell.and.waves.left.and.right.fill")
                    .foregroundColor(Color(red: 1.0, green: 0.38, blue: 0.30))
                Text("时间到！")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Color(red: 1.0, green: 0.48, blue: 0.38))
            }
            if !needsScrollBanner {
                Text(alert.content)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            } else {
                Text("完整内容见下方卷轴 ↓")
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(red: 0.98, green: 0.82, blue: 0.44))
            }
            HStack(spacing: 8) {
                Button("知道了") { store.acknowledgeAlert() }
                    .buttonStyle(PillActionStyle(color: Color(red: 0.22, green: 0.80, blue: 0.48)))
                Button("5分钟后再响") { store.snoozeAlert(minutes: 5) }
                    .buttonStyle(PillActionStyle(color: Color(red: 0.95, green: 0.68, blue: 0.22)))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0.24, green: 0.08, blue: 0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.65), lineWidth: 1.2)
                )
        )
    }

    // MARK: - Task List Section (Always visible with Cancel button)

    private var taskListSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("定时任务列表 (\(store.tasks.count))")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.62))
                Spacer()
                if !store.tasks.isEmpty {
                    Text("支持编辑或取消")
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.35))
                }
            }

            if store.tasks.isEmpty {
                VStack(spacing: 3) {
                    Text("还没有定时任务")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.45))
                    Text("点左上角「+ 新建」添加")
                        .font(.system(size: 9.5))
                        .foregroundColor(.white.opacity(0.32))
                }
                .frame(maxWidth: .infinity, minHeight: 112)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25)))
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 6) {
                        ForEach(store.tasks) { task in
                            taskRow(task)
                        }
                    }
                }
                .frame(height: 128)
            }
        }
    }

    private func taskRow(_ task: TimerTask) -> some View {
        HStack(spacing: 6) {
            Button(action: { store.toggleTask(task.id) }) {
                Image(systemName: task.isEnabled ? "checkmark.circle.fill" : "pause.circle")
                    .font(.system(size: 13))
                    .foregroundColor(task.isEnabled ? Color(red: 0.25, green: 0.85, blue: 0.50) : .white.opacity(0.38))
            }
            .buttonStyle(.plain)
            .help(task.isEnabled ? "点击暂停该任务" : "点击重新启用")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(task.content)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(task.isEnabled ? .white.opacity(0.95) : .white.opacity(0.45))
                        .lineLimit(1)
                    if !task.shellCommand.isEmpty {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 8.5))
                            .foregroundColor(.cyan.opacity(0.85))
                    }
                }
                Text(task.summarySchedule)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 2) {
                if task.isEnabled {
                    Text(TimerStore.formatCountdown(task.nextFireDate, from: store.now))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(red: 0.98, green: 0.82, blue: 0.44))
                } else {
                    Text("已暂停")
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.38))
                }
                HStack(spacing: 4) {
                    Button("编辑") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            openEditTaskForm(task)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(Color(red: 0.98, green: 0.82, blue: 0.44))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color(red: 0.98, green: 0.78, blue: 0.30).opacity(0.18)))

                    Button("取消") {
                        if editingTaskId == task.id {
                            closeTaskForm()
                        }
                        store.deleteTask(task.id)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.40))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.18)))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(editingTaskId == task.id ? 0.13 : 0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            editingTaskId == task.id
                                ? Color(red: 0.98, green: 0.78, blue: 0.30).opacity(0.65)
                                : Color.white.opacity(0.08),
                            lineWidth: editingTaskId == task.id ? 1.2 : 0.8
                        )
                )
        )
    }

    // MARK: - Hanging Unrolling Scroll Canvas for Long Alert Content & Shell Output

    private func scrollCanvas(alert: RingingAlert) -> some View {
        VStack(spacing: 0) {
            HStack {
                Rectangle().fill(Color(red: 0.78, green: 0.62, blue: 0.30)).frame(width: 2, height: 10)
                Spacer()
                Rectangle().fill(Color(red: 0.78, green: 0.62, blue: 0.30)).frame(width: 2, height: 10)
            }
            .padding(.horizontal, 48)

            Capsule()
                .fill(LinearGradient(colors: [Color(red: 0.85, green: 0.68, blue: 0.34), Color(red: 0.48, green: 0.35, blue: 0.14)], startPoint: .top, endPoint: .bottom))
                .frame(width: AlarmLayout.width - 20, height: 8)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(alert.content)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(red: 0.96, green: 0.93, blue: 0.84))
                        .fixedSize(horizontal: false, vertical: true)
                    if !alert.shellCommand.isEmpty {
                        Divider().background(Color.white.opacity(0.18))
                        HStack(spacing: 4) {
                            Image(systemName: "terminal")
                                .font(.system(size: 9.5))
                                .foregroundColor(.cyan)
                            Text(alert.shellCommand)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundColor(.cyan.opacity(0.9))
                                .lineLimit(1)
                        }
                        Text(alert.shellOutput)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(alert.shellExitCode == 0 || alert.shellRunning ? Color.green.opacity(0.9) : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(width: AlarmLayout.width - 32, height: scrollUnrolled ? 132 : 4)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.16, green: 0.15, blue: 0.14), Color(red: 0.11, green: 0.10, blue: 0.09)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                Rectangle()
                    .strokeBorder(Color(red: 0.82, green: 0.66, blue: 0.34).opacity(0.45), lineWidth: 1)
            )
            .clipped()

            Capsule()
                .fill(LinearGradient(colors: [Color(red: 0.85, green: 0.68, blue: 0.34), Color(red: 0.48, green: 0.35, blue: 0.14)], startPoint: .top, endPoint: .bottom))
                .frame(width: AlarmLayout.width - 20, height: 9)
                .shadow(color: .black.opacity(0.5), radius: 5, y: 3)
        }
    }

    // MARK: - Add Task Drawer (with DayRule + Time Window + Optional Shell)

    private var addTaskDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("输入提醒内容（必填，支持长文本）", text: $draftContent)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))

            HStack(spacing: 6) {
                TextField("5", text: $draftValue)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 48)
                    .font(.system(size: 11.5, design: .monospaced))
                Picker("", selection: $draftUnit) {
                    ForEach(IntervalUnit.allCases) { u in
                        Text(u.label).tag(u)
                    }
                }
                .labelsHidden()
                .frame(width: 72)

                Toggle("循环", isOn: $draftRepeating)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.9))
            }

            // Day rule selector: Everyday / Weekdays / Skip CN Holidays
            VStack(alignment: .leading, spacing: 4) {
                Text("生效日期")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.62))
                HStack(spacing: 5) {
                    ForEach(DayRule.allCases) { rule in
                        Button(rule.label) { draftDayRule = rule }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(draftDayRule == rule ? .black : .white.opacity(0.8))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(draftDayRule == rule ? Color(red: 0.98, green: 0.78, blue: 0.32) : Color.white.opacity(0.10))
                            )
                    }
                }
            }

            // Optional active time window (supports daytime & overnight)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("仅在指定时间段生效", isOn: $draftLimitWindow)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.88))

                if draftLimitWindow {
                    HStack(spacing: 4) {
                        timeStepper(hour: $draftStartHour, minute: $draftStartMin)
                        Text("~")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white.opacity(0.6))
                        timeStepper(hour: $draftEndHour, minute: $draftEndMin)
                        Spacer()
                        if draftStartHour * 60 + draftStartMin > draftEndHour * 60 + draftEndMin {
                            Text("跨午夜")
                                .font(.system(size: 9))
                                .foregroundColor(.cyan.opacity(0.85))
                        }
                    }
                }
            }

            TextField("可选：到点自动执行 Shell 命令", text: $draftShell)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10.5, design: .monospaced))

            if !validationHint.isEmpty {
                Text(validationHint)
                    .font(.system(size: 10))
                    .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.40))
            }

            HStack {
                Spacer()
                Button("取消") {
                    withAnimation { closeTaskForm() }
                }
                .buttonStyle(PillActionStyle(color: Color.gray.opacity(0.45)))

                Button(editingTaskId == nil ? "保存任务" : "保存修改") {
                    let trimmed = draftContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        validationHint = "请先输入任务提醒内容"
                        return
                    }
                    let v = Int(draftValue.trimmingCharacters(in: .whitespaces)) ?? 5
                    if let editId = editingTaskId {
                        store.updateTask(
                            id: editId,
                            content: trimmed,
                            value: v,
                            unit: draftUnit,
                            repeating: draftRepeating,
                            shell: draftShell,
                            dayRule: draftDayRule,
                            limitTimeWindow: draftLimitWindow,
                            windowStartMinute: draftStartHour * 60 + draftStartMin,
                            windowEndMinute: draftEndHour * 60 + draftEndMin
                        )
                    } else {
                        store.addTask(
                            content: trimmed,
                            value: v,
                            unit: draftUnit,
                            repeating: draftRepeating,
                            shell: draftShell,
                            dayRule: draftDayRule,
                            limitTimeWindow: draftLimitWindow,
                            windowStartMinute: draftStartHour * 60 + draftStartMin,
                            windowEndMinute: draftEndHour * 60 + draftEndMin
                        )
                    }
                    withAnimation { closeTaskForm() }
                }
                .buttonStyle(PillActionStyle(color: Color(red: 0.24, green: 0.78, blue: 0.48)))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.14, green: 0.15, blue: 0.19))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.20), lineWidth: 1))
        )
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
    }

    private func openNewTaskForm() {
        editingTaskId = nil
        draftContent = ""
        draftValue = "5"
        draftUnit = .minute
        draftRepeating = false
        draftDayRule = .everyday
        draftLimitWindow = false
        draftStartHour = 9
        draftStartMin = 0
        draftEndHour = 18
        draftEndMin = 0
        draftShell = ""
        validationHint = ""
        store.isAddingTask = true
    }

    private func openEditTaskForm(_ task: TimerTask) {
        editingTaskId = task.id
        draftContent = task.content
        draftValue = "\(task.intervalValue)"
        draftUnit = task.unit
        draftRepeating = task.isRepeating
        draftDayRule = task.dayRule
        draftLimitWindow = task.limitTimeWindow
        draftStartHour = task.windowStartMinute / 60
        draftStartMin = task.windowStartMinute % 60
        draftEndHour = task.windowEndMinute / 60
        draftEndMin = task.windowEndMinute % 60
        draftShell = task.shellCommand
        validationHint = ""
        store.isAddingTask = true
    }

    private func closeTaskForm() {
        editingTaskId = nil
        validationHint = ""
        store.isAddingTask = false
    }

    private func timeStepper(hour: Binding<Int>, minute: Binding<Int>) -> some View {
        HStack(spacing: 2) {
            Picker("", selection: hour) {
                ForEach(0..<24, id: \.self) { h in
                    Text(String(format: "%02d", h)).tag(h)
                }
            }
            .labelsHidden()
            .frame(width: 48)
            Text(":").foregroundColor(.white.opacity(0.7))
            Picker("", selection: minute) {
                ForEach([0, 15, 30, 45], id: \.self) { m in
                    Text(String(format: "%02d", m)).tag(m)
                }
            }
            .labelsHidden()
            .frame(width: 48)
        }
    }

    // MARK: - Docked Edge Strip

    private var dockedStrip: some View {
        dockHandle(chevron: store.dockEdge == .left ? "chevron.right" : "chevron.left")
            .frame(width: AlarmLayout.peekWidth, height: 120)
            .contentShape(Rectangle())
    }

    private func dockHandle(chevron: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "alarm.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Color(red: 0.98, green: 0.78, blue: 0.34))
            Image(systemName: chevron)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.85))
            Capsule()
                .fill(statusLEDColor)
                .frame(width: 5, height: 34)
                .shadow(color: statusLEDColor.opacity(0.8), radius: 3)
        }
        .frame(width: AlarmLayout.peekWidth, height: 120)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.26, blue: 0.30), Color(red: 0.12, green: 0.13, blue: 0.16)], startPoint: .leading, endPoint: .trailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
        .help("点击展开 TaskTimer")
    }
}

struct PillActionStyle: ButtonStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(configuration.isPressed ? 0.65 : 0.92)))
    }
}

import AppKit
import Foundation

enum IntervalUnit: String, Codable, CaseIterable, Identifiable {
    case second, minute, hour, day, week, month
    var id: String { rawValue }

    var label: String {
        switch self {
        case .second: return "秒"
        case .minute: return "分钟"
        case .hour:   return "小时"
        case .day:    return "天"
        case .week:   return "周"
        case .month:  return "月"
        }
    }

    func nextDate(from base: Date, value: Int) -> Date {
        let v = max(1, value)
        let cal = Calendar.current
        switch self {
        case .second: return base.addingTimeInterval(TimeInterval(v))
        case .minute: return base.addingTimeInterval(TimeInterval(v * 60))
        case .hour:   return base.addingTimeInterval(TimeInterval(v * 3600))
        case .day:    return cal.date(byAdding: .day, value: v, to: base) ?? base.addingTimeInterval(TimeInterval(v * 86400))
        case .week:   return cal.date(byAdding: .weekOfYear, value: v, to: base) ?? base.addingTimeInterval(TimeInterval(v * 7 * 86400))
        case .month:  return cal.date(byAdding: .month, value: v, to: base) ?? base.addingTimeInterval(TimeInterval(v * 30 * 86400))
        }
    }
}

enum TaskScheduleMode: String, Codable, CaseIterable, Identifiable {
    case interval = "interval"
    case alarm = "alarm"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .interval: return "倒计时"
        case .alarm:    return "闹钟"
        }
    }
}

enum DayRule: String, Codable, CaseIterable, Identifiable {
    case everyday = "everyday"
    case weekdays = "weekdays"
    case skipCNHolidays = "skipCNHolidays"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .everyday:       return "每天"
        case .weekdays:       return "仅工作日"
        case .skipCNHolidays: return "跳过节假日"
        }
    }
}

// Built-in China mainland statutory holidays & makeup workdays (2026-2027);
// other years gracefully fall back to Mon-Fri weekdays.
enum ScheduleValidator {
    private static let cnHolidays: Set<String> = [
        // 2026
        "2026-01-01", "2026-01-02", "2026-01-03",
        "2026-02-15", "2026-02-16", "2026-02-17", "2026-02-18", "2026-02-19", "2026-02-20", "2026-02-21", "2026-02-22", "2026-02-23",
        "2026-04-04", "2026-04-05", "2026-04-06",
        "2026-05-01", "2026-05-02", "2026-05-03", "2026-05-04", "2026-05-05",
        "2026-06-19", "2026-06-20", "2026-06-21",
        "2026-09-25", "2026-09-26", "2026-09-27",
        "2026-10-01", "2026-10-02", "2026-10-03", "2026-10-04", "2026-10-05", "2026-10-06", "2026-10-07",
        // 2027 (statutory baseline)
        "2027-01-01", "2027-02-06", "2027-02-07", "2027-02-08", "2027-02-09", "2027-02-10", "2027-02-11", "2027-02-12",
        "2027-04-05", "2027-05-01", "2027-06-09", "2027-09-15",
        "2027-10-01", "2027-10-02", "2027-10-03"
    ]

    private static let cnMakeupWorkdays: Set<String> = [
        "2026-01-04", "2026-02-14", "2026-02-28", "2026-05-09", "2026-09-20", "2026-10-10"
    ]

    static func dayKey(_ date: Date, cal: Calendar = .current) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func isDayAllowed(_ date: Date, rule: DayRule, cal: Calendar = .current) -> Bool {
        switch rule {
        case .everyday:
            return true
        case .weekdays:
            let wd = cal.component(.weekday, from: date) // 1=Sun, 7=Sat
            return wd >= 2 && wd <= 6
        case .skipCNHolidays:
            let key = dayKey(date, cal: cal)
            if cnHolidays.contains(key) { return false }
            if cnMakeupWorkdays.contains(key) { return true }
            let wd = cal.component(.weekday, from: date)
            return wd >= 2 && wd <= 6
        }
    }

    /// Supports both daytime windows (e.g. 09:00-18:00) and overnight windows (e.g. 22:00-07:00).
    static func isTimeAllowed(_ date: Date, startMin: Int, endMin: Int, cal: Calendar = .current) -> Bool {
        let c = cal.dateComponents([.hour, .minute], from: date)
        let cur = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if startMin == endMin { return true }
        if startMin < endMin {
            return cur >= startMin && cur < endMin
        } else {
            return cur >= startMin || cur < endMin
        }
    }

    static func isDateEligible(_ date: Date, rule: DayRule, limitWindow: Bool, startMin: Int, endMin: Int, cal: Calendar = .current) -> Bool {
        guard isDayAllowed(date, rule: rule, cal: cal) else { return false }
        if limitWindow {
            return isTimeAllowed(date, startMin: startMin, endMin: endMin, cal: cal)
        }
        return true
    }

    /// Advances candidate to the earliest eligible date >= candidate (bounded to 370 days).
    static func nextEligibleDate(from candidate: Date, rule: DayRule, limitWindow: Bool, startMin: Int, endMin: Int, cal: Calendar = .current) -> Date {
        if isDateEligible(candidate, rule: rule, limitWindow: limitWindow, startMin: startMin, endMin: endMin, cal: cal) {
            return candidate
        }
        var cur = candidate
        for _ in 0..<370 {
            if isDayAllowed(cur, rule: rule, cal: cal) {
                if !limitWindow { return cur }
                if isTimeAllowed(cur, startMin: startMin, endMin: endMin, cal: cal) { return cur }
                let c = cal.dateComponents([.hour, .minute], from: cur)
                let curMin = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                if curMin < startMin {
                    if let t = cal.date(bySettingHour: startMin / 60, minute: startMin % 60, second: 0, of: cur) {
                        return t
                    }
                }
            }
            // Jump to next day's window start (or 00:00 if no time window)
            guard let nextDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: cur)) else { break }
            let targetMin = limitWindow ? startMin : 0
            cur = cal.date(bySettingHour: targetMin / 60, minute: targetMin % 60, second: 0, of: nextDay) ?? nextDay
        }
        return candidate
    }

    /// Returns the earliest allowed date strictly after `base` matching `minuteOfDay` (HH:mm:00).
    static func nextAlarmDate(after base: Date, minuteOfDay: Int, rule: DayRule, cal: Calendar = .current) -> Date {
        let clamped = min(max(minuteOfDay, 0), 23 * 60 + 59)
        let hour = clamped / 60
        let minute = clamped % 60
        let startOfToday = cal.startOfDay(for: base)
        for offset in 0..<370 {
            guard let day = cal.date(byAdding: .day, value: offset, to: startOfToday) else { break }
            guard isDayAllowed(day, rule: rule, cal: cal) else { continue }
            if let candidate = cal.date(bySettingHour: hour, minute: minute, second: 0, of: day),
               candidate > base {
                return candidate
            }
        }
        return base.addingTimeInterval(86400)
    }
}

struct TimerTask: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var content: String
    var scheduleMode: TaskScheduleMode = .interval
    var intervalValue: Int
    var unit: IntervalUnit
    var isRepeating: Bool
    var alarmMinuteOfDay: Int = 9 * 60    // 09:00
    var alarmDate: Date? = nil            // One-shot alarm target date+time
    var shellCommand: String = ""
    var dayRule: DayRule = .everyday
    var limitTimeWindow: Bool = false
    var windowStartMinute: Int = 9 * 60   // 09:00
    var windowEndMinute: Int = 18 * 60    // 18:00
    var nextFireDate: Date
    var isEnabled: Bool = true
    var lastShellOutput: String? = nil
    var lastShellExitCode: Int32? = nil

    enum CodingKeys: String, CodingKey {
        case id, content, scheduleMode, intervalValue, unit, isRepeating
        case alarmMinuteOfDay, alarmDate, shellCommand, dayRule
        case limitTimeWindow, windowStartMinute, windowEndMinute
        case nextFireDate, isEnabled, lastShellOutput, lastShellExitCode
    }

    init(
        id: UUID = UUID(),
        content: String,
        scheduleMode: TaskScheduleMode = .interval,
        intervalValue: Int = 5,
        unit: IntervalUnit = .minute,
        isRepeating: Bool,
        alarmMinuteOfDay: Int = 9 * 60,
        alarmDate: Date? = nil,
        shellCommand: String = "",
        dayRule: DayRule = .everyday,
        limitTimeWindow: Bool = false,
        windowStartMinute: Int = 9 * 60,
        windowEndMinute: Int = 18 * 60,
        nextFireDate: Date,
        isEnabled: Bool = true,
        lastShellOutput: String? = nil,
        lastShellExitCode: Int32? = nil
    ) {
        self.id = id
        self.content = content
        self.scheduleMode = scheduleMode
        self.intervalValue = intervalValue
        self.unit = unit
        self.isRepeating = isRepeating
        self.alarmMinuteOfDay = alarmMinuteOfDay
        self.alarmDate = alarmDate
        self.shellCommand = shellCommand
        self.dayRule = dayRule
        self.limitTimeWindow = limitTimeWindow
        self.windowStartMinute = windowStartMinute
        self.windowEndMinute = windowEndMinute
        self.nextFireDate = nextFireDate
        self.isEnabled = isEnabled
        self.lastShellOutput = lastShellOutput
        self.lastShellExitCode = lastShellExitCode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        content = try c.decode(String.self, forKey: .content)
        scheduleMode = try c.decodeIfPresent(TaskScheduleMode.self, forKey: .scheduleMode) ?? .interval
        intervalValue = try c.decodeIfPresent(Int.self, forKey: .intervalValue) ?? 5
        unit = try c.decodeIfPresent(IntervalUnit.self, forKey: .unit) ?? .minute
        isRepeating = try c.decodeIfPresent(Bool.self, forKey: .isRepeating) ?? false
        alarmMinuteOfDay = try c.decodeIfPresent(Int.self, forKey: .alarmMinuteOfDay) ?? 9 * 60
        alarmDate = try c.decodeIfPresent(Date.self, forKey: .alarmDate)
        shellCommand = try c.decodeIfPresent(String.self, forKey: .shellCommand) ?? ""
        dayRule = try c.decodeIfPresent(DayRule.self, forKey: .dayRule) ?? .everyday
        limitTimeWindow = try c.decodeIfPresent(Bool.self, forKey: .limitTimeWindow) ?? false
        windowStartMinute = try c.decodeIfPresent(Int.self, forKey: .windowStartMinute) ?? 9 * 60
        windowEndMinute = try c.decodeIfPresent(Int.self, forKey: .windowEndMinute) ?? 18 * 60
        nextFireDate = try c.decode(Date.self, forKey: .nextFireDate)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        lastShellOutput = try c.decodeIfPresent(String.self, forKey: .lastShellOutput)
        lastShellExitCode = try c.decodeIfPresent(Int32.self, forKey: .lastShellExitCode)
    }

    func computeNextFireDate(from base: Date, cal: Calendar = .current) -> Date {
        switch scheduleMode {
        case .interval:
            let rawNext = unit.nextDate(from: base, value: intervalValue)
            return ScheduleValidator.nextEligibleDate(
                from: rawNext,
                rule: dayRule,
                limitWindow: limitTimeWindow,
                startMin: windowStartMinute,
                endMin: windowEndMinute,
                cal: cal
            )
        case .alarm:
            if isRepeating {
                return ScheduleValidator.nextAlarmDate(after: base, minuteOfDay: alarmMinuteOfDay, rule: dayRule, cal: cal)
            }
            if let target = alarmDate, target > base {
                return target
            }
            return ScheduleValidator.nextAlarmDate(after: base, minuteOfDay: alarmMinuteOfDay, rule: .everyday, cal: cal)
        }
    }

    var summaryInterval: String {
        "\(isRepeating ? "每" : "")\(intervalValue)\(unit.label)\(isRepeating ? "循环" : "后")"
    }

    var summarySchedule: String {
        if scheduleMode == .alarm {
            let timeStr = String(format: "%02d:%02d", alarmMinuteOfDay / 60, alarmMinuteOfDay % 60)
            if isRepeating {
                return "闹钟 \(timeStr) · \(dayRule.label)"
            }
            let target = alarmDate ?? nextFireDate
            let cal = Calendar.current
            let sameYear = cal.component(.year, from: target) == cal.component(.year, from: Date())
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: target)
            if sameYear {
                return String(format: "单次 %02d-%02d %02d:%02d", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
            }
            return String(format: "单次 %04d-%02d-%02d %02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
        }
        var parts: [String] = [summaryInterval]
        if dayRule != .everyday {
            parts.append(dayRule.label)
        }
        if limitTimeWindow {
            parts.append(String(format: "%02d:%02d-%02d:%02d",
                                windowStartMinute / 60, windowStartMinute % 60,
                                windowEndMinute / 60, windowEndMinute % 60))
        }
        return parts.joined(separator: " · ")
    }
}

struct RingingAlert: Identifiable, Equatable {
    let id = UUID()
    let taskId: UUID
    let content: String
    let shellCommand: String
    var shellRunning: Bool
    var shellOutput: String
    var shellExitCode: Int32?
    let firedAt: Date
}

enum DockEdge: String {
    case none, left, right
}

@MainActor
final class TimerStore: ObservableObject {
    @Published var tasks: [TimerTask] = []
    @Published var activeAlert: RingingAlert? = nil
    @Published var now: Date = Date()
    @Published var dockEdge: DockEdge = .none
    @Published var isAddingTask: Bool = false

    var onAlertTriggered: (() -> Void)?
    var isDocked: Bool { dockEdge != .none }

    private var tickTimer: Timer?
    private var ringTimer: Timer?
    private let storageURL: URL

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("TaskTimer", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("tasks.json")
        }
        load()
    }

    func start() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    var nextActiveTask: TimerTask? {
        tasks.filter { $0.isEnabled }.min(by: { $0.nextFireDate < $1.nextFireDate })
    }

    func addTask(
        content: String,
        scheduleMode: TaskScheduleMode = .interval,
        value: Int,
        unit: IntervalUnit,
        repeating: Bool,
        alarmMinuteOfDay: Int = 9 * 60,
        alarmDate: Date? = nil,
        shell: String,
        dayRule: DayRule,
        limitTimeWindow: Bool,
        windowStartMinute: Int,
        windowEndMinute: Int
    ) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = Date()
        var task = TimerTask(
            content: trimmed,
            scheduleMode: scheduleMode,
            intervalValue: max(1, value),
            unit: unit,
            isRepeating: repeating,
            alarmMinuteOfDay: min(max(alarmMinuteOfDay, 0), 23 * 60 + 59),
            alarmDate: (scheduleMode == .alarm && !repeating) ? alarmDate : nil,
            shellCommand: shell.trimmingCharacters(in: .whitespacesAndNewlines),
            dayRule: dayRule,
            limitTimeWindow: limitTimeWindow,
            windowStartMinute: windowStartMinute,
            windowEndMinute: windowEndMinute,
            nextFireDate: now
        )
        task.nextFireDate = task.computeNextFireDate(from: now)
        if task.scheduleMode == .alarm && !task.isRepeating {
            task.alarmDate = task.nextFireDate
        }
        tasks.insert(task, at: 0)
        save()
    }

    func updateTask(
        id: UUID,
        content: String,
        scheduleMode: TaskScheduleMode = .interval,
        value: Int,
        unit: IntervalUnit,
        repeating: Bool,
        alarmMinuteOfDay: Int = 9 * 60,
        alarmDate: Date? = nil,
        shell: String,
        dayRule: DayRule,
        limitTimeWindow: Bool,
        windowStartMinute: Int,
        windowEndMinute: Int
    ) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let clampedVal = max(1, value)
        let clampedAlarmMin = min(max(alarmMinuteOfDay, 0), 23 * 60 + 59)
        let normalizedAlarmDate = (scheduleMode == .alarm && !repeating) ? alarmDate : nil
        let old = tasks[idx]
        let scheduleChanged = old.scheduleMode != scheduleMode
            || old.intervalValue != clampedVal
            || old.unit != unit
            || old.isRepeating != repeating
            || old.alarmMinuteOfDay != clampedAlarmMin
            || old.alarmDate != normalizedAlarmDate
            || old.dayRule != dayRule
            || old.limitTimeWindow != limitTimeWindow
            || old.windowStartMinute != windowStartMinute
            || old.windowEndMinute != windowEndMinute

        tasks[idx].content = trimmed
        tasks[idx].scheduleMode = scheduleMode
        tasks[idx].intervalValue = clampedVal
        tasks[idx].unit = unit
        tasks[idx].isRepeating = repeating
        tasks[idx].alarmMinuteOfDay = clampedAlarmMin
        tasks[idx].alarmDate = normalizedAlarmDate
        tasks[idx].shellCommand = shell.trimmingCharacters(in: .whitespacesAndNewlines)
        tasks[idx].dayRule = dayRule
        tasks[idx].limitTimeWindow = limitTimeWindow
        tasks[idx].windowStartMinute = windowStartMinute
        tasks[idx].windowEndMinute = windowEndMinute

        let now = Date()
        if scheduleChanged || tasks[idx].nextFireDate <= now {
            tasks[idx].nextFireDate = tasks[idx].computeNextFireDate(from: now)
            if tasks[idx].scheduleMode == .alarm && !tasks[idx].isRepeating {
                tasks[idx].alarmDate = tasks[idx].nextFireDate
            }
        }
        save()
    }

    func setTaskEnabled(_ id: UUID, _ enabled: Bool) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard tasks[idx].isEnabled != enabled else { return }
        tasks[idx].isEnabled = enabled
        let now = Date()
        if enabled && tasks[idx].nextFireDate <= now {
            tasks[idx].nextFireDate = tasks[idx].computeNextFireDate(from: now)
            if tasks[idx].scheduleMode == .alarm && !tasks[idx].isRepeating {
                tasks[idx].alarmDate = tasks[idx].nextFireDate
            }
        }
        save()
    }

    func toggleTask(_ id: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        setTaskEnabled(id, !tasks[idx].isEnabled)
    }

    func deleteTask(_ id: UUID) {
        if activeAlert?.taskId == id {
            acknowledgeAlert()
        }
        tasks.removeAll { $0.id == id }
        save()
    }

    func acknowledgeAlert() {
        stopRingingSound()
        activeAlert = nil
    }

    func snoozeAlert(minutes: Int = 5) {
        guard let alert = activeAlert else { return }
        stopRingingSound()
        let target = Date().addingTimeInterval(TimeInterval(minutes * 60))
        if let idx = tasks.firstIndex(where: { $0.id == alert.taskId }) {
            tasks[idx].nextFireDate = target
            tasks[idx].isEnabled = true
        } else {
            let snoozed = TimerTask(
                content: alert.content,
                intervalValue: minutes,
                unit: .minute,
                isRepeating: false,
                shellCommand: alert.shellCommand,
                nextFireDate: target
            )
            tasks.insert(snoozed, at: 0)
        }
        activeAlert = nil
        save()
    }

    // Skip stale reminders (e.g. after Mac sleep/restart) instead of ringing late.
    static let overdueSkipThreshold: TimeInterval = 5 * 60

    static func isOverdueToSkip(fireDate: Date, now: Date) -> Bool {
        now.timeIntervalSince(fireDate) > overdueSkipThreshold
    }

    func tick(at current: Date = Date()) {
        now = current
        guard activeAlert == nil else { return }
        var changed = false
        for idx in tasks.indices where tasks[idx].isEnabled && tasks[idx].nextFireDate <= now {
            let t = tasks[idx]
            if Self.isOverdueToSkip(fireDate: t.nextFireDate, now: now) {
                if t.isRepeating {
                    tasks[idx].nextFireDate = t.computeNextFireDate(from: now)
                } else {
                    tasks[idx].isEnabled = false
                }
                changed = true
                continue
            }
            // Guard: if current time is outside allowed day/window (e.g. Mac woke from sleep), reschedule silently
            let eligibleNow: Bool = {
                switch t.scheduleMode {
                case .interval:
                    return ScheduleValidator.isDateEligible(now, rule: t.dayRule, limitWindow: t.limitTimeWindow, startMin: t.windowStartMinute, endMin: t.windowEndMinute)
                case .alarm:
                    return !t.isRepeating || ScheduleValidator.isDayAllowed(now, rule: t.dayRule)
                }
            }()
            if !eligibleNow {
                tasks[idx].nextFireDate = t.computeNextFireDate(from: now)
                changed = true
                continue
            }
            fireTask(at: idx)
            return
        }
        if changed { save() }
    }

    private func fireTask(at idx: Int) {
        let task = tasks[idx]
        if task.isRepeating {
            tasks[idx].nextFireDate = task.computeNextFireDate(from: now)
        } else {
            tasks[idx].isEnabled = false
        }
        save()

        let hasShell = !task.shellCommand.isEmpty
        activeAlert = RingingAlert(
            taskId: task.id,
            content: task.content,
            shellCommand: task.shellCommand,
            shellRunning: hasShell,
            shellOutput: hasShell ? "正在执行脚本…" : "",
            shellExitCode: nil,
            firedAt: now
        )
        onAlertTriggered?()
        startRingingSound()
        sendSystemNotification(body: task.content)

        if hasShell {
            runShellCommand(task.shellCommand, taskId: task.id)
        }
    }

    private func runShellCommand(_ cmd: String, taskId: UUID) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = ["-lc", cmd]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            var output = ""
            var code: Int32 = -1
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                code = proc.terminationStatus
                output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if output.isEmpty { output = code == 0 ? "(命令执行成功，无输出)" : "(命令退出码 \(code))" }
            } catch {
                output = "启动失败：\(error.localizedDescription)"
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = self.tasks.firstIndex(where: { $0.id == taskId }) {
                    self.tasks[idx].lastShellOutput = output
                    self.tasks[idx].lastShellExitCode = code
                    self.save()
                }
                if var alert = self.activeAlert, alert.taskId == taskId {
                    alert.shellRunning = false
                    alert.shellOutput = output
                    alert.shellExitCode = code
                    self.activeAlert = alert
                }
            }
        }
    }

    private func startRingingSound() {
        stopRingingSound()
        NSSound(named: NSSound.Name("Glass"))?.play()
        var count = 0
        ringTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: true) { [weak self] t in
            count += 1
            if count >= 6 {
                t.invalidate()
                return
            }
            NSSound(named: NSSound.Name("Glass"))?.play()
            if self == nil { t.invalidate() }
        }
    }

    private func stopRingingSound() {
        ringTimer?.invalidate()
        ringTimer = nil
    }

    private func sendSystemNotification(body: String) {
        let safeBody = body.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", "display notification \"\(safeBody.prefix(120))\" with title \"TaskTimer 定时提醒\" sound name \"Glass\""]
        try? proc.run()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(tasks) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([TimerTask].self, from: data) else { return }
        tasks = decoded
    }

    static func formatCountdown(_ target: Date, from now: Date) -> String {
        let diff = max(0, Int(target.timeIntervalSince(now)))
        let days = diff / 86400
        let hrs = (diff % 86400) / 3600
        let mins = (diff % 3600) / 60
        let secs = diff % 60
        if days > 0 { return String(format: "%dd %02d:%02d", days, hrs, mins) }
        if hrs > 0  { return String(format: "%02d:%02d:%02d", hrs, mins, secs) }
        return String(format: "%02d:%02d", mins, secs)
    }
}

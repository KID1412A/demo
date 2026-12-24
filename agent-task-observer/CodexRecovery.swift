import AppKit
import Foundation

// Only the running panel starts the worker. Collectors, Hooks and health probes
// never drive a terminal. All actions below are fixed native UI commands.
final class CodexRecovery: @unchecked Sendable {
    typealias View = DataCollector.CodexRegistration
    static let live = CodexRecovery()
    private let queue = DispatchQueue(label: "observer.codex.recovery", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var recovering: String?
    private var sending = Set<String>()
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private struct Known {
        let view: View
        let start: UInt64
        var missingSince: TimeInterval?
        var attempted = false
    }
    private var known: [Int: Known] = [:] // queue only; no persisted authority

    func owns(_ id: String) -> Bool { lock.withLock { recovering == id } }
    func beginSend(_ id: String) -> Bool {
        lock.withLock { recovering != id && sending.insert(id).inserted }
    }
    func endSend(_ id: String) { _ = lock.withLock { sending.remove(id) } }
    func start() {
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/AgentTaskObserver.app" else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 6, repeating: 5, leeway: .seconds(1))
        source.setEventHandler { [weak self] in self?.poll() }
        lock.withLock { timer = source }
        source.resume()
    }
    func stop() { lock.withLock { timer?.cancel(); timer = nil } }

    private func lease(_ slot: Int) -> View? {
        let file = DataCollector.AgentRuntime.directory(home: home).appendingPathComponent("codex-slot-\(slot).json")
        guard let data = try? Data(contentsOf: file), data.count <= 4096,
              let v = try? JSONDecoder().decode(View.self, from: data), v.slot == slot, v.pid > 1,
              UUID(uuidString: v.terminalID) != nil, v.tty.hasPrefix("/dev/tty"),
              DataCollector.currentFile(file, pid: v.pid) else { return nil }
        return v
    }
    private func current(_ v: View) -> View? {
        View.current(home: home, pid: v.pid, tty: v.tty, target: v.terminalID)
    }
    private func poll() {
        for slot in 1...16 {
            guard let v = lease(slot), let start = DataCollector.processStart(v.pid) else {
                known[slot] = nil; continue
            }
            if let fresh = current(v), fresh.matches(v, pid: v.pid, tty: v.tty, target: v.terminalID),
               let sid = fresh.sessionID, UUID(uuidString: sid) != nil {
                known[slot] = Known(view: fresh, start: start)
                continue
            }
            // An expired file alone is not evidence. Require a previous valid
            // observation by this running panel and the same process and lease.
            guard var saved = known[slot], !saved.attempted, saved.start == start,
                  saved.view.matches(v, pid: v.pid, tty: v.tty, target: v.terminalID) else { continue }
            let now = ProcessInfo.processInfo.systemUptime
            guard let since = saved.missingSince else {
                saved.missingSince = now; known[slot] = saved; continue
            }
            guard now - since >= 10, let generation = PermissionBridge.live.quietGeneration,
                  let it2 = DataCollector.it2BinaryPath, DataCollector.recoveryFront(v, start: start),
                  let context = context(it2, v), let sid = saved.view.sessionID,
                  let guardFD = PermissionBridge.live.recoveryLease() else { continue }
            defer { close(guardFD) }
            let id = v.terminalID
            guard lock.withLock({
                guard timer != nil, recovering == nil, !sending.contains(id) else { return false }
                recovering = id; return true
            }) else { continue }
            defer { lock.withLock { recovering = nil } }
            let deadline = now + 55
            let stillSafe = { [self] in
                guard lock.withLock({ timer != nil }), PermissionBridge.live.quietGeneration == generation,
                      ProcessInfo.processInfo.systemUptime < deadline, Self.keyboardQuiet(),
                      let latest = lease(slot), saved.view.matches(latest, pid: v.pid, tty: v.tty, target: id),
                      DataCollector.recoveryFront(v, start: start) else { return false }
                return true
            }
            var sent = false
            var stopStage = "none", stopReason = "none"
            let result = Self.run(sid: sid, slot: slot, sample: { [self] in
                guard stillSafe(), current(v) == nil, self.context(it2, v) == context,
                      let text = DataCollector.runIT2(it2, ["session", "read", "--session", id, "--lines", String(context.rows)]),
                      stillSafe() else { return nil }
                return text
            }, write: { [self] key in
                guard stillSafe(), current(v) == nil else { return false }
                let accepted = DataCollector.runIT2(it2, ["session", "send", "--session", id, "--", key], beforeLaunch: {
                    guard stillSafe(), self.current(v) == nil else { return false }
                    sent = true
                    return true
                })
                return accepted != nil
            }, pause: { Thread.sleep(forTimeInterval: $0) }, onStop: { stage, reason in
                stopStage = stage; stopReason = reason
            })
            // No retry or compensating keystroke after a possibly delivered action.
            if sent { known[slot]?.attempted = true }
            guard result else {
                PermissionBridge.diagnose("codex_recovery_stopped")
                PermissionBridge.diagnose("codex_recovery_stop_slot_\(slot)_stage_\(stopStage)_reason_\(stopReason)_sent_\(sent ? 1 : 0)")
                continue
            }
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.45)
                guard stillSafe() else { break }
                if let final = current(v), final.sessionID == sid, final.instance == v.instance,
                   final.epoch != saved.view.epoch {
                    PermissionBridge.diagnose("codex_recovery_confirmed")
                    return
                }
            }
            PermissionBridge.diagnose("codex_recovery_unconfirmed")
            return
        }
    }

    struct Context: Equatable {
        let window: String, tab: String, focus: String
        let rows: Int, cols: Int
        let profile: Data
    }
    private static func keyboardQuiet() -> Bool {
        [.keyDown, .leftMouseDown, .rightMouseDown].allSatisfy {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 5
        }
    }
    private func context(_ it2: String, _ v: View) -> Context? {
        let file = home.appendingPathComponent(".codex/ato-frontend-\(v.slot).config.toml")
        var st = stat()
        guard Self.keyboardQuiet(), lstat(file.path, &st) == 0, st.st_uid == geteuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0, st.st_size <= 4096,
              let profile = try? Data(contentsOf: file), Self.validProfile(profile, slot: v.slot),
              let list = DataCollector.runIT2(it2, ["session", "list", "--json", "--format", #"\(iterm2.get_session_status(session_id: session.id))"#]),
              let tabs = DataCollector.it2List(it2,"tab"),
              let focus = DataCollector.runIT2(it2, ["app", "get-focus"]) else { return nil }
        return Self.background(list, tabs: tabs, focus: focus, view: v, profile: profile)
    }

    static func validProfile(_ data: Data, slot: Int) -> Bool {
        let pattern = #"\A\[tui\]\nstatus_line_provider *= *\{ *server *= *"claude_statusline", *tool *= *"statusline_\#(slot)" *\}\n(?:\n\[tui\.model_availability_nux\]\n(?:"[a-zA-Z0-9._-]{1,96}" *= *[0-9]+\n)+)?\z"#
        return String(data: data, encoding: .utf8)?.range(of: pattern, options: .regularExpression) != nil
    }
    static func background(_ list: String, tabs: [[String:Any]], focus: String, view v: View, profile: Data) -> Context? {
        guard let rows = try? JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String:Any]] else { return nil }
        let matches = rows.filter { $0["id"] as? String == v.terminalID || $0["tty"] as? String == v.tty }
        let lines = focus.components(separatedBy: .newlines)
        let active = lines.filter { $0.hasPrefix("Current session: ") }.map { String($0.dropFirst("Current session: ".count)) }
        guard matches.count == 1, let row = matches.first, row["id"] as? String == v.terminalID,
              row["tty"] as? String == v.tty, row["is_tmux"] as? Bool == false,
              let win = row["window_id"] as? String, !win.isEmpty, let tab = row["tab_id"] as? String, !tab.isEmpty,
              active.count == 1, UUID(uuidString: active[0]) != nil, active[0] != v.terminalID,
              !lines.contains("Current tab: \(tab)"),
              let height = row["rows"] as? Int, (24...200).contains(height),
              let width = row["cols"] as? Int, (96...500).contains(width),
              let formatted = row["formatted"] as? String,
              let status = try? JSONSerialization.jsonObject(with: Data(formatted.utf8)) as? [String:Any],
              let state = status["status"] as? String, ["idle","done"].contains(state),
              status["turn_open"] as? Bool == false, status["background_tasks"] as? Int == 0 else { return nil }
        let target = tabs.filter { $0["window_id"] as? String == win && $0["id"] as? String == tab }
        guard target.count == 1, target[0]["is_active"] as? Bool == false, target[0]["sessions"] as? Int == 1 else { return nil }
        return Context(window: win, tab: tab, focus: active[0], rows: height, cols: width, profile: profile)
    }

    // No attempt to infer an ID from scrollback. Each transition requires two
    // equal frames of the active editor or modal, including its bottom hints.
    enum Page: String { case idle, statusEcho, overview, configuration, session, selectorEcho, selector, provider }
    static func matches(_ page: Page, text: String, sid: String, slot: Int) -> Bool {
        // iTerm2's `it2 session read` may emit NUL (\u{0}) for empty terminal cells.
        let lines = text.replacingOccurrences(of: "\u{0}", with: " ")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return false }
        switch page {
        case .idle, .statusEcho, .selectorEcho:
            guard let i = lines.lastIndex(where: { $0.hasPrefix("›") }) else { return false }
            let expected = page == .idle ? "Ask Codex to do anything" : page == .statusEcho ? "/status" : "/statusline"
            guard lines[i] == "› " + expected else { return false }
            let tail = lines.dropFirst(i+1).filter { !$0.allSatisfy({ $0 == "─" }) }
            if page == .idle {
                return tail.count == 2 && tail.first == "Status line timed out · /statusline" &&
                    last.range(of: #"^← for agents · \? for shortcuts(?: +⚠ [1-9][0-9]* warnings? · f2 to view)?$"#, options: .regularExpression) != nil
            }
            let description = page == .statusEcho ? "show current session configuration and token usage" : "configure which items appear in the status line"
            let choices = lines[..<i].suffix(4).filter { $0.hasPrefix("› ") }
            let selected = choices.last?.split(separator: " ").joined(separator: " ")
            return selected == "› " + expected + " " + description
                && tail.count == 1 && tail.first == "Status line timed out · /statusline"
        case .overview, .configuration, .session:
            guard let i = lines.lastIndex(where: {
                $0.range(of: #"^>_ Session status +v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
            }),
                  last.hasSuffix("esc close"), last.contains("tabs"), i+1 < lines.count,
                  lines[i+1].split(separator: " ") == ["Overview", "Configuration", "Session"] else { return false }
            let body = lines.dropFirst(i+2).dropLast()
            if page == .overview { return body.contains { $0.hasPrefix("Server:") } }
            if page == .configuration { return body.contains { $0.hasPrefix("Directory:") } }
            let field = body.filter { $0.hasPrefix("Session:") }
            return field.count == 1 && field[0].split(separator: " ").map(String.init) == ["Session:",sid]
        case .selector:
            guard let i = lines.lastIndex(of: "Configure Status Line"), last.hasSuffix("enter select · esc back") else { return false }
            return lines[i...].filter { $0.hasPrefix("›") } == ["› Choose a status line provider"]
        case .provider:
            guard let i = lines.lastIndex(of: "Select a status line provider"), !lines[i...].contains(where: { $0.contains("Discovering") }),
                  last.contains("esc"), lines[i...].filter({ $0.hasPrefix("›") }).count == 1 else { return false }
            let choice = lines[i...].joined(separator: " ").split(separator: " ").joined(separator: " ")
            return choice.hasPrefix("Select a status line provider › 1. Claude-style statusline (current) claude_statusline / statusline_\(slot) 2. Default status line ")
        }
    }

    static func run(sid: String, slot: Int, sample: () -> String?, write: (String) -> Bool,
                    pause: (TimeInterval) -> Void, onStop: (String, String) -> Void = { _, _ in }) -> Bool {
        guard UUID(uuidString: sid) != nil, (1...16).contains(slot) else {
            onStop("identity", "invalid"); return false
        }
        let steps: [(Page,String)] = [(.idle,"/status"), (.statusEcho,"\r"), (.overview,"\u{1b}[C"),
            (.configuration,"\u{1b}[C"), (.session,"\u{1b}"), (.idle,"/statusline"), (.selectorEcho,"\r"),
            (.selector,"\r"), (.provider,"\r"), (.selector,"\u{1b}")]
        for (page,key) in steps {
            guard let first = sample() else { onStop(page.rawValue, "first_sample_unavailable"); return false }
            guard matches(page, text: first, sid: sid, slot: slot) else {
                onStop(page.rawValue, "page_mismatch"); return false
            }
            pause(0.22)
            guard let second = sample() else { onStop(page.rawValue, "second_sample_unavailable"); return false }
            guard second == first else { onStop(page.rawValue, "frame_changed"); return false }
            guard write(key) else { onStop(page.rawValue, "write_rejected"); return false }
            pause(0.65)
        }
        return true
    }
}

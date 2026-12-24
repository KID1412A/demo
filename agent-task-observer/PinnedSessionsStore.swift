import Foundation

enum SessionPinning {
    static func key(agentKind: String, sessionId: String) -> String? {
        let kind = agentKind.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kind.isEmpty, kind.utf8.count <= 32, !sid.isEmpty, sid.utf8.count <= 256,
              kind.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              sid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        return "\(kind):\(sid)"
    }

    static func key(for task: AgentTaskItem) -> String? {
        let kind = task.agentKind.isEmpty ? (task.approvalSession?.client.rawValue ?? "") : task.agentKind
        return key(agentKind: kind, sessionId: task.sessionId)
    }
}

struct PinnedSessionEntry: Codable, Equatable {
    let key: String
    var sessionId: String
    var agentKind: String
    var channel: String
    var modelName: String
    var reasoningEffort: String
    var tabLabel: String
    var title: String
    var detail: String
    var terminalApp: String?
    var pinnedAt: TimeInterval

    init(task: AgentTaskItem, key: String, pinnedAt: TimeInterval) {
        self.key = key
        sessionId = task.sessionId
        agentKind = task.agentKind.isEmpty ? (task.approvalSession?.client.rawValue ?? "") : task.agentKind
        channel = task.channel.rawValue
        modelName = task.modelName
        reasoningEffort = task.reasoningEffort
        tabLabel = task.tabLabel
        title = task.title
        detail = task.detail
        terminalApp = task.terminalApp?.rawValue
        self.pinnedAt = pinnedAt
    }

    mutating func update(from task: AgentTaskItem) {
        sessionId = task.sessionId
        agentKind = task.agentKind.isEmpty ? (task.approvalSession?.client.rawValue ?? agentKind) : task.agentKind
        channel = task.channel.rawValue
        modelName = task.modelName
        reasoningEffort = task.reasoningEffort
        tabLabel = task.tabLabel
        title = task.title
        detail = task.detail
        terminalApp = task.terminalApp?.rawValue
    }

    func archivedTask() -> AgentTaskItem? {
        guard let channel = AgentChannel(rawValue: channel) else { return nil }
        let originalTab = tabLabel.components(separatedBy: " · ").first {
            $0.hasPrefix("Tab ") || $0.hasPrefix("原 Tab ")
        }?.replacingOccurrences(of: "原 Tab ", with: "Tab ")
        let archivedLabel = originalTab.map { "已归档 · 原 \($0)" }
            ?? (tabLabel.hasPrefix("已归档 · ") ? tabLabel : "已归档 · 原 \(tabLabel)")
        return AgentTaskItem(
            id: "pinned-\(key)",
            sessionId: sessionId,
            channel: channel,
            modelName: modelName,
            reasoningEffort: reasoningEffort,
            tabLabel: archivedLabel,
            title: title,
            detail: "已结束 · 置顶保留",
            state: .done,
            terminalApp: terminalApp.flatMap(TerminalApp.init(rawValue:)),
            terminalTargetId: nil,
            orphanPid: nil,
            approvalSession: nil,
            agentKind: agentKind
        )
    }
}

/// Shared, durable pin order for the native panel, browser and Android WebView.
/// Only display metadata is stored; credentials, approvals and transcripts are never persisted here.
final class PinnedSessionsStore: @unchecked Sendable {
    static let shared = PinnedSessionsStore(fileURL: defaultFileURL())

    private let fileURL: URL
    private let lock = NSLock()
    private var entries: [PinnedSessionEntry]

    init(fileURL: URL) {
        self.fileURL = fileURL
        let decoded = (try? Data(contentsOf: fileURL)).flatMap {
            try? JSONDecoder().decode([PinnedSessionEntry].self, from: $0)
        } ?? []
        var seen = Set<String>()
        entries = decoded.filter { entry in
            SessionPinning.key(agentKind: entry.agentKind, sessionId: entry.sessionId) == entry.key
                && seen.insert(entry.key).inserted
        }.sorted { lhs, rhs in
            lhs.pinnedAt == rhs.pinnedAt ? lhs.key < rhs.key : lhs.pinnedAt < rhs.pinnedAt
        }
    }

    private static func defaultFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentTaskObserver/pinned-sessions.json")
    }

    func isPinned(_ task: AgentTaskItem) -> Bool {
        guard let key = SessionPinning.key(for: task) else { return false }
        return isPinned(key: key)
    }

    func isPinned(key: String) -> Bool {
        lock.withLock { entries.contains { $0.key == key } }
    }

    func keys() -> Set<String> {
        lock.withLock { Set(entries.map(\.key)) }
    }

    @discardableResult
    func unpin(key: String) -> Bool {
        lock.withLock {
            let updated = entries.filter { $0.key != key }
            guard saveLocked(updated) else { return false }
            entries = updated
            return true
        }
    }

    func pinOrder(for task: AgentTaskItem) -> TimeInterval? {
        guard let key = SessionPinning.key(for: task) else { return nil }
        return lock.withLock { entries.first { $0.key == key }?.pinnedAt }
    }

    @discardableResult
    func setPinned(_ task: AgentTaskItem, _ pinned: Bool) -> (pinned: Bool, saved: Bool) {
        guard let key = SessionPinning.key(for: task) else { return (pinned: pinned, saved: false) }
        return lock.withLock {
            var updated = entries
            if pinned {
                if let index = updated.firstIndex(where: { $0.key == key }) {
                    updated[index].update(from: task)
                } else {
                    updated.append(PinnedSessionEntry(task: task, key: key, pinnedAt: Date().timeIntervalSince1970))
                }
            } else {
                updated.removeAll { $0.key == key }
            }
            guard saveLocked(updated) else { return (pinned: pinned, saved: false) }
            entries = updated
            return (pinned: pinned, saved: true)
        }
    }

    @discardableResult
    func toggle(_ task: AgentTaskItem) -> (pinned: Bool, saved: Bool) {
        setPinned(task, !isPinned(task))
    }

    /// Updates live pin metadata, retains ended pinned sessions, and performs a stable pinned-first sort.
    func merging(_ tasks: [AgentTaskItem]) -> [AgentTaskItem] {
        lock.withLock {
            var liveByKey: [String: AgentTaskItem] = [:]
            for task in tasks where !task.id.hasPrefix("pinned-") {
                guard let key = SessionPinning.key(for: task) else { continue }
                liveByKey[key] = task
            }
            let before = entries
            for index in entries.indices {
                if let live = liveByKey[entries[index].key] {
                    entries[index].update(from: live)
                }
            }
            if entries != before { _ = saveLocked(entries) }

            let pinRanks = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.key, $0.offset) })
            var combined = tasks.filter { task in
                !task.id.hasPrefix("pinned-") || SessionPinning.key(for: task).map({ pinRanks[$0] != nil }) == true
            }
            let present = Set(combined.compactMap { SessionPinning.key(for: $0) })
            combined.append(contentsOf: entries.filter { !present.contains($0.key) }.compactMap { $0.archivedTask() })

            let stateOrder: [TaskRunState: Int] = [.waiting: 0, .failed: 1, .running: 2, .done: 3]
            return combined.enumerated().sorted { lhs, rhs in
                let leftHasApproval = !lhs.element.approvals.isEmpty
                let rightHasApproval = !rhs.element.approvals.isEmpty
                if leftHasApproval != rightHasApproval { return leftHasApproval }
                let leftKey = SessionPinning.key(for: lhs.element)
                let rightKey = SessionPinning.key(for: rhs.element)
                let leftRank = leftKey.flatMap { pinRanks[$0] }
                let rightRank = rightKey.flatMap { pinRanks[$0] }
                switch (leftRank, rightRank) {
                case let (l?, r?):
                    // Within pinned sessions, urgent/active states float ahead of idle/archived ones,
                    // keeping pin order as the stable tiebreaker.
                    let leftState = stateOrder[lhs.element.displayedState, default: 9]
                    let rightState = stateOrder[rhs.element.displayedState, default: 9]
                    if leftState != rightState { return leftState < rightState }
                    let leftArchived = lhs.element.id.hasPrefix("pinned-") ? 1 : 0
                    let rightArchived = rhs.element.id.hasPrefix("pinned-") ? 1 : 0
                    if leftArchived != rightArchived { return leftArchived < rightArchived }
                    return l == r ? lhs.offset < rhs.offset : l < r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return lhs.offset < rhs.offset
                }
            }.map(\.element)
        }
    }

    private func saveLocked(_ updated: [PinnedSessionEntry]) -> Bool {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(updated)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }
}

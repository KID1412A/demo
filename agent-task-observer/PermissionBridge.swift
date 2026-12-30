import CryptoKit
import Darwin
import Foundation
import OSLog
import Security

struct ApprovalSession: Hashable, Codable {
    enum Client: String, Codable { case claude, codex, opencode, pi }
    let client: Client
    let id: String

    static func openCode(_ sessionID: String, pid: pid_t) -> Self {
        Self(client: .opencode, id: "\(pid):\(sessionID)")
    }

    static func pi(_ sessionID: String, pid: pid_t) -> Self {
        Self(client: .pi, id: "\(pid):\(sessionID)")
    }
}

struct ApprovalDetailsReference: Equatable, Codable {
    let bytes: Int
    let sha256: String
}

struct PendingApproval: Identifiable, Equatable, Codable {
    let id: UUID
    let session: ApprovalSession
    let cwd: String
    let tool: String
    var details: String
    let createdAt: Date
    let suggestionsData: Data?
    let allowSimilarSummary: String?
    var terminalOnly = false
    var detailsReference: ApprovalDetailsReference? = nil

    var canAllowSimilar: Bool { !terminalOnly && suggestionsData != nil }
}

enum ApprovalChoice: String {
    case allow, allowSimilar, deny, terminal
}

// Command hook and panel run the same signed application binary. Authorization is
// returned only on the connection that delivered the request, never via files.
final class PermissionBridge: @unchecked Sendable {
    static let live = PermissionBridge(root: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/com.local.AgentTaskObserver.approvals", isDirectory: true))
    private let root: URL
    private var socketPath: String { root.appendingPathComponent("panel.sock").path }
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var pendingChanged: (@Sendable () -> Void)?
    private var refreshSessions: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
    private var sessions: Set<ApprovalSession> = []
    private var connections = 0
    private var connectionGeneration: UInt64 = 0

    // A request that arrives and completes between two screen reads also
    // cancels recovery. Never hold the approval lock while operating a TUI.
    var quietGeneration: UInt64? {
        lock.withLock { listener != nil && pending.isEmpty && connections == 0 ? connectionGeneration : nil }
    }

    func recoveryLease() -> Int32? {
        guard Self.isPrivateDirectory(root) else { return nil }
        let fd = open(root.appendingPathComponent("switch.lock").path,
                      O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        // Shared with Hooks, exclusive against a deployment.
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }
    private var instances: [ApprovalSession: Set<String>] = [:]
    private var pending: [UUID: (request: PendingApproval, fd: Int32, original: Set<String>?)] = [:]
    private static let inlineLimit = 16 * 1024
    private static let maxPayload = 4 * 1024 * 1024
    private static let maxFrame = 128 * 1024
    private static let diagnostics = Logger(subsystem: "com.local.AgentTaskObserver", category: "ApprovalDiagnostics")

    // Only fixed stage names and ephemeral request IDs; never log the request payload.
    static func diagnose(_ stage: String, requestID: UUID? = nil) {
        diagnostics.notice("\(stage, privacy: .public) request=\(requestID?.uuidString ?? "-", privacy: .public)")
    }

    init(root: URL) { self.root = root }

    func start(onPendingChange: @escaping @Sendable () -> Void,
               onMissingSession: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        lock.withLock {
            guard pendingChanged == nil else { return }
            pendingChanged = onPendingChange
            refreshSessions = onMissingSession
            bindListener(recovering: false)
        }
    }

    // Called under lock. Reuse the dashboard scan instead of creating a second timer.
    private func repairListenerIfNeeded() {
        guard pendingChanged != nil else { return }
        var entry = stat()
        guard lstat(socketPath, &entry) != 0, errno == ENOENT else { return }
        if let old = listener {
            listener = nil
            connectionGeneration &+= 1
            Self.diagnose("panel_socket_missing")
            old.cancel() // Accepted requests keep their own descriptors and decisions.
        } else {
            bindListener(recovering: true)
        }
    }

    private func bindListener(recovering: Bool) {
        guard listener == nil else { return }
        // PermissionBridge starts before the Web server, including on a fresh HOME.
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            Self.diagnose("panel_directory_unavailable")
            return
        }
        var attributes = stat()
        let typeMask = mode_t(S_IFMT)
        let directoryMask = typeMask | mode_t(0o777)
        let privateDirectory = mode_t(S_IFDIR) | mode_t(0o700)
        guard lstat(root.path, &attributes) == 0, attributes.st_uid == geteuid(),
              (attributes.st_mode & directoryMask) == privateDirectory else { return }
        let lease = recovering ? recoveryLease() : nil
        if recovering && lease == nil { return }
        defer { if let lease { close(lease) } }
        let ownership = open(root.appendingPathComponent("panel.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard ownership >= 0 else { return }
        guard flock(ownership, LOCK_EX | LOCK_NB) == 0 else { close(ownership); return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(ownership); return }
        if lstat(socketPath, &attributes) == 0 {
            guard !recovering, (attributes.st_mode & typeMask) == mode_t(S_IFSOCK),
                  attributes.st_uid == geteuid(), unlink(socketPath) == 0 else {
                close(fd)
                close(ownership)
                return
            }
        }
        guard withSocketAddress({ bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) != -1, lstat(socketPath, &attributes) == 0 else {
            close(fd)
            close(ownership)
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.acceptConnections(on: fd) }
        let device = attributes.st_dev, inode = attributes.st_ino
        source.setCancelHandler { [weak self, socketPath] in
            close(fd)
            // Never remove a replacement listener, even if the entire cache directory changed.
            var current = stat()
            if lstat(socketPath, &current) == 0, current.st_dev == device, current.st_ino == inode,
               current.st_mode & S_IFMT == S_IFSOCK {
                unlink(socketPath)
            }
            close(ownership)
            if let self {
                self.lock.withLock {
                    if self.listener == nil { self.bindListener(recovering: true) }
                }
            }
        }
        listener = source
        source.resume()
        Self.diagnose("panel_listening")
    }

    deinit { listener?.cancel() }

    // Session-only injection is for the isolated socket tests.
    func publishSessions(_ sessions: Set<ApprovalSession>) {
        lock.withLock { self.sessions = sessions; instances = [:] }
    }

    static func routes(_ tasks: [AgentTaskItem]) -> [ApprovalSession: Set<String>] {
        let valid = DataCollector.uniqueApprovalSessions(in: tasks)
        var result: [ApprovalSession: Set<String>] = [:]
        for task in tasks {
            if let session = task.approvalSession, valid.contains(session) {
                result[session, default: []].insert(task.id)
            }
        }
        return result
    }

    func publishTasks(_ tasks: [AgentTaskItem]) {
        let next = Self.routes(tasks)
        lock.withLock {
            instances = next
            sessions = Set(next.keys)
            repairListenerIfNeeded()
        }
    }

    // The original connection owns the decision. A second view of that same
    // thread is legitimate, but a completely replaced set of views is not.
    private func stillCurrent(_ session: ApprovalSession, _ original: Set<String>?) -> Bool {
        guard sessions.contains(session) else { return false }
        guard let original else { return instances[session] == nil }
        return instances[session].map { !$0.isDisjoint(with: original) } ?? false
    }

    func pendingRequests() -> [PendingApproval] {
        lock.withLock {
            pending.values.filter { stillCurrent($0.request.session, $0.original) }.map(\.request)
                .sorted { $0.createdAt < $1.createdAt }
        }
    }

    @discardableResult
    func submit(_ choice: ApprovalChoice, for request: PendingApproval) -> Bool {
        if request.terminalOnly, choice != .terminal && choice != .deny { return false }
        if choice == .allowSimilar, !request.canAllowSimilar { return false }
        if let reference = request.detailsReference,
           Self.loadLargeRequest(root: root, id: request.id, reference: reference) == nil {
            Self.diagnose("panel_large_request_changed", requestID: request.id)
            return false
        }
        if let expected = lock.withLock({ pending[request.id]?.original }) {
            let stillValid: Bool
            if request.session.client == .pi {
                stillValid = DataCollector.verifyLivePiBinding(expectedIDs: expected, session: request.session)
            } else {
                let actual = Self.routes(DataCollector.collect(detailed: false).tasks)
                stillValid = actual[request.session].map { !$0.isDisjoint(with: expected) } ?? false
            }
            guard stillValid else {
                Self.diagnose("panel_binding_changed", requestID: request.id)
                return false
            }
        }
        return lock.withLock {
            guard let current = pending[request.id], current.request == request,
                  stillCurrent(request.session, current.original) else {
                Self.diagnose("panel_decision_no_longer_valid", requestID: request.id)
                return false
            }
            pending.removeValue(forKey: request.id)
            let sent = Self.writeFrame(Data(choice.rawValue.utf8), to: current.fd)
            Self.diagnose(sent ? "panel_decision_sent" : "panel_decision_write_failed", requestID: request.id)
            return sent
        }
    }

    // The probe traverses the same socket, frame codec and mutual signature checks
    // as a Hook, without registering an approval or accepting any user action.
    func checkPanel(pid: pid_t) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        Self.configure(fd: fd, timeout: 2)
        let nonce = UUID().uuidString
        guard withSocketAddress({ connect(fd, $0, $1) }) == 0,
              Self.isSameSignedBinary(fd), Self.writeFrame(Data("check:\(nonce)".utf8), to: fd),
              let reply = Self.readFrame(from: fd, limit: 96) else { return false }
        return reply == Data("ready:\(pid):\(nonce)".utf8)
    }

    func runHook(client: ApprovalSession.Client,
                 titleHook: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/hooks/title-status.sh")) {
        let parent = getppid()
        Self.diagnose("hook_started_\(client.rawValue)")
        guard let data = try? FileHandle.standardInput.read(upToCount: Self.maxPayload + 1) else { return }
        guard data.count <= Self.maxPayload else {
            Self.diagnose("hook_payload_too_large")
            Self.writeDenial(client: client)
            return
        }
        guard var request = Self.makeRequest(data, client: client) else {
            Self.diagnose("hook_invalid_input")
            return
        }
        // Hold the shared lease through the reply, including requests hidden by filters.
        // A deployment holds the exclusive lease from preflight through health/rollback.
        guard Self.isPrivateDirectory(root) else { return }
        let lease = open(root.appendingPathComponent("switch.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard lease >= 0 else { Self.writeDenial(client: client); return }
        defer { close(lease) }
        guard flock(lease, LOCK_SH | LOCK_NB) == 0 else {
            Self.diagnose("hook_switch_in_progress", requestID: request.id)
            Self.writeDenial(client: client)
            return
        }
        var largeRequestID: UUID?
        if data.count > Self.inlineLimit {
            guard let reference = Self.storeLargeRequest(data, root: root, id: request.id) else {
                Self.diagnose("hook_large_request_store_failed", requestID: request.id)
                Self.writeDenial(client: client)
                return
            }
            request.detailsReference = reference
            request.details = ""
            largeRequestID = request.id
        }
        defer {
            if let largeRequestID { Self.removeLargeRequest(root: root, id: largeRequestID) }
        }
        guard let payload = try? JSONEncoder().encode(request), payload.count < Self.maxFrame else {
            Self.diagnose("hook_invalid_input")
            Self.writeDenial(client: client)
            return
        }
        let id = request.id
        Self.diagnose("hook_request_ready", requestID: id)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { Self.diagnose("hook_socket_failed", requestID: id); return }
        defer { close(fd) }
        Self.configure(fd: fd, timeout: 2)
        guard withSocketAddress({ connect(fd, $0, $1) }) == 0 else {
            Self.diagnose("hook_connect_failed", requestID: id)
            return
        }
        guard Self.isSameSignedBinary(fd) else { Self.diagnose("hook_peer_rejected", requestID: id); return }
        guard Self.writeFrame(payload, to: fd) else { Self.diagnose("hook_write_failed", requestID: id); return }
        // No deadline for a human decision. A partial reply must not block the Pi helper forever.
        Self.configure(fd: fd, timeout: client == .pi ? 2 : 0)
        Self.diagnose("hook_request_sent", requestID: id)
        if client == .pi {
            // A killed Pi cannot abort its helper. Do not leave an orphaned approval.
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var lastPulse = DispatchTime.now()
            while true {
                guard parent > 1, getppid() == parent else {
                    Self.diagnose("hook_parent_exited", requestID: id)
                    return
                }
                let ready = poll(&event, 1, 1000)
                if ready > 0 {
                    // A pulse is one NUL, never part of the newline-terminated decision.
                    // Consume just that byte, even if the decision arrived in the same packet.
                    var byte: UInt8 = 0
                    guard recv(fd, &byte, 1, MSG_PEEK) == 1 else { return }
                    if byte != 0 { break }
                    guard recv(fd, &byte, 1, 0) == 1 else { return }
                    lastPulse = .now()
                } else if ready < 0 && errno != EINTR {
                    Self.diagnose("hook_poll_failed", requestID: id)
                    return
                } else if DispatchTime.now() >= lastPulse + .seconds(10) {
                    // Invalidate this connection before asking the user in their own TUI.
                    // Never synthesize an allow, and never keep two decision paths open.
                    shutdown(fd, SHUT_RDWR)
                    Self.diagnose("hook_panel_unresponsive", requestID: id)
                    FileHandle.standardOutput.write(Data(ApprovalChoice.terminal.rawValue.utf8))
                    return
                }
            }
        }
        guard let result = Self.readFrame(from: fd, limit: 16),
              let choice = ApprovalChoice(rawValue: String(decoding: result, as: UTF8.self)) else {
            Self.diagnose("hook_no_valid_reply", requestID: id)
            return
        }
        guard let decision = Self.hookOutput(for: choice, request: request) else {
            Self.diagnose("hook_no_decision_output", requestID: id)
            return
        }
        FileHandle.standardOutput.write(decision)
        Self.diagnose("hook_decision_output", requestID: id)
        if client == .codex {
            Self.notifyTitleHook(titleHook, input: data, requestID: id)
        }
    }

    // Pass the original request privately for matching. Never forward a decision or wait for the terminal.
    private static func notifyTitleHook(_ url: URL, input: Data, requestID: UUID) {
        let process = Process()
        process.executableURL = url
        process.arguments = ["resolved"]
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let writer = pipe.fileHandleForWriting
        defer { writer.closeFile() }
        do {
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                diagnose("hook_title_pipe_failed", requestID: requestID)
                return
            }
            try process.run()
            try writer.write(contentsOf: input)
            diagnose("hook_title_notified", requestID: requestID)
        } catch {
            diagnose("hook_title_notify_failed", requestID: requestID)
        }
    }

    private func acceptConnections(on fd: Int32) {
        while true {
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { return }
            let accepted = lock.withLock {
                connectionGeneration &+= 1
                guard connections < 16 else { return false }
                connections += 1
                return true
            }
            guard accepted else {
                Self.diagnose("panel_connection_limit")
                close(connection)
                continue
            }
            DispatchQueue.global(qos: .utility).async { [self] in
                defer {
                    close(connection)
                    lock.withLock { connections -= 1 }
                }
                handleConnection(connection)
            }
        }
    }

    private func handleConnection(_ fd: Int32) {
        Self.configure(fd: fd, timeout: 2)
        guard Self.isSameSignedBinary(fd) else { Self.diagnose("panel_peer_rejected"); return }
        guard let data = Self.readFrame(from: fd, limit: Self.maxFrame) else { return }
        if data.starts(with: "check:".utf8) {
            let nonce = String(decoding: data.dropFirst(6), as: UTF8.self)
            guard UUID(uuidString: nonce) != nil else { return }
            let state = lock.withLock { pending.isEmpty ? "ready" : "busy" }
            _ = Self.writeFrame(Data("\(state):\(getpid()):\(nonce)".utf8), to: fd)
            return
        }
        guard var request = try? JSONDecoder().decode(PendingApproval.self, from: data) else {
            Self.diagnose("panel_invalid_frame")
            return
        }
        let id = request.id
        let hasLargeRequest = request.detailsReference != nil
        defer {
            if hasLargeRequest { Self.removeLargeRequest(root: root, id: id) }
        }
        if let reference = request.detailsReference {
            guard let raw = Self.loadLargeRequest(root: root, id: id, reference: reference),
                  let details = Self.detailsText(from: raw) else {
                Self.diagnose("panel_large_request_invalid", requestID: id)
                return
            }
            request.details = details
        }
        // A new terminal may send its first request between polls. Wait only on this connection's worker.
        // For an already-bound Pi session whose live process & runtime file still match, skip the full iTerm scan.
        let (knownSession, expectedInstances) = lock.withLock {
            (sessions.contains(request.session), instances[request.session])
        }
        let fastVerifiedPi = knownSession && request.session.client == .pi && expectedInstances.map {
            DataCollector.verifyLivePiBinding(expectedIDs: $0, session: request.session)
        } == true
        if !fastVerifiedPi, lock.withLock({ !sessions.contains(request.session) || instances[request.session] != nil }), let refreshSessions {
            let refreshed = DispatchSemaphore(value: 0)
            refreshSessions { refreshed.signal() }
            guard refreshed.wait(timeout: .now() + 3) == .success else {
                Self.diagnose("panel_session_refresh_timeout", requestID: id)
                return
            }
        }
        let rejection: String? = lock.withLock {
            guard sessions.contains(request.session) else { return "panel_no_unique_session" }
            guard pending[id] == nil else { return "panel_duplicate_request" }
            pending[id] = (request, fd, instances[request.session])
            return nil
        }
        if let rejection { Self.diagnose(rejection, requestID: id); return }
        Self.diagnose("panel_matched", requestID: id)
        pendingChanged?()
        defer {
            lock.withLock { if pending[id]?.fd == fd { pending.removeValue(forKey: id) } }
            pendingChanged?()
        }
        let isPi = request.session.client == .pi
        var nextPulse = DispatchTime.now() + .seconds(1)
        while true {
            let exitStage: String? = lock.withLock {
                guard pending[id]?.fd == fd else { return "panel_request_handled" }
                // A missing scan hides the request and disables submit(). Keep
                // the original connection until identity changes or the peer leaves.
                if sessions.contains(request.session), !stillCurrent(request.session, pending[id]?.original) {
                    return "panel_binding_changed"
                }
                return nil
            }
            if let exitStage { Self.diagnose(exitStage, requestID: id); return }
            if isPi && DispatchTime.now() >= nextPulse {
                nextPulse = .now() + .seconds(1)
                // A socket worker alone does not prove the panel can still process a click.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        guard let live = self.pending[id], live.fd == fd,
                              self.sessions.contains(live.request.session) else { return }
                        var byte: UInt8 = 0
                        _ = send(fd, &byte, 1, MSG_DONTWAIT)
                    }
                }
            }
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // Readability means the hook disconnected or sent unexpected input.
            // Neither can authorize a tool.
            let result = poll(&event, 1, 150)
            if result < 0 && errno == EINTR { continue }
            if result != 0 {
                let stage = lock.withLock {
                    pending[id]?.fd != fd ? "panel_request_handled"
                        : result < 0 ? "panel_poll_failed" : "panel_reply_channel_closed_or_readable"
                }
                Self.diagnose(stage, requestID: id)
                return
            }
        }
    }

    private static func writeDenial(client: ApprovalSession.Client) {
        let output: Data
        switch client {
        case .pi:
            output = Data("deny".utf8)
        case .opencode:
            output = Data("reject".utf8)
        case .claude, .codex:
            output = (try? JSONSerialization.data(withJSONObject: [
                "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "deny"]],
            ])) ?? Data()
        }
        FileHandle.standardOutput.write(output)
    }

    private static func detailsText(from data: Data) -> String? {
        guard let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arguments = input["tool_input"] as? [String: Any], !arguments.isEmpty,
              let details = try? JSONSerialization.data(withJSONObject: arguments,
                                                         options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: details, encoding: .utf8) else { return nil }
        return visibleText(text)
    }

    private static func isPrivateDirectory(_ url: URL) -> Bool {
        var attributes = stat()
        let typeMask = mode_t(S_IFMT)
        return lstat(url.path, &attributes) == 0 && attributes.st_uid == geteuid()
            && (attributes.st_mode & typeMask) == mode_t(S_IFDIR)
            && (attributes.st_mode & 0o777) == 0o700
    }

    private static func requestsDirectory(root: URL) -> URL? {
        let manager = FileManager.default
        try? manager.createDirectory(at: root, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        let directory = root.appendingPathComponent("requests", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                     attributes: [.posixPermissions: 0o700])
        return isPrivateDirectory(root) && isPrivateDirectory(directory) ? directory : nil
    }

    static func largeRequestURL(root: URL, id: UUID) -> URL {
        root.appendingPathComponent("requests", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).json")
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func storeLargeRequest(_ data: Data, root: URL, id: UUID) -> ApprovalDetailsReference? {
        guard requestsDirectory(root: root) != nil else { return nil }
        let url = largeRequestURL(root: root, id: id)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let written = data.withUnsafeBytes { bytes -> Bool in
            guard let base = bytes.baseAddress else { return false }
            var total = 0
            while total < bytes.count {
                let count = write(fd, base + total, bytes.count - total)
                guard count > 0 else { return false }
                total += count
            }
            return true
        }
        close(fd)
        guard written else {
            unlink(url.path)
            return nil
        }
        return ApprovalDetailsReference(bytes: data.count, sha256: sha256(data))
    }

    private static func loadLargeRequest(root: URL, id: UUID,
                                         reference: ApprovalDetailsReference) -> Data? {
        guard reference.bytes > inlineLimit, reference.bytes <= maxPayload,
              reference.sha256.count == 64,
              reference.sha256.allSatisfy({ $0.isHexDigit }) else { return nil }
        let url = largeRequestURL(root: root, id: id)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0,
              (attributes.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              attributes.st_uid == geteuid(), attributes.st_nlink == 1,
              attributes.st_size == off_t(reference.bytes) else {
            close(fd)
            return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.readToEnd(), data.count == reference.bytes,
              sha256(data) == reference.sha256.lowercased() else { return nil }
        return data
    }

    private static func removeLargeRequest(root: URL, id: UUID) {
        unlink(largeRequestURL(root: root, id: id).path)
    }

    // The panel only offers the scoped option; Pi revalidates the grant on every call.
    private static func piSuggestion(_ value: Any?, tool: String, operation: String) -> Bool {
        guard let value else { return true }
        guard let list = value as? [[String: Any]], list.count == 1, let entry = list.first,
              entry["type"] as? String == "addRules", entry["behavior"] as? String == "allow",
              let rules = entry["rules"] as? [[String: Any]], rules.count == 1, let rule = rules.first,
              rule["toolName"] as? String == tool, let content = rule["ruleContent"] as? String,
              content.hasPrefix("本任务同目标 ") else { return false }
        let target = String(content.dropFirst("本任务同目标 ".count))
        if tool == "edit" || tool == "write" { return target.hasPrefix("/") }
        guard let data = operation.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        if tool == "bash" {
            let builds = ["mvn test","mvn compile","./mvnw test","./mvnw compile","gradle test","./gradlew test",
                          "npm test","npm run build","node --test","swift test","swift build","go test ./...","cargo test","cargo build"]
            if builds.contains(target) && args["command"] as? String == target { return true }
            if target.hasPrefix("只读查询 /") {
                let dir = String(target.dropFirst("只读查询 ".count))
                let allowedPrefixes = ["/Users/", "/private/tmp/", "/opt/homebrew", "/usr/local"]
                guard dir.count > 1, !dir.split(separator: "/").contains(".."),
                      allowedPrefixes.contains(where: { dir == $0 || dir.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }),
                      let cmd = args["command"] as? String, !cmd.isEmpty,
                      !cmd.contains("\n"), !cmd.contains("\r") else { return false }
                let sensitive = #"(?:^|/)(?:Library|keychains?|credentials?|secrets?|tokens?|passwords?|id_rsa|id_ed25519|auth\.json|\.env|\.ssh|\.aws|\.gnupg|\.netrc|\.npmrc|\.pypirc)(?:[./]|$)"#
                return dir.range(of: sensitive, options: [.regularExpression, .caseInsensitive]) == nil
            }
            return false
        }
        guard ["grep","find"].contains(tool),
              target.range(of: #"/\.agents/skills/[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
              target.hasPrefix("/"), let path = args["path"] as? String else { return false }
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded == target || expanded.hasPrefix(target + "/"),
              !expanded.split(separator: "/").contains("..") else { return false }
        if let limit = args["limit"] { return (1...1000).contains(limit as? Int ?? 0) }
        return true
    }

    static func makeRequest(_ data: Data, client: ApprovalSession.Client, now: Date = Date()) -> PendingApproval? {
        guard data.count <= maxPayload,
              let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              input["hook_event_name"] as? String == "PermissionRequest",
              let sid = input["session_id"] as? String, !sid.isEmpty,
              let cwd = input["cwd"] as? String, !cwd.isEmpty,
              let tool = input["tool_name"] as? String, !tool.isEmpty,
              let arguments = input["tool_input"] as? [String: Any], !arguments.isEmpty,
              let details = try? JSONSerialization.data(withJSONObject: arguments,
                                                         options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: details, encoding: .utf8) else { return nil }
        let session: ApprovalSession
        if client == .opencode {
            // Only the TUI process that launched this helper can receive its decision.
            guard sid.hasPrefix("ses_"), (arguments["requestID"] as? String)?.hasPrefix("per_") == true,
                  (arguments["sessionID"] as? String)?.hasPrefix("ses_") == true,
                  arguments["resources"] is [String], input["permission_suggestions"] == nil else { return nil }
            session = .openCode(sid, pid: getppid())
        } else if client == .pi {
            guard sid.utf8.count <= 256, sid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
                  let risk = arguments["risk"] as? String, !risk.isEmpty,
                  let operation = arguments["operation"] as? String, !operation.isEmpty,
                  piSuggestion(input["permission_suggestions"], tool: tool, operation: operation) else { return nil }
            // Match the runtime file published by this exact Pi process.
            session = .pi(sid, pid: getppid())
        } else {
            session = ApprovalSession(client: client, id: sid)
        }
        let rawSuggestions = (input["permission_suggestions"] as? [Any]).flatMap { $0.isEmpty ? nil : $0 }
        let suggestionsData = rawSuggestions.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let summary = rawSuggestions.flatMap { summarizeSuggestions($0) }
        return PendingApproval(id: UUID(), session: session,
                               cwd: visibleText(cwd), tool: visibleText(tool), details: visibleText(text),
                               createdAt: now,
                               suggestionsData: suggestionsData, allowSimilarSummary: summary,
                               terminalOnly: client == .pi && input["terminal_only"] as? Bool == true)
    }

    private static func summarizeSuggestions(_ suggestions: [Any]) -> String? {
        var parts: [String] = []
        for entry in suggestions {
            guard let dict = entry as? [String: Any] else { continue }
            if let rules = dict["rules"] as? [[String: Any]] {
                for rule in rules {
                    guard let tool = rule["toolName"] as? String, !tool.isEmpty else { continue }
                    if let content = rule["ruleContent"] as? String, !content.isEmpty {
                        parts.append("\(tool)(\(content))")
                    } else {
                        parts.append(tool)
                    }
                }
            } else if let dirs = dict["directories"] as? [String], !dirs.isEmpty {
                parts.append("目录:\(dirs.joined(separator: ", "))")
            } else if let mode = dict["mode"] as? String, !mode.isEmpty {
                parts.append("模式:\(mode)")
            }
        }
        guard !parts.isEmpty else { return nil }
        return visibleText(parts.joined(separator: "、"))
    }

    private static func visibleText(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .format, .lineSeparator, .paragraphSeparator:
                return String(format: "\\u{%X}", scalar.value)
            case .control where scalar != "\n":
                return String(format: "\\u{%X}", scalar.value)
            default:
                return String(scalar)
            }
        }.joined()
    }

    static func hookOutput(for choice: ApprovalChoice, request: PendingApproval) -> Data? {
        guard choice != .terminal || request.session.client == .pi else { return nil }
        if request.session.client == .opencode {
            guard choice == .allow || choice == .deny else { return nil }
            return Data((choice == .allow ? "once" : "reject").utf8)
        }
        if request.session.client == .pi {
            guard !request.terminalOnly || choice == .terminal || choice == .deny else { return nil }
            guard choice != .allowSimilar || request.canAllowSimilar else { return nil }
            return Data(choice.rawValue.utf8)
        }
        var decision: [String: Any] = ["behavior": choice == .deny ? "deny" : "allow"]
        if choice == .allowSimilar, let data = request.suggestionsData,
           let suggestions = try? JSONSerialization.jsonObject(with: data) as? [Any], !suggestions.isEmpty {
            decision["updatedPermissions"] = suggestions
        }
        return try? JSONSerialization.data(withJSONObject: [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision],
        ])
    }

    private func withSocketAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            path.withUnsafeBytes { buffer.copyBytes(from: $0) }
        }
        let length = socklen_t(2 + path.count)
        address.sun_len = UInt8(length)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    private static func configure(fd: Int32, timeout: Int) {
        var noPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout.size(ofValue: noPipe)))
        var interval = timeval(tv_sec: timeout, tv_usec: 0)
        let size = socklen_t(MemoryLayout.size(ofValue: interval))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, size)
        _ = fcntl(fd, F_SETFL, 0)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    private static func writeFrame(_ data: Data, to fd: Int32) -> Bool {
        var frame = data
        frame.append(10)
        return frame.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            var total = 0
            while total < bytes.count {
                let n = send(fd, base + total, bytes.count - total, 0)
                guard n > 0 else { return false }
                total += n
            }
            return true
        }
    }

    private static func readFrame(from fd: Int32, limit: Int) -> Data? {
        var frame = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while frame.count <= limit {
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            if let end = buffer[..<count].firstIndex(of: 10) {
                guard end == count - 1, frame.count + end <= limit else { return nil }
                frame.append(contentsOf: buffer[..<end])
                return frame
            }
            frame.append(contentsOf: buffer[..<count])
        }
        return nil
    }

    private static func isSameSignedBinary(_ fd: Int32) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { return false }
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        let flags = SecCSFlags(rawValue: 0)
        var peer: SecCode?
        var own: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, flags, &peer) == errSecSuccess,
              SecCodeCopySelf(flags, &own) == errSecSuccess, let peer, let own,
              SecCodeCheckValidity(peer, flags, nil) == errSecSuccess else { return false }
        let signing = SecCSFlags(rawValue: kSecCSSigningInformation)
        var peerStatic: SecStaticCode?
        var ownStatic: SecStaticCode?
        var peerInfo: CFDictionary?
        var ownInfo: CFDictionary?
        guard SecCodeCopyStaticCode(peer, flags, &peerStatic) == errSecSuccess, let peerStatic,
              SecCodeCopyStaticCode(own, flags, &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopySigningInformation(peerStatic, signing, &peerInfo) == errSecSuccess,
              SecCodeCopySigningInformation(ownStatic, signing, &ownInfo) == errSecSuccess,
              let peerHash = (peerInfo as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              let ownHash = (ownInfo as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return false }
        return ownHash == peerHash
    }
}

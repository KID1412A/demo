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

struct PendingApproval: Identifiable, Equatable, Codable {
    let id: UUID
    let session: ApprovalSession
    let cwd: String
    let tool: String
    let details: String
    let createdAt: Date
    let suggestionsData: Data?
    let allowSimilarSummary: String?
    var terminalOnly = false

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
    private var pending: [UUID: (request: PendingApproval, fd: Int32)] = [:]
    private static let maxInput = 16 * 1024
    private static let maxFrame = 128 * 1024
    private static let diagnostics = Logger(subsystem: "com.local.AgentTaskObserver", category: "ApprovalDiagnostics")

    // Only fixed stage names and ephemeral request IDs; never log the request payload.
    static func diagnose(_ stage: String, requestID: UUID? = nil) {
        diagnostics.notice("\(stage, privacy: .public) request=\(requestID?.uuidString ?? "-", privacy: .public)")
    }

    init(root: URL) { self.root = root }

    func start(onPendingChange: @escaping @Sendable () -> Void,
               onMissingSession: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        guard listener == nil,
              mkdir(root.path, 0o700) == 0 || errno == EEXIST else { return }
        var attributes = stat()
        let typeMask = mode_t(S_IFMT)
        let directoryMask = typeMask | mode_t(0o777)
        let privateDirectory = mode_t(S_IFDIR) | mode_t(0o700)
        guard lstat(root.path, &attributes) == 0, attributes.st_uid == geteuid(),
              (attributes.st_mode & directoryMask) == privateDirectory else { return }
        let ownership = open(root.appendingPathComponent("panel.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard ownership >= 0 else { return }
        guard flock(ownership, LOCK_EX | LOCK_NB) == 0 else { close(ownership); return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(ownership); return }
        if lstat(socketPath, &attributes) == 0, (attributes.st_mode & typeMask) == mode_t(S_IFSOCK) {
            unlink(socketPath)
        }
        guard withSocketAddress({ bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            close(fd)
            close(ownership)
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.acceptConnections(on: fd) }
        source.setCancelHandler { [socketPath] in
            close(fd)
            unlink(socketPath)
            close(ownership)
        }
        pendingChanged = onPendingChange
        refreshSessions = onMissingSession
        listener = source
        source.resume()
        Self.diagnose("panel_listening")
    }

    deinit { listener?.cancel() }

    func publishSessions(_ sessions: Set<ApprovalSession>) {
        lock.withLock { self.sessions = sessions }
    }

    func pendingRequests() -> [PendingApproval] {
        lock.withLock {
            pending.values.map(\.request).filter { sessions.contains($0.session) }
                .sorted { $0.createdAt < $1.createdAt }
        }
    }

    @discardableResult
    func submit(_ choice: ApprovalChoice, for request: PendingApproval) -> Bool {
        if request.terminalOnly, choice != .terminal && choice != .deny { return false }
        if choice == .allowSimilar, !request.canAllowSimilar { return false }
        return lock.withLock {
            guard sessions.contains(request.session),
                  let current = pending[request.id], current.request == request else {
                Self.diagnose("panel_decision_no_longer_valid", requestID: request.id)
                return false
            }
            pending.removeValue(forKey: request.id)
            let sent = Self.writeFrame(Data(choice.rawValue.utf8), to: current.fd)
            Self.diagnose(sent ? "panel_decision_sent" : "panel_decision_write_failed", requestID: request.id)
            return sent
        }
    }

    func runHook(client: ApprovalSession.Client,
                 titleHook: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/hooks/title-status.sh")) {
        let parent = getppid()
        Self.diagnose("hook_started_\(client.rawValue)")
        guard let data = try? FileHandle.standardInput.read(upToCount: Self.maxInput + 1),
              let request = Self.makeRequest(data, client: client),
              let payload = try? JSONEncoder().encode(request), payload.count < Self.maxFrame else {
            Self.diagnose("hook_invalid_input")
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
        // No decision deadline. Pi reconnects on EOF; only a user decision can hand off.
        Self.configure(fd: fd, timeout: 0)
        Self.diagnose("hook_request_sent", requestID: id)
        if client == .pi {
            // A killed Pi cannot abort its helper. Do not leave an orphaned approval.
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
                guard parent > 1, getppid() == parent else {
                    Self.diagnose("hook_parent_exited", requestID: id)
                    return
                }
                let ready = poll(&event, 1, 1000)
                if ready > 0 { break }
                if ready < 0 && errno != EINTR {
                    Self.diagnose("hook_poll_failed", requestID: id)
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
        guard let data = Self.readFrame(from: fd, limit: Self.maxFrame),
              let request = try? JSONDecoder().decode(PendingApproval.self, from: data) else {
            Self.diagnose("panel_invalid_frame")
            return
        }
        let id = request.id
        // A new terminal may send its first request between polls. Wait only on this connection's worker.
        if !lock.withLock({ sessions.contains(request.session) }), let refreshSessions {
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
            pending[id] = (request, fd)
            return nil
        }
        if let rejection { Self.diagnose(rejection, requestID: id); return }
        Self.diagnose("panel_matched", requestID: id)
        pendingChanged?()
        defer {
            lock.withLock { if pending[id]?.fd == fd { pending.removeValue(forKey: id) } }
            pendingChanged?()
        }
        while true {
            let exitStage: String? = lock.withLock {
                guard pending[id]?.fd == fd else { return "panel_request_handled" }
                // Pi's live hook owns the request. A missing scan hides it and
                // disables submit(), but does not end it or change its identity.
                if request.session.client != .pi && !sessions.contains(request.session) {
                    return "panel_session_lost"
                }
                return nil
            }
            if let exitStage { Self.diagnose(exitStage, requestID: id); return }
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

    static func makeRequest(_ data: Data, client: ApprovalSession.Client, now: Date = Date()) -> PendingApproval? {
        guard data.count <= maxInput,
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
                  input["permission_suggestions"] == nil || ["write", "edit"].contains(tool) else { return nil }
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

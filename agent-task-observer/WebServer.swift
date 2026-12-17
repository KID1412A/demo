import AppKit
import Darwin
import Foundation
import Network
import Security

enum WebAccessMode: String, CaseIterable {
    case privateLAN = "private"
    case publicTunnel = "public"
    case localOnly = "local"

    var label: String {
        switch self {
        case .privateLAN: return "私有模式（局域网 / VPN）"
        case .publicTunnel: return "公有模式（个人电脑 / Tailscale）"
        case .localOnly: return "仅本机 / USB"
        }
    }
}

final class WebServer: @unchecked Sendable {
    static let live = WebServer()
    static let defaultPort: UInt16 = 17865
    private static let modeKey = "AgentTaskObserver.webAccessMode"
    private static let publicHostKey = "AgentTaskObserver.publicBaseURL"

    private let queue = DispatchQueue(label: "com.local.AgentTaskObserver.webserver", qos: .userInitiated)
    private var listener: NWListener?
    private weak var model: ObserverModel?
    var onUpdateSleep: ((Bool, Bool, Int, Int) -> Void)?
    private(set) var port: UInt16 = WebServer.defaultPort
    private(set) var token: String = ""

    var mode: WebAccessMode {
        let raw = UserDefaults.standard.string(forKey: Self.modeKey) ?? WebAccessMode.privateLAN.rawValue
        return WebAccessMode(rawValue: raw) ?? .privateLAN
    }

    var publicBaseURL: String {
        get { UserDefaults.standard.string(forKey: Self.publicHostKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")), forKey: Self.publicHostKey) }
    }

    private init() {}

    func start(model: ObserverModel, port: UInt16 = WebServer.defaultPort) {
        self.model = model
        self.port = port
        self.token = Self.loadOrCreateToken()
        restartListener(for: mode)
    }

    func setMode(_ newMode: WebAccessMode) {
        UserDefaults.standard.set(newMode.rawValue, forKey: Self.modeKey)
        restartListener(for: newMode)
    }

    private func restartListener(for targetMode: WebAccessMode) {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                guard let nwPort = NWEndpoint.Port(rawValue: self.port) else { return }
                let listener: NWListener
                if targetMode == .privateLAN {
                    listener = try NWListener(using: params, on: nwPort)
                } else {
                    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
                    listener = try NWListener(using: params)
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handle(connection: conn)
                }
                listener.start(queue: self.queue)
                self.listener = listener
            } catch {
                // Keep macOS panel unaffected if port is occupied.
            }
        }
    }

    func accessURL(for targetMode: WebAccessMode? = nil) -> String {
        switch targetMode ?? mode {
        case .privateLAN:
            let host = Self.lanIPAddress() ?? "127.0.0.1"
            return "http://\(host):\(port)/?token=\(token)"
        case .publicTunnel:
            let base = publicBaseURL
            if !base.isEmpty {
                return "\(base)/?token=\(token)"
            }
            return "http://127.0.0.1:\(port)/?token=\(token)"
        case .localOnly:
            return "http://127.0.0.1:\(port)/?token=\(token)"
        }
    }

    static func lanIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" { return ip }
                    if fallback == nil, name.hasPrefix("en") { fallback = ip }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    private static func loadOrCreateToken() -> String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.local.AgentTaskObserver.approvals", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("web.token")
        if let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 24 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        let fd = open(file.path, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            fresh.utf8CString.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress, buf.count > 1 {
                    _ = write(fd, base, buf.count - 1)
                }
            }
            close(fd)
        }
        return fresh
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > 256 * 1024 {
                self.sendResponse(conn, status: "413 Payload Too Large", contentType: "text/plain; charset=utf-8", body: Data("Too large".utf8))
                return
            }
            let sep = Data("\r\n\r\n".utf8)
            if let headerRange = acc.range(of: sep) {
                let headerText = String(decoding: acc[..<headerRange.lowerBound], as: UTF8.self)
                let bodyStart = headerRange.upperBound
                let contentLength = Self.parseContentLength(headerText)
                if acc.count - bodyStart >= contentLength {
                    let body = Data(acc[bodyStart..<(bodyStart + contentLength)])
                    self.route(conn: conn, headerText: headerText, body: body)
                    return
                }
            }
            if isComplete {
                conn.cancel()
            } else {
                self.receiveRequest(on: conn, buffer: acc)
            }
        }
    }

    private static func parseContentLength(_ headerText: String) -> Int {
        for line in headerText.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 && parts[0].lowercased() == "content-length" {
                return max(0, Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0)
            }
        }
        return 0
    }

    private func route(conn: NWConnection, headerText: String, body: Data) {
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else { conn.cancel(); return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0])
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 {
                headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }

        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let path = comps?.path ?? rawTarget
        let query = Dictionary(uniqueKeysWithValues: (comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })

        if method == "GET" && (path == "/" || path == "/index.html") {
            let html = Self.loadWebHTML()
            sendResponse(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: html)
            return
        }
        if method == "GET" && path == "/manifest.json" {
            let manifest = ##"{"name":"AgentTaskObserver","short_name":"Agent看板","display":"standalone","background_color":"#0d111a","theme_color":"#0d111a","start_url":"/","icons":[{"src":"/assets/app-icon.png","sizes":"192x192","type":"image/png"}]}"##
            sendResponse(conn, status: "200 OK", contentType: "application/manifest+json; charset=utf-8", body: Data(manifest.utf8))
            return
        }
        if method == "GET", let assetName = Self.publicAssetMap[path],
           let url = Bundle.main.url(forResource: assetName, withExtension: "png"),
           let data = try? Data(contentsOf: url) {
            sendResponse(conn, status: "200 OK", contentType: "image/png", body: data, cacheControl: "public, max-age=3600")
            return
        }

        guard isAuthorized(headers: headers, query: query) else {
            sendJSON(conn, status: "401 Unauthorized", object: ["error": "unauthorized"])
            return
        }

        switch (method, path) {
        case ("GET", "/api/snapshot"):
            handleSnapshot(conn: conn)
        case ("GET", "/api/replies"):
            let kind = query["kind"] ?? ""
            let sid = query["sid"] ?? ""
            DataCollector.loadRecentAgentReplies(agentKind: kind, sessionId: sid, limit: 3) { [weak self] replies in
                self?.sendJSON(conn, status: "200 OK", object: ["replies": replies])
            }
        case ("GET", "/api/history"):
            let kind = query["kind"] ?? ""
            let sid = query["sid"] ?? ""
            let before = Int(query["before"] ?? "") ?? 0
            let limit = Int(query["limit"] ?? "") ?? 12
            DataCollector.loadSessionHistory(agentKind: kind, sessionId: sid, before: before, limit: limit) { [weak self] page in
                let msgs = page.messages.map { ["role": $0.role, "text": $0.text] }
                self?.sendJSON(conn, status: "200 OK", object: [
                    "messages": msgs,
                    "nextBefore": page.nextBefore,
                    "hasMore": page.hasMore
                ])
            }
        case ("POST", "/api/approve"):
            handleApprove(conn: conn, body: body)
        case ("POST", "/api/send"):
            handleSend(conn: conn, body: body)
        case ("POST", "/api/sleep"):
            handleSleep(conn: conn, body: body)
        default:
            sendJSON(conn, status: "404 Not Found", object: ["error": "not_found"])
        }
    }

    private func isAuthorized(headers: [String: String], query: [String: String]) -> Bool {
        guard !token.isEmpty else { return false }
        if let auth = headers["authorization"], auth.hasPrefix("Bearer ") {
            let candidate = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            return Self.constantTimeEqual(candidate, token)
        }
        if let q = query["token"] {
            return Self.constantTimeEqual(q, token)
        }
        return false
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private func handleSnapshot(conn: NWConnection) {
        Task { @MainActor [weak self] in
            guard let self else { conn.cancel(); return }
            let snap = self.model?.snapshot ?? DataCollector.collect(detailed: true)
            let tasks = DataCollector.applyingApprovals(PermissionBridge.live.pendingRequests(), to: snap.tasks)
            let quotasJSON: [[String: Any]] = snap.quotas.map {
                [
                    "channel": $0.channel.rawValue,
                    "statusText": $0.statusText
                ]
            }
            let tasksJSON: [[String: Any]] = tasks.map { item in
                let approvalsJSON: [[String: Any]] = item.approvals.map { req in
                    [
                        "id": req.id.uuidString,
                        "client": req.session.client.rawValue,
                        "cwd": req.cwd,
                        "tool": req.tool,
                        "details": req.details,
                        "terminalOnly": req.terminalOnly,
                        "canAllowSimilar": req.canAllowSimilar,
                        "allowSimilarSummary": req.allowSimilarSummary ?? ""
                    ]
                }
                return [
                    "id": item.id,
                    "sessionId": item.sessionId,
                    "agentKind": item.agentKind,
                    "channel": item.channel.rawValue,
                    "modelName": item.modelName,
                    "reasoningEffort": item.reasoningEffort,
                    "tabLabel": item.tabLabel,
                    "title": item.title,
                    "detail": item.detail,
                    "state": item.displayedState.rawValue,
                    "terminalApp": item.terminalApp?.rawValue ?? "",
                    "terminalTargetId": item.terminalTargetId ?? "",
                    "approvals": approvalsJSON
                ]
            }
            let sleepJSON: [String: Any] = [
                "enabled": self.model?.preventIdleSleep ?? true,
                "scheduleEnabled": self.model?.sleepScheduleEnabled ?? false,
                "startMinute": self.model?.sleepStartMinute ?? SleepSchedule.defaultStartMinute,
                "endMinute": self.model?.sleepEndMinute ?? SleepSchedule.defaultEndMinute,
                "active": self.model?.isSleepAssertionActive ?? false
            ]
            let payload: [String: Any] = [
                "updatedAt": ISO8601DateFormatter().string(from: snap.updatedAt),
                "webVersion": Self.webHTMLVersion(),
                "quotas": quotasJSON,
                "tasks": tasksJSON,
                "sleep": sleepJSON
            ]
            self.sendJSON(conn, status: "200 OK", object: payload)
        }
    }

    private func handleApprove(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let idStr = obj["requestId"] as? String, let uuid = UUID(uuidString: idStr),
              let choiceStr = obj["choice"] as? String, let choice = ApprovalChoice(rawValue: choiceStr) else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "参数无效"])
            return
        }
        guard let request = PermissionBridge.live.pendingRequests().first(where: { $0.id == uuid }) else {
            sendJSON(conn, status: "404 Not Found", object: ["ok": false, "error": "该审批已结束或失效"])
            return
        }
        let ok = PermissionBridge.live.submit(choice, for: request)
        Task { @MainActor [weak self] in
            self?.model?.refreshApprovals()
            if ok { self?.model?.refresh() }
        }
        sendJSON(conn, status: ok ? "200 OK" : "409 Conflict",
                 object: ok ? ["ok": true] : ["ok": false, "error": "提交失败，审批可能已被处理"])
    }

    private func handleSend(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let targetId = obj["targetId"] as? String, !targetId.isEmpty,
              let text = obj["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "会话或消息内容为空"])
            return
        }
        DataCollector.sendToITermSession(uniqueId: targetId, text: text) { [weak self] result in
            switch result {
            case .sent:
                Task { @MainActor [weak self] in self?.model?.refresh() }
                self?.sendJSON(conn, status: "200 OK", object: ["ok": true])
            case .failed(let msg):
                self?.sendJSON(conn, status: "502 Bad Gateway", object: ["ok": false, "error": msg])
            }
        }
    }

    private func handleSleep(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let enabled = obj["enabled"] as? Bool,
              let scheduleEnabled = obj["scheduleEnabled"] as? Bool,
              let startMinute = obj["startMinute"] as? Int, (0..<1440).contains(startMinute),
              let endMinute = obj["endMinute"] as? Int, (0..<1440).contains(endMinute) else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "防休眠参数无效"])
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { conn.cancel(); return }
            self.onUpdateSleep?(enabled, scheduleEnabled, startMinute, endMinute)
            let sleepJSON: [String: Any] = [
                "enabled": self.model?.preventIdleSleep ?? enabled,
                "scheduleEnabled": self.model?.sleepScheduleEnabled ?? scheduleEnabled,
                "startMinute": self.model?.sleepStartMinute ?? startMinute,
                "endMinute": self.model?.sleepEndMinute ?? endMinute,
                "active": self.model?.isSleepAssertionActive ?? false
            ]
            self.sendJSON(conn, status: "200 OK", object: ["ok": true, "sleep": sleepJSON])
        }
    }

    private static func loadWebHTML() -> Data {
        if let url = Bundle.main.url(forResource: "web", withExtension: "html"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        return Data("<!doctype html><meta charset=utf-8><body style='background:#0d111a;color:#fff;font-family:sans-serif;padding:24px'>web.html 未找到</body>".utf8)
    }

    private static func webHTMLVersion() -> String {
        guard let url = Bundle.main.url(forResource: "web", withExtension: "html"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "0" }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let mtime = Int(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
        return "\(size)-\(mtime)"
    }

    private static let publicAssetMap: [String: String] = [
        "/assets/app-icon.png": "AppIcon-web",
        "/assets/codex-icon.png": "Codex-icon",
        "/assets/iterm-icon.png": "iTerm-icon",
        "/assets/ghostty-icon.png": "Ghostty-icon"
    ]

    private func sendJSON(_ conn: NWConnection, status: String, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        sendResponse(conn, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(_ conn: NWConnection, status: String, contentType: String, body: Data, cacheControl: String = "no-store") {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: \(cacheControl)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

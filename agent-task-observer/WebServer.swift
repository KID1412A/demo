import AppKit
import CryptoKit
import Darwin
import Foundation
import Network
import os
import OSLog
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

// The TXT record is only a hint. A fresh, endpoint-bound proof is still required before reuse.
enum PrivateMacDiscovery {
    static let serviceType = "_ato-mac._tcp"

    private static func mac(_ message: String, _ secret: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(secret.utf8))))
    }

    static func advertisement(addresses: [String], port: UInt16, secret: String) throws -> Data {
        let key = SymmetricKey(data: mac("ato-discovery-v1", secret))
        let payload = "\(port)|" + addresses.prefix(8).joined(separator: ",")
        let box = try AES.GCM.seal(Data(payload.utf8), using: key)
        guard let sealed = box.combined else { throw CryptoKitError.incorrectParameterSize }
        return NetService.data(fromTXTRecord: ["v1": sealed.base64EncodedData()])
    }

    static func proof(nonce: String, endpoint: NWEndpoint?, secret: String) -> String? {
        guard nonce.utf8.count == 32, nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              case let .hostPort(host, port) = endpoint else { return nil }
        let ip: IPv4Address
        switch host {
        case .ipv4(let address): ip = address
        case .ipv6(let address):
            guard let mapped = address.asIPv4 else { return nil }
            ip = mapped
        default: return nil
        }
        let address = ip.rawValue.map { String($0) }.joined(separator: ".")
        return mac("ato-proof-v1|\(nonce)|\(address):\(port.rawValue)", secret).base64EncodedString()
    }
}

final class WebServer: @unchecked Sendable {
    static let live = WebServer()
    static let defaultPort: UInt16 = 17865
    private static let modeKey = "AgentTaskObserver.webAccessMode"
    private static let publicHostKey = "AgentTaskObserver.publicBaseURL"

    private let queue = DispatchQueue(label: "com.local.AgentTaskObserver.webserver", qos: .userInitiated)
    // Listener state is confined to queue. Tunnel and USB both bind only to loopback.
    private struct Binding: Equatable {
        let port: UInt16
        let lan: Bool
    }
    private var requestedBinding: Binding?
    private var listener: NWListener?
    private var discoveryTimer: DispatchSourceTimer?
    private var advertisedAddresses: [String] = []
    private var pendingRetry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 0.25
    private weak var model: ObserverModel?
    var onUpdateSleep: ((Bool, Bool, Int, Int) -> Void)?
    var onPairSucceeded: ((String) -> Void)?
    private(set) var port: UInt16 = WebServer.defaultPort
    private(set) var token: String = ""
    private static let accessLog = Logger(subsystem: "com.local.AgentTaskObserver", category: "WebAccess")
    private static let pairingTTL: TimeInterval = 120
    private let pairLock = NSLock()
    private var pairDeadlines: [String: Date] = [:]
    private let tokenLock = NSLock()
    private var previousToken: String?
    private var previousTokenDeadline: Date?
    private static let remoteRotateGrace: TimeInterval = 30

    // A temporary HOME does not isolate UserDefaults for apps with the same bundle ID.
    private let inMemoryMode: OSAllocatedUnfairLock<WebAccessMode>?

    var mode: WebAccessMode {
        if let inMemoryMode { return inMemoryMode.withLock { $0 } }
        let raw = UserDefaults.standard.string(forKey: Self.modeKey) ?? WebAccessMode.privateLAN.rawValue
        return WebAccessMode(rawValue: raw) ?? .privateLAN
    }

    var publicBaseURL: String {
        get { UserDefaults.standard.string(forKey: Self.publicHostKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")), forKey: Self.publicHostKey) }
    }

    private init() { inMemoryMode = nil }

    init(inMemoryMode initialMode: WebAccessMode) {
        inMemoryMode = OSAllocatedUnfairLock(initialState: initialMode)
    }

    func start(model: ObserverModel, port: UInt16 = WebServer.defaultPort) {
        self.model = model
        self.port = port
        let loaded = Self.loadOrCreateToken()
        tokenLock.lock()
        self.token = loaded
        self.previousToken = nil
        self.previousTokenDeadline = nil
        tokenLock.unlock()
        restartListener(for: mode)
    }

    func setMode(_ newMode: WebAccessMode) {
        if let inMemoryMode {
            inMemoryMode.withLock { $0 = newMode }
        } else {
            UserDefaults.standard.set(newMode.rawValue, forKey: Self.modeKey)
        }
        restartListener(for: newMode)
    }

    @discardableResult
    func rotateToken(graceSeconds: TimeInterval = 0) -> String? {
        let fresh = Self.randomHex(bytes: 16)
        guard Self.writeToken(fresh) else { return nil }
        tokenLock.lock()
        if graceSeconds > 0 && !self.token.isEmpty {
            self.previousToken = self.token
            self.previousTokenDeadline = Date().addingTimeInterval(graceSeconds)
        } else {
            self.previousToken = nil
            self.previousTokenDeadline = nil
        }
        self.token = fresh
        tokenLock.unlock()
        queue.async { [weak self] in self?.refreshAdvertisement(force: true) }
        return fresh
    }

    private func restartListener(for targetMode: WebAccessMode) {
        let binding = Binding(port: port, lan: targetMode == .privateLAN)
        queue.async { [weak self] in
            guard let self else { return }
            if self.requestedBinding == binding, self.listener != nil { return }
            self.stopAdvertising()
            self.requestedBinding = binding
            self.pendingRetry?.cancel()
            self.pendingRetry = nil
            self.retryDelay = 0.25
            if let current = self.listener {
                // cancel() is asynchronous. Only .cancelled may start the replacement.
                current.cancel()
            } else {
                self.startListener()
            }
        }
    }

    private func startListener() {
        guard listener == nil, let binding = requestedBinding,
              let nwPort = NWEndpoint.Port(rawValue: binding.port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let next: NWListener
            if binding.lan {
                next = try NWListener(using: params, on: nwPort)
            } else {
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
                next = try NWListener(using: params)
            }
            next.newConnectionHandler = { [weak self, weak next] conn in
                guard let self, let next, self.listener === next,
                      self.requestedBinding == binding else { conn.cancel(); return }
                self.handle(connection: conn)
            }
            next.stateUpdateHandler = { [weak self, weak next] state in
                guard let self, let next, self.listener === next else { return }
                switch state {
                case .ready:
                    self.retryDelay = 0.25
                    if binding.lan && self.requestedBinding == binding { self.startAdvertising() }
                case .cancelled:
                    self.stopAdvertising()
                    self.listener = nil
                    self.startListener() // Use the latest request even after several quick switches.
                case .failed(let error):
                    self.stopAdvertising()
                    self.listener = nil
                    next.cancel()
                    self.retryListener(after: error, port: binding.port)
                default:
                    break
                }
            }
            listener = next
            next.start(queue: queue)
        } catch {
            retryListener(after: error, port: binding.port)
        }
    }

    // All publication state belongs to the listener queue. VPN address changes need not
    // change the default network path, so refresh the record only when the IP list changes.
    private func startAdvertising() {
        guard discoveryTimer == nil, inMemoryMode == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        discoveryTimer = timer
        timer.schedule(deadline: .now(), repeating: .seconds(10), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.refreshAdvertisement() }
        timer.resume()
    }

    private func stopAdvertising() {
        guard let timer = discoveryTimer else { return }
        timer.cancel()
        discoveryTimer = nil
        advertisedAddresses.removeAll()
        listener?.service = nil
    }

    private func refreshAdvertisement(force: Bool = false) {
        guard discoveryTimer != nil, let listener, let binding = requestedBinding, binding.lan else { return }
        let addresses = Self.interfaceAddresses(includeVPN: true)
        guard force || addresses != advertisedAddresses else { return }
        let secret = tokenLock.withLock { token }
        guard !addresses.isEmpty, !secret.isEmpty,
              let txt = try? PrivateMacDiscovery.advertisement(addresses: addresses, port: binding.port, secret: secret) else {
            advertisedAddresses.removeAll()
            listener.service = nil
            return
        }
        listener.service = NWListener.Service(name: "AgentTaskObserver", type: PrivateMacDiscovery.serviceType, txtRecord: txt)
        advertisedAddresses = addresses
    }

    private func retryListener(after error: Error, port: UInt16) {
        let delay = retryDelay
        retryDelay = min(30, delay * 2)
        Self.accessLog.error("Listener port=\(port) failed: \(String(describing: error), privacy: .public); retry in \(delay)s")
        let retry = DispatchWorkItem { [weak self] in
            self?.pendingRetry = nil
            self?.startListener()
        }
        pendingRetry = retry
        queue.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    func accessURL(for targetMode: WebAccessMode? = nil) -> String {
        let code = makePairingCode()
        switch targetMode ?? mode {
        case .privateLAN:
            let host = Self.lanIPAddress() ?? "127.0.0.1"
            return "http://\(host):\(port)/?pair=\(code)"
        case .publicTunnel:
            let base = publicBaseURL
            if !base.isEmpty {
                return "\(base)/?pair=\(code)"
            }
            return "http://127.0.0.1:\(port)/?pair=\(code)"
        case .localOnly:
            return "http://127.0.0.1:\(port)/?pair=\(code)"
        }
    }

    private func makePairingCode() -> String {
        let code = Self.randomHex(bytes: 16)
        let now = Date()
        pairLock.lock()
        defer { pairLock.unlock() }
        pairDeadlines = pairDeadlines.filter { $0.value > now }
        pairDeadlines[code] = now.addingTimeInterval(Self.pairingTTL)
        return code
    }

    private func consumePairingCode(_ code: String) -> Bool {
        let now = Date()
        pairLock.lock()
        defer { pairLock.unlock() }
        pairDeadlines = pairDeadlines.filter { $0.value > now }
        guard let match = pairDeadlines.first(where: { Self.constantTimeEqual($0.key, code) }) else { return false }
        pairDeadlines.removeValue(forKey: match.key)
        return true
    }

    static func lanIPAddress() -> String? {
        interfaceAddresses(includeVPN: false).first
    }

    private static func interfaceAddresses(includeVPN: Bool) -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var addresses: [String] = []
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
                    if name == "en0" { addresses.insert(ip, at: 0) }
                    else if name.hasPrefix("en") || (includeVPN && name.hasPrefix("utun")) { addresses.append(ip) }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return addresses
    }

    private static func tokenDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.local.AgentTaskObserver.approvals", isDirectory: true)
    }

    private static func tokenFile() -> URL {
        tokenDirectory().appendingPathComponent("web.token")
    }

    private static func randomHex(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private static func writeToken(_ fresh: String) -> Bool {
        let target = tokenFile()
        let temp = tokenDirectory().appendingPathComponent("web.token.tmp.\(UUID().uuidString)")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let written: Bool = fresh.utf8CString.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, buf.count > 1 else { return false }
            let expected = buf.count - 1
            var total = 0
            while total < expected {
                let n = write(fd, base + total, expected - total)
                guard n > 0 else { return false }
                total += n
            }
            return true
        }
        let closed = close(fd) == 0
        guard written, closed, rename(temp.path, target.path) == 0 else {
            unlink(temp.path)
            return false
        }
        return true
    }

    private static func loadOrCreateToken() -> String {
        try? FileManager.default.createDirectory(at: tokenDirectory(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = tokenFile()
        if let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 24 {
            return existing
        }
        let fresh = randomHex(bytes: 16)
        writeToken(fresh)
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
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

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

        if method == "GET" && path == "/api/identity" && requestedBinding?.lan == true {
            let secret = tokenLock.withLock { token }
            guard !secret.isEmpty, let nonce = query["nonce"],
                  let proof = PrivateMacDiscovery.proof(nonce: nonce, endpoint: conn.currentPath?.localEndpoint, secret: secret) else {
                sendJSON(conn, status: "400 Bad Request", object: ["error": "invalid_challenge"])
                return
            }
            sendResponse(conn, status: "200 OK", contentType: "text/plain", body: Data(proof.utf8))
            return
        }
        if method == "POST" && path == "/api/pair" {
            handlePair(conn: conn, body: body)
            return
        }

        guard isAuthorized(headers: headers) else {
            Self.logAccess(conn, method: method, path: path, outcome: "401")
            sendJSON(conn, status: "401 Unauthorized", object: ["error": "unauthorized"])
            return
        }
        Self.logAccess(conn, method: method, path: path, outcome: "authorized")

        switch (method, path) {
        case ("GET", "/api/snapshot"):
            handleSnapshot(conn: conn)
        case ("GET", "/api/sessions"):
            // This endpoint is behind the same token check as /api/history. No terminal or send capability.
            DataCollector.loadHistoryIndex { [weak self] entries in
                let sessions: [[String: Any]] = entries.map { e in
                    ["kind": e.kind, "sid": e.sessionId, "project": e.project, "title": e.title,
                     "updated": e.updated, "archived": e.archived]
                }
                self?.sendJSON(conn, status: "200 OK", object: ["sessions": sessions])
            }
        case ("GET", "/api/models"):
            let kind = query["kind"] ?? ""
            let models = DataCollector.modelCatalog(agentKind: kind)
            self.sendJSON(conn, status: "200 OK", object: [
                "models": models.map { ["id": $0.id, "label": $0.label, "reasoningLevels": $0.reasoningLevels] }
            ])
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
        case ("POST", "/api/pin"):
            handlePin(conn: conn, body: body)
        case ("POST", "/api/model"):
            handleModelSwitch(conn: conn, body: body)
        case ("POST", "/api/session/new"):
            handleNewSession(conn: conn, body: body)
        case ("POST", "/api/send"):
            handleSend(conn: conn, body: body)
        case ("POST", "/api/sleep"):
            handleSleep(conn: conn, body: body)
        case ("POST", "/api/token/rotate"):
            handleRotateToken(conn: conn)
        default:
            sendJSON(conn, status: "404 Not Found", object: ["error": "not_found"])
        }
    }

    private func handleRotateToken(conn: NWConnection) {
        guard let fresh = rotateToken(graceSeconds: Self.remoteRotateGrace) else {
            Self.logAccess(conn, method: "POST", path: "/api/token/rotate", outcome: "500")
            sendJSON(conn, status: "500 Internal Server Error", object: ["error": "write_failed"])
            return
        }
        sendJSON(conn, status: "200 OK", object: ["ok": true, "token": fresh])
    }

    private func isAuthorized(headers: [String: String]) -> Bool {
        guard let auth = headers["authorization"], auth.hasPrefix("Bearer ") else { return false }
        let candidate = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if !token.isEmpty && Self.constantTimeEqual(candidate, token) {
            if previousToken != nil {
                previousToken = nil
                previousTokenDeadline = nil
            }
            return true
        }
        if let prev = previousToken, let deadline = previousTokenDeadline {
            if Date() <= deadline {
                return Self.constantTimeEqual(candidate, prev)
            }
            previousToken = nil
            previousTokenDeadline = nil
        }
        return false
    }

    private func handlePair(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = obj["code"] as? String, !code.isEmpty else {
            Self.logAccess(conn, method: "POST", path: "/api/pair", outcome: "400")
            sendJSON(conn, status: "400 Bad Request", object: ["error": "invalid_request"])
            return
        }
        guard consumePairingCode(code) else {
            Self.logAccess(conn, method: "POST", path: "/api/pair", outcome: "401")
            sendJSON(conn, status: "401 Unauthorized", object: ["error": "invalid_pair_code"])
            return
        }
        tokenLock.lock()
        let currentToken = token
        tokenLock.unlock()
        Self.logAccess(conn, method: "POST", path: "/api/pair", outcome: "200")
        sendJSON(conn, status: "200 OK", object: ["token": currentToken])
        let callback = onPairSucceeded
        DispatchQueue.main.async { callback?(code) }
    }

    private static func logAccess(_ conn: NWConnection, method: String, path: String, outcome: String) {
        accessLog.notice("\(method, privacy: .public) \(path, privacy: .public) \(outcome, privacy: .public) peer=\(String(describing: conn.endpoint), privacy: .private)")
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
            let liveTasks = DataCollector.applyingApprovals(PermissionBridge.live.pendingRequests(), to: snap.tasks)
            let tasks = PinnedSessionsStore.shared.merging(liveTasks)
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
                    "pinKey": SessionPinning.key(for: item) ?? "",
                    "pinned": PinnedSessionsStore.shared.isPinned(item),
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

    private func handlePin(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let kind = obj["agentKind"] as? String,
              let sid = obj["sessionId"] as? String,
              let pinned = obj["pinned"] as? Bool,
              let key = SessionPinning.key(agentKind: kind, sessionId: sid) else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "会话标识或置顶参数无效"])
            return
        }

        Task { @MainActor [weak self] in
            let store = PinnedSessionsStore.shared
            if pinned {
                let snap = self?.model?.snapshot ?? DataCollector.collect(detailed: true)
                guard let task = snap.tasks.first(where: { SessionPinning.key(for: $0) == key }) else {
                    self?.sendJSON(conn, status: "404 Not Found", object: ["ok": false, "error": "当前会话不存在，无法置顶"])
                    return
                }
                let result = store.setPinned(task, true)
                guard result.saved else {
                    self?.sendJSON(conn, status: "500 Internal Server Error", object: ["ok": false, "error": "置顶状态保存失败，请检查磁盘权限后重试"])
                    return
                }
            } else {
                guard store.unpin(key: key) else {
                    self?.sendJSON(conn, status: "500 Internal Server Error", object: ["ok": false, "error": "置顶状态保存失败，请检查磁盘权限后重试"])
                    return
                }
            }
            self?.model?.refreshPins()
            self?.sendJSON(conn, status: "200 OK", object: ["ok": true, "pinned": pinned, "pinKey": key])
        }
    }

    private func handleModelSwitch(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let targetId = obj["targetId"] as? String, !targetId.isEmpty,
              let taskID = obj["taskID"] as? String, !taskID.isEmpty,
              let model = obj["model"] as? String, !model.isEmpty else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "缺少任务身份或模型"])
            return
        }
        guard let task = DataCollector.currentTask(id: taskID, target: targetId) else {
            sendJSON(conn, status: "404 Not Found", object: ["ok": false, "error": "会话已切换或未绑定"])
            return
        }
        let kind = task.agentKind
        let reasoning = (obj["reasoning"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let option = DataCollector.modelCatalog(agentKind: kind).first(where: { $0.id == model }) else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "该客户端不支持此模型"])
            return
        }
        if !reasoning.isEmpty && !option.reasoningLevels.contains(reasoning) {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "该模型不支持此思考强度"])
            return
        }
        guard let commands = DataCollector.modelSwitchCommands(agentKind: kind, model: model, reasoning: reasoning.isEmpty ? nil : reasoning),
              let firstCommand = commands.first else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "该客户端不支持此模型"])
            return
        }
        // Pi opens slash-command argument autocomplete on typed text and consumes the first Enter;
        // bracketed paste cancels autocomplete in Pi's editor so Enter submits immediately.
        let useBracketedPaste = kind.lowercased() == "pi"
        let sessionId = task.sessionId
        if useBracketedPaste {
            DataCollector.markPiSkipThinkingPrompt(sessionId: sessionId, model: model)
        }
        DataCollector.sendCommandsToITermSession(uniqueId: targetId, taskID: taskID, commands: commands, bracketedPaste: useBracketedPaste) { [weak self] result in
            switch result {
            case .sent:
                Task { @MainActor [weak self] in self?.model?.refresh() }
                self?.sendJSON(conn, status: "200 OK", object: [
                    "ok": true,
                    "command": commands.count == 1 ? firstCommand : commands.joined(separator: " && "),
                    "commands": commands
                ])
            case .failed(let msg):
                if useBracketedPaste {
                    DataCollector.clearPiSkipThinkingPrompt(sessionId: sessionId)
                }
                self?.sendJSON(conn, status: "502 Bad Gateway", object: ["ok": false, "error": msg])
            }
        }
    }

    private func handleApprove(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let idStr = obj["requestId"] as? String, let uuid = UUID(uuidString: idStr),
              let choiceStr = obj["choice"] as? String, let choice = ApprovalChoice(rawValue: choiceStr),
              choice != .allowDirectory else {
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

    // Accessed on the connection queue. Never queue a second launch behind a
    // slow Apple event, or retry an event whose outcome cannot be established.
    private var launchingSession = false
    private var recentLaunches: [UUID: TimeInterval] = [:]

    private func handleNewSession(conn: NWConnection, body: Data) {
        guard let request = try? JSONDecoder().decode(DataCollector.SessionLaunch.self, from: body) else {
            sendJSON(conn, status: "400 Bad Request", object: ["error": "新建会话参数无效"])
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        recentLaunches = recentLaunches.filter { now - $0.value < 120 }
        guard !launchingSession, recentLaunches[request.requestID] == nil,
              !recentLaunches.values.contains(where: { now - $0 < 2 }) else {
            sendJSON(conn, status: "409 Conflict", object: ["error": "正在处理或已处理新建请求，请先查看会话列表"])
            return
        }
        launchingSession = true
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = DataCollector.startSession(request)
            self.queue.async {
                self.launchingSession = false
                switch outcome {
                case .invalid(let message):
                    self.sendJSON(conn, status: "400 Bad Request", object: ["error": message])
                case .needsConfirmation:
                    self.sendJSON(conn, status: "409 Conflict", object: ["needsConfirmation": true])
                case .unknown:
                    self.recentLaunches[request.requestID] = now
                    self.sendJSON(conn, status: "502 Bad Gateway", object: ["unknown": true,
                        "error": "无法确认是否已创建。请先检查 Mac 上的 iTerm2 和自动化权限，避免重复发送。"])
                case .created(let id):
                    self.recentLaunches[request.requestID] = now
                    Task { @MainActor in self.model?.refresh() }
                    self.sendJSON(conn, status: "200 OK", object: ["ok": true, "targetId": id])
                }
            }
        }
    }

    private func handleSend(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let targetId = obj["targetId"] as? String, !targetId.isEmpty,
              let taskID = obj["taskID"] as? String, !taskID.isEmpty,
              let text = obj["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendJSON(conn, status: "400 Bad Request", object: ["ok": false, "error": "缺少任务身份或消息内容，请刷新后重试"])
            return
        }
        DataCollector.sendToITermSession(uniqueId: targetId, taskID: taskID, text: text) { [weak self] result in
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

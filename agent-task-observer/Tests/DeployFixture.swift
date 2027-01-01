// Dedicated isolated test delegate. Not part of the release build.
import AppKit
import Foundation
import Network

@MainActor final class FixturePanel: NSObject, NSApplicationDelegate {
    let model = ObserverModel()
    private let server = WebServer(inMemoryMode: .localOnly)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let mode = Bundle.main.object(forInfoDictionaryKey: "FixtureMode") as? String
        if mode == "crash" { exit(29) }
        if mode != "webOnly" {
            let session = ApprovalSession(client: .codex, id: "sample-session")
            let pi = ApprovalSession.pi("history", pid: getppid())
            PermissionBridge.live.publishSessions([session, pi])
            PermissionBridge.live.start(onPendingChange: {}, onMissingSession: { done in done() })
            let task = AgentTaskItem(id:"only", sessionId:session.id, channel:.codex, modelName:"test",
                reasoningEffort:"", tabLabel:"Test", title:"Synthetic", detail:"", state:.running,
                terminalApp:nil, terminalTargetId:nil, orphanPid:nil, approvalSession:session, agentKind:"codex")
            let other = AgentTaskItem(id:"other", sessionId:"history", channel:.pi, modelName:"test",
                reasoningEffort:"", tabLabel:"Other", title:"Synthetic Pi", detail:"", state:.done,
                terminalApp:nil, terminalTargetId:nil, orphanPid:nil, approvalSession:pi, agentKind:"pi")
            model.snapshot = DashboardSnapshot(quotas:[], tasks:[task,other], updatedAt:Date())
        }
        let port = UInt16(ProcessInfo.processInfo.environment["ATO_PORT"]!)!
        precondition(port > 20000 && port != WebServer.defaultPort)
        precondition(server.mode == .localOnly)
        server.start(model: model, port: port)
        try? server.accessURL().write(
            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("pair-url"),
            atomically: true, encoding: .utf8)
    }
}

@main @MainActor struct Fixture {
    private static func checkPrivateDiscovery() throws {
        // Public fixture shared with PrivateMacTest.kt, not a real pairing credential.
        let key = "observer-link-unit-fixture"
        let nonce = String(repeating: "01", count: 16)
        let ips = ["192.0.2.7", "11.3.0.2"]
        let record = try PrivateMacDiscovery.advertisement(addresses: ips, port: 17865, secret: key)
        let fields = NetService.dictionary(fromTXTRecord: record)
        precondition(fields.count == 1 && fields["v1"] != nil)
        precondition(ips.allSatisfy { record.range(of: Data($0.utf8)) == nil })
        let address = NWEndpoint.hostPort(host: .ipv4(IPv4Address(ips[0])!), port: 17865)
        let mapped = NWEndpoint.hostPort(host: .ipv6(IPv6Address("::ffff:192.0.2.7")!), port: 17865)
        let proof = PrivateMacDiscovery.proof(nonce: nonce, endpoint: address, secret: key)
        precondition(proof == "8mAcJ269RfXex1vubzuUoa5oDM4AR5xsL5495m3kzIU=")
        precondition(PrivateMacDiscovery.proof(nonce: nonce, endpoint: mapped, secret: key) == proof)
        precondition(PrivateMacDiscovery.proof(nonce: "invalid", endpoint: address, secret: key) == nil)
        print("PASS private discovery record and Android identity proof")
    }

    // Exercise the real listener using only the disposable HOME and loopback sockets.
    private static func checkListenerRecovery() {
        func endpoint(_ port: UInt16) -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            address.sin_port = port.bigEndian
            return address
        }
        func reservePort() -> (Int32, UInt16) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = endpoint(0)
            var length = socklen_t(address.sin_len)
            withUnsafeMutablePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    precondition(bind(fd, $0, length) == 0 && listen(fd, 1) == 0)
                    precondition(getsockname(fd, $0, &length) == 0)
                }
            }
            let port = UInt16(bigEndian: address.sin_port)
            precondition(port > 20000 && port != WebServer.defaultPort)
            return (fd, port)
        }
        func reachable(_ port: UInt16) -> Bool {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var address = endpoint(port)
            let length = socklen_t(address.sin_len)
            return withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, length) == 0
                }
            }
        }
        func waitForListener(_ port: UInt16) {
            let end = ProcessInfo.processInfo.systemUptime + 5
            while !reachable(port) {
                precondition(ProcessInfo.processInfo.systemUptime < end, "Listener did not recover")
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        let model = ObserverModel()
        let server = WebServer(inMemoryMode: .localOnly)
        let independent = WebServer(inMemoryMode: .privateLAN)
        precondition(server.mode == .localOnly && independent.mode == .privateLAN)
        let (blocker, first) = reservePort()
        server.start(model: model, port: first)
        Thread.sleep(forTimeInterval: 0.6)
        close(blocker)
        waitForListener(first)
        for _ in 0..<20 {
            server.setMode(.localOnly)
            precondition(server.mode == .localOnly)
            server.setMode(.publicTunnel)
            precondition(server.mode == .publicTunnel && independent.mode == .privateLAN)
            precondition(reachable(first), "Reselecting loopback interrupted the listener")
        }
        let (other, last) = reservePort()
        close(other)
        for port in [last, first, last] { server.start(model: model, port: port) }
        waitForListener(last)
        Thread.sleep(forTimeInterval: 0.4)
        withExtendedLifetime(server) {
            precondition(!reachable(first) && reachable(last), "Stale listener after rapid changes")
        }
        print("PASS listener recovers after bind failure, reuses loopback and honors final binding")
    }

    static func main() {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let base = home.deletingLastPathComponent()
        precondition(home.lastPathComponent == "home" && base.lastPathComponent.hasPrefix("ato-safe.") &&
                     base.deletingLastPathComponent() == URL(fileURLWithPath:"/tmp", isDirectory:true).resolvingSymlinksInPath())
        if CommandLine.arguments.count > 1 {
            if CommandLine.arguments[1] == "--check-listener" {
                try! checkPrivateDiscovery()
                checkListenerRecovery()
                return
            }
            if CommandLine.arguments[1] == "--check-bindings" {
                exit(FileManager.default.fileExists(atPath:home.appendingPathComponent("unbound").path) ? 1 : 0)
            }
            if CommandLine.arguments[1] == "--check-pi-fallback" {
                // Simulate a foreground Pi by the test driver; never inspect the user's processes.
                guard FileManager.default.fileExists(atPath: home.appendingPathComponent("active-pi").path) else { exit(0) }
                exit(DataCollector.piFallbackReady(pid:getppid(),home:home) ? 0 : 1)
            }
            guard ["--approval-health", "--permission-hook", "--self-test"].contains(CommandLine.arguments[1]) else { exit(64) }
            if CommandLine.arguments[1] == "--approval-health" && Bundle.main.object(forInfoDictionaryKey: "ObserverDeploymentProtocol") == nil {
                exit(64) // A real pre-protocol release cannot respond to this check.
            }
            AgentTaskObserverEntry.main()
            return
        }
        let app = NSApplication.shared
        let delegate = FixturePanel()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

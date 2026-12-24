import Foundation

// Stdin/stdout only. The parent owns the disposable PTY; there is no iTerm adapter.
@main
struct GuardProbe {
    static func main() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let actual = URL(fileURLWithPath: home.path).resolvingSymlinksInPath()
        let temp = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath()
        guard actual.lastPathComponent == "isolated", actual.deletingLastPathComponent().lastPathComponent.hasPrefix("ato-p8."),
              actual.deletingLastPathComponent().deletingLastPathComponent().path == temp.path,
              let arg = readLine(),
              let view = try? JSONDecoder().decode(CodexRecovery.View.self, from: Data(arg.utf8)),
              let sid = view.sessionID, let start = DataCollector.processStart(view.pid) else { exit(2) }
        let profile = home.appendingPathComponent(".codex/ato-frontend-\(view.slot).config.toml")
        guard CodexRecovery.validProfile(try Data(contentsOf: profile), slot: view.slot) else { exit(3) }
        func request(_ key: String) -> String? {
            print(key);fflush(stdout)
            return readLine()
        }
        let passed = CodexRecovery.run(sid:sid, slot:view.slot, sample: {
            guard DataCollector.recoveryFront(view, start:start) else { print("BAD_FRONT"); return nil }
            guard let raw=request("READ"), let bytes=Data(base64Encoded:raw) else { return nil }
            return String(data:bytes,encoding:.utf8)
        },write:{ key in
            guard DataCollector.recoveryFront(view,start:start) else { return false }
            return request("KEY " + Data(key.utf8).base64EncodedString()) == "OK"
        },pause:{ Thread.sleep(forTimeInterval:$0) })
        guard passed else { exit(4) }
        print("DONE");fflush(stdout)
    }
}

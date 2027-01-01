import Foundation
import Darwin

struct WorkspaceChange: Identifiable, Equatable, Sendable {
    enum Area: String, CaseIterable, Sendable {
        case conflict = "合并冲突", staged = "已暂存", unstaged = "未暂存", untracked = "未跟踪"
    }
    let path: String
    let area: Area
    let status: String
    var added: Int?
    var deleted: Int?
    var binary = false
    var id: String { area.rawValue + ":" + path }
    var counts: String {
        if binary { return "二进制" }
        guard let added, let deleted else { return "" }
        return "+\(added)  −\(deleted)"
    }
}

struct GitWorkspace: Equatable, Sendable {
    let root: String
    let branch: String
    let linked: Bool
    let changes: [WorkspaceChange]
    var name: String { (root as NSString).lastPathComponent }
    var hasConflict: Bool { changes.contains { $0.area == .conflict } }
    var summary: String {
        if changes.isEmpty { return "无变更" }
        return "\(Set(changes.map(\.path)).count) 个文件"
    }

    func counts(_ area: WorkspaceChange.Area) -> String {
        let files = changes.filter { $0.area == area && $0.added != nil }
        guard !files.isEmpty else { return "" }
        let added = files.compactMap(\.added).reduce(0,+)
        let removed = files.compactMap(\.deleted).reduce(0,+)
        return "  +\(added)  −\(removed)"
    }

    enum Issue: String, LocalizedError {
        case outside = "未识别 Git 工作树"
        case unavailable = "Git 读取失败或仓库状态已变化，请刷新"
        case oversized = "内容过大，请在 IDE 中查看"
        case timeout = "Git 查询超时，请稍后刷新"
        case invalid = "文件路径不可用或不在工作树内"
        var errorDescription: String? { rawValue }
    }

    // No shell, inherited repository overrides, optional index writes or interactive prompts.
    static func git(_ cwd: String, _ arguments: [String], limit: Int = 2_000_000) throws -> Data {
        try Task.checkCancellation()
        let proc = Process(), pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.environment = ["PATH":"/usr/bin:/bin", "LC_ALL":"C", "GIT_OPTIONAL_LOCKS":"0",
                            "GIT_TERMINAL_PROMPT":"0", "GIT_LITERAL_PATHSPECS":"1", "GIT_NO_LAZY_FETCH":"1"]
        proc.arguments = ["--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                          "-c", "color.ui=false", "-c", "core.quotePath=false", "-C", cwd] + arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak proc] in
            if let proc, proc.isRunning { proc.terminate() }
        }
        defer { if proc.isRunning { proc.terminate() }; try? pipe.fileHandleForReading.close() }
        var data = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            try Task.checkCancellation()
            guard data.count + chunk.count <= limit else { throw Issue.oversized }
            data.append(chunk)
        }
        proc.waitUntilExit()
        if proc.terminationReason == .uncaughtSignal { throw Issue.timeout }
        guard proc.terminationStatus == 0 else { throw Issue.unavailable }
        return data
    }

    static func root(for directory: String) throws -> String {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { throw Issue.outside }
        let data: Data
        do { data = try git(directory, ["rev-parse", "--show-toplevel"]) }
        catch Issue.unavailable { throw Issue.outside }
        guard let path = String(data: data.dropLast(), encoding: .utf8), path.hasPrefix("/") else { throw Issue.outside }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    static func read(root: String) throws -> Self {
        let meta = try git(root, ["rev-parse", "--absolute-git-dir", "--path-format=absolute", "--git-common-dir"])
        let dirs = String(decoding: meta, as: UTF8.self).split(separator: "\n")
        guard dirs.count == 2 else { throw Issue.unavailable }
        let data = try git(root, ["status", "--porcelain=v1", "-z", "--branch", "--no-renames", "--untracked-files=all", "--ignore-submodules=all"])
        var records = data.split(separator: 0).makeIterator()
        guard let header = records.next(), header.starts(with: [35,35,32]) else { throw Issue.unavailable }
        let line = String(decoding: header.dropFirst(3), as: UTF8.self)
        var branch = line.components(separatedBy: "...")[0]
        if line.hasPrefix("HEAD (no branch)") {
            let head = try git(root, ["rev-parse", "--short", "HEAD"])
            branch = "游离 HEAD · " + String(decoding: head.dropLast(), as: UTF8.self)
        } else if line.hasPrefix("No commits yet on ") { branch = String(line.dropFirst(18)) }
        var changes = [WorkspaceChange]()
        while let row = records.next() {
            guard row.count > 3, let path = String(data: row.dropFirst(3), encoding: .utf8) else { throw Issue.invalid }
            let xy = String(decoding: row.prefix(2), as: UTF8.self)
            if xy == "??" { changes.append(.init(path: path, area: .untracked, status: "?")); continue }
            if xy.contains("U") || xy == "AA" || xy == "DD" {
                changes.append(.init(path: path, area: .conflict, status: xy)); continue
            }
            if let x = xy.first, x != " " { changes.append(.init(path: path, area: .staged, status: String(x))) }
            if let y = xy.last, y != " " { changes.append(.init(path: path, area: .unstaged, status: String(y))) }
        }
        for area in [WorkspaceChange.Area.staged, .unstaged] where changes.contains(where: { $0.area == area }) {
            let stats = try git(root, diffArgs(area) + ["--numstat", "-z"])
            var counts = [String: (Int?, Int?)]()
            for row in stats.split(separator: 0) {
                let parts = String(decoding: row, as: UTF8.self).split(separator: "\t", maxSplits: 2)
                if parts.count == 3 { counts[String(parts[2])] = (Int(parts[0]), Int(parts[1])) }
            }
            for i in changes.indices where changes[i].area == area {
                if let pair = counts[changes[i].path] {
                    changes[i].added = pair.0; changes[i].deleted = pair.1; changes[i].binary = pair.0 == nil
                }
            }
        }
        return Self(root: root, branch: branch, linked: dirs[0] != dirs[1], changes: changes)
    }

    private static func diffArgs(_ area: WorkspaceChange.Area) -> [String] {
        ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=all"] + (area == .staged ? ["--cached"] : [])
    }

    func localFile(_ item: WorkspaceChange) throws -> URL {
        guard changes.contains(item), !item.path.hasPrefix("/"), !item.path.split(separator: "/").contains("..") else { throw Issue.invalid }
        let url = URL(fileURLWithPath: root).appendingPathComponent(item.path)
        guard url.resolvingSymlinksInPath().path.hasPrefix(root + "/"),
              (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { throw Issue.invalid }
        return url
    }

    func patch(_ item: WorkspaceChange) throws -> String {
        guard changes.contains(item), try Self.root(for: root) == root else { throw Issue.invalid }
        if item.binary { return "二进制文件，不展示行级差异" }
        if item.area == .untracked {
            let url = try localFile(item)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Issue.invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Issue.invalid }
            let data = try handle.read(upToCount: 262145) ?? Data()
            guard data.count <= 262144 else { throw Issue.oversized }
            guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return "二进制或非 UTF-8 文件" }
            return text.isEmpty ? "空文件" : text.split(separator: "\n", omittingEmptySubsequences: false).map { "+" + $0 }.joined(separator: "\n")
        }
        let data = try Self.git(root, Self.diffArgs(item.area) + ["--", item.path], limit: 512_000)
        return data.isEmpty ? "没有可显示的差异，请刷新工作空间" : String(decoding: data, as: UTF8.self)
    }
}

struct WorkspaceScan: Sendable {
    let generation = UUID()
    var roots = [String: String]()
    var workspaces = [String: GitWorkspace]()
    var errors = [String: String]()

    static func collect(_ paths: Set<String>) -> Self {
        var result = Self()
        for path in paths.sorted() where !Task.isCancelled {
            do { result.roots[path] = try GitWorkspace.root(for: path) }
            catch { result.errors[path] = error.localizedDescription }
        }
        for root in Set(result.roots.values) where !Task.isCancelled {
            do { result.workspaces[root] = try GitWorkspace.read(root: root) }
            catch { result.errors[root] = error.localizedDescription }
        }
        return result
    }
    func workspace(_ path: String?) -> GitWorkspace? { path.flatMap { roots[$0] }.flatMap { workspaces[$0] } }
    func risk(_ root: String, tasks: [AgentTaskItem]) -> String? {
        if workspaces[root]?.hasConflict == true { return "Git 合并冲突" }
        let peers = tasks.filter { item in item.workingDirectory.flatMap { roots[$0] } == root }
        let running = peers.filter { $0.displayedState == .running }.count
        if running > 1 { return "\(running) 个任务同时运行，注意并行修改" }
        return peers.count > 1 ? "\(peers.count) 个任务共享工作树" : nil
    }
}

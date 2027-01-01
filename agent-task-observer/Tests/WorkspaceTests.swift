import Foundation

@main struct WorkspaceTests {
    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let root = dir.resolvingSymlinksInPath().path
        func fixture(_ args: [String], at path: String) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", path] + args
            p.environment = ["PATH":"/usr/bin:/bin", "HOME":root, "GIT_CONFIG_NOSYSTEM":"1"]
            try p.run(); p.waitUntilExit()
            precondition(p.terminationStatus == 0)
        }
        func write(_ path: String, _ value: String) throws {
            try Data(value.utf8).write(to: dir.appendingPathComponent(path))
        }
        let nested = dir.appendingPathComponent("src")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try fixture(["init", "-q", "-b", "sample"], at: root)
        try write("src/a b.swift", "before\n")
        try Data([0,1,2]).write(to: dir.appendingPathComponent("binary"))
        try fixture(["add", "--", "src/a b.swift", "binary"], at: root)
        try write("src/a b.swift", "after\n")
        try write("src/中文.txt", "new file\n")
        try write("src/:*.swift", "literal\n")
        try fm.createSymbolicLink(atPath: root + "/outside", withDestinationPath: "/etc/hosts")
        let scan = WorkspaceScan.collect([root,nested.path])
        guard let ws = scan.workspace(root) else { print("scan failure",scan.errors);exit(2) }
        precondition(ws.branch == "sample" && !ws.linked && scan.workspaces.count == 1)
        precondition(scan.workspace(nested.path)?.root == root)
        func get(_ path: String, _ area: WorkspaceChange.Area) -> WorkspaceChange {
            ws.changes.first { $0.path == path && $0.area == area }!
        }
        let staged = get("src/a b.swift",.staged), unstaged = get("src/a b.swift",.unstaged)
        precondition(staged.added == 1 && unstaged.deleted == 1 && unstaged.added == 1)
        precondition(ws.counts(.staged) == "  +1  −0" && ws.counts(.unstaged) == "  +1  −1")
        let a = try ws.patch(staged), b = try ws.patch(unstaged)
        precondition(a.contains("+before") && !a.contains("+after"))
        precondition(b.contains("-before") && b.contains("+after"))
        precondition(get("binary",.staged).binary)
        let chinese = try ws.patch(get("src/中文.txt",.untracked))
        precondition(chinese.contains("+new file"))
        precondition((try? ws.patch(get("outside",.untracked))) == nil)
        precondition((try? ws.patch(.init(path: "../escape", area:.untracked, status:"?"))) == nil)
        let second = root + "/linked"
        let gitDir = root + "/.git/worktrees/linked"
        try fm.createDirectory(atPath: second, withIntermediateDirectories: false)
        try fm.createDirectory(atPath: gitDir, withIntermediateDirectories: true)
        try write("linked/.git", "gitdir: \(gitDir)\n")
        try write(".git/worktrees/linked/gitdir", second + "/.git\n")
        try write(".git/worktrees/linked/commondir", "../..\n")
        try write(".git/worktrees/linked/HEAD", "ref: refs/heads/feature\n")
        let linked = try GitWorkspace.read(root: second)
        precondition(linked.linked && linked.branch == "feature")
        func item(_ id:String,_ path:String) -> AgentTaskItem {
            .init(id:id,sessionId:id,channel:.pi,modelName:"",reasoningEffort:"",tabLabel:"",title:"测试",detail:"",state:.running,terminalApp:.iterm2,terminalTargetId:id,orphanPid:nil,agentKind:"pi",workingDirectory:path)
        }
        let first = item("1",root), next = item("2",nested.path)
        precondition(scan.risk(root,tasks:[first,next])?.contains("同时运行") == true)
        precondition(scan.risk(root,tasks:[first,item("3",second)]) == nil)
        let blob = try GitWorkspace.git(root, ["rev-parse", ":src/a b.swift"])
        let oid = String(decoding: blob.dropLast(), as: UTF8.self)
        let index = Process(), pipe = Pipe()
        index.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        index.arguments = ["-C", root, "update-index", "--index-info"]
        index.environment = ["HOME":root,"PATH":"/usr/bin:/bin","GIT_CONFIG_NOSYSTEM":"1"]
        index.standardInput = pipe
        try index.run()
        pipe.fileHandleForWriting.write(Data("100644 \(oid) 2\tcollision\n100644 \(oid) 3\tcollision\n".utf8))
        pipe.fileHandleForWriting.closeFile()
        index.waitUntilExit()
        precondition(index.terminationStatus == 0)
        let conflict = WorkspaceScan.collect([root])
        precondition(conflict.workspace(root)?.hasConflict == true)
        precondition(conflict.risk(root, tasks: [first,next]) == "Git 合并冲突")
        print("PASS conflict precedence")
        print("PASS workspace: nested paths, linked worktree, staged/unstaged diff, binary, untracked, symlink, shared risk")
    }
}

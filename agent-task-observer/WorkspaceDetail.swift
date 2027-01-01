import AppKit
import SwiftUI

struct WorkspaceDetail: View {
    let task: AgentTaskItem
    let scan: WorkspaceScan
    let peers: [AgentTaskItem]
    let scanning: Bool
    @State private var selected: String?
    @State private var notice = ""

    var body: some View {
        if let path = task.workingDirectory {
            if let repo = scan.workspace(path) {
                let risk = scan.risk(repo.root, tasks: peers)
                let current = repo.changes.first { $0.id == selected }
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Label("\(repo.name) · \(repo.branch)", systemImage: "arrow.triangle.branch").font(.headline).lineLimit(1)
                        Text(repo.linked ? "关联 Worktree" : "主工作树").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(repo.summary).monospacedDigit()
                    }
                    Text(verbatim: repo.root).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    if path != repo.root { Text("会话目录：\(path)").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
                    if let risk {
                        Label(risk, systemImage: "exclamationmark.triangle.fill").foregroundStyle(repo.hasConflict ? Color.red : .orange)
                        let others = peers.filter { $0.id != task.id && scan.workspace($0.workingDirectory)?.root == repo.root }
                        if !others.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading) {
                                    ForEach(others) { peer in
                                        Text("同工作树：\(peer.tabLabel) · \(peer.title)").font(.caption).lineLimit(1)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(height: CGFloat(min(3, others.count)) * 20)
                        }
                    }
                    HStack {
                        Text("工作树变更不归属单个 Agent。按暂存状态分别统计文本行，不含子模块。")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Menu("打开 IDE") {
                            ForEach(Self.editors, id: \.id) { editor in
                                Button(editor.name) { open(repo, item: current, editor: editor.url) }
                            }
                            Divider()
                            Button("在 Finder 中显示") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: repo.root) }
                        }.fixedSize()
                    }
                    if !notice.isEmpty { Text(notice).foregroundStyle(.orange) }
                    if repo.changes.isEmpty {
                        Text("工作树干净").frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(.secondary)
                    } else {
                        HSplitView {
                            List(selection: $selected) {
                                ForEach(WorkspaceChange.Area.allCases, id: \.self) { area in
                                    let files = repo.changes.filter { $0.area == area }
                                    if !files.isEmpty {
                                        Section("\(area.rawValue) · \(files.count)\(repo.counts(area))") {
                                            ForEach(files) { file in
                                                VStack(alignment: .leading, spacing: 3) {
                                                    HStack(spacing: 5) {
                                                        Text(file.status).font(.system(.caption, design: .monospaced).bold())
                                                        Text(verbatim: (file.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                                    }
                                                    let folder = (file.path as NSString).deletingLastPathComponent
                                                    if !folder.isEmpty { Text(verbatim: folder).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary) }
                                                    if !file.counts.isEmpty { Text(file.counts).font(.caption.monospacedDigit()) }
                                                }.help(file.path).tag(file.id)
                                            }
                                        }
                                    }
                                }
                            }.listStyle(.inset).frame(minWidth: 145, idealWidth: 210, maxWidth: 360)
                            if let current {
                                PatchView(repo: repo, change: current, generation: scan.generation)
                                    .id(current.id).frame(minWidth: 230)
                            } else {
                                Text("选择左侧文件查看差异").foregroundStyle(.secondary).frame(minWidth: 230, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                }.onChange(of: repo.root) { _, _ in selected = nil; notice = "" }
                .onChange(of: selected) { _, _ in notice = "" }
            } else {
                Text(verbatim: path).textSelection(.enabled)
                Text(scan.errors[path] ?? scan.roots[path].flatMap { scan.errors[$0] } ?? (scanning ? "正在读取…" : "未识别 Git 工作树"))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("未取得可靠的会话目录，暂不展示变更").foregroundStyle(.secondary)
        }
    }

    private struct Editor { let id: String; let name: String; let url: URL }
    private static var editors: [Editor] {
        ["com.jetbrains.intellij.ce", "com.jetbrains.intellij", "com.microsoft.VSCode", "com.apple.dt.Xcode", "com.todesktop.230313mzl4w4u92"].compactMap { id in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            return Editor(id: id, name: app.deletingPathExtension().lastPathComponent, url: app)
        }
    }
    private func open(_ repo: GitWorkspace, item: WorkspaceChange?, editor: URL) {
        do {
            let url = try item.map { try repo.localFile($0) } ?? URL(fileURLWithPath: repo.root)
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init()) { _, error in
                if error != nil { DispatchQueue.main.async { notice = "无法打开，请检查 IDE 和目标文件" } }
            }
        } catch { notice = "文件已删除或不在工作树内，取消选择后可打开整个项目" }
    }
}

private struct PatchView: View {
    let repo: GitWorkspace
    let change: WorkspaceChange
    let generation: UUID
    @State private var patch = ""
    @State private var failure = ""
    @State private var lines = [String]()
    @State private var copied = false

    private func lineColor(_ line: String) -> Color {
        if line.hasPrefix("@@") { return .blue }
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .secondary }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .primary
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                Spacer()
                Button(copied ? "已复制" : "复制 Diff") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(patch, forType: .string)
                }.disabled(patch.isEmpty || !failure.isEmpty)
            }.padding(8)
            Divider()
            if !failure.isEmpty {
                Text(failure).foregroundStyle(.secondary).padding()
            } else if lines.isEmpty {
                ProgressView().controlSize(.small).padding()
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(lines.indices, id: \.self) { index in
                            let color = lineColor(lines[index])
                            Text(verbatim: lines[index]).fixedSize().foregroundStyle(color)
                                .background(color == .primary ? Color.clear : color.opacity(0.09))
                        }
                    }.font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(8)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Spacer(minLength: 0)
        }.task(id: generation) {
            let work = Task.detached(priority: .userInitiated) { try repo.patch(change) }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                guard !Task.isCancelled else { return }
                if patch != result {
                    let split = result.components(separatedBy: "\n")
                    guard split.count <= 10000 else { throw GitWorkspace.Issue.oversized }
                    lines = split
                    patch = result
                    copied = false
                }
                failure = ""
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
                patch = ""; lines = []
            }
        }
    }
}

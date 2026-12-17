import AppKit
import SwiftUI

// 每个 GitHub 搜索请求最多带 5 个 AND / OR / NOT，超了接口会报 Validation Failed。
let tags = [
    Tag(label: "总榜", icon: "flame.fill", query: nil),
    Tag(label: "AI 相关", icon: "sparkles", query: "ai OR llm"),
    Tag(label: "AI 办公", icon: "doc.text", query: "\"ai office\" OR ai-office OR \"ai ppt\" OR \"ai docs\" OR \"ai sheets\""),
    Tag(label: "画图", icon: "paintbrush", query: "画图 OR 生图 OR 绘图 OR text-to-image OR image-generation OR \"image generation\""),
    Tag(label: "AI 编程助手", icon: "chevron.left.forwardslash.chevron.right", query: "\"coding agent\" OR coding-agent OR \"code agent\" OR \"ai coding assistant\" OR \"ai programming\""),
    Tag(label: "AI 视频", icon: "film", query: "\"ai video\" OR ai-video OR \"video generation\" OR video-generation OR text-to-video"),
    Tag(label: "AI 智能体", icon: "cpu", query: "agent"),
]

struct Tag: Identifiable, Hashable {
    let label: String
    let icon: String
    /// nil 表示总榜：能用趋势页就用趋势页。
    let query: String?
    var id: String { label }

    /// 走搜索接口时用的关键词；总榜即全部仓库，按 star 排序。
    var searchQuery: String { query ?? "stars:>=1" }
}

enum Span: String, CaseIterable, Identifiable {
    case today = "今天", yesterday = "昨天", week = "最近7天", month = "最近一个月", all = "总时间"
    var id: String { rawValue }

    /// 趋势页支持的时间段。
    var trending: String? {
        switch self {
        case .today: "daily"
        case .week: "weekly"
        case .month: "monthly"
        default: nil
        }
    }

    /// 搜索接口只按“仓库创建时间”限定范围。
    var created: String? {
        switch self {
        case .today: "created:>=\(Fetcher.day(0))"
        case .yesterday: "created:\(Fetcher.day(1))"
        case .week: "created:>\(Fetcher.day(7))"
        case .month: "created:>\(Fetcher.day(30))"
        case .all: nil
        }
    }
}

struct Repo: Identifiable {
    let name: String
    let url: URL
    let desc: String
    let total: Int
    /// 时间段内新增的 star，只有趋势页能给。
    let gained: Int?
    let created: String?
    let lang: String?
    var id: String { name }
}

enum Fetcher {
    struct Failure: Error { let message: String }

    static func day(_ daysAgo: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date().addingTimeInterval(-Double(daysAgo) * 86400))
    }

    static func get(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw Failure(message: "GitHub 返回了错误（HTTP \(status)）\(detail == nil ? "" : "：\(detail!["message"] ?? "")")")
        }
        return data
    }

    static func search(_ query: String) async throws -> [Repo] {
        struct Item: Decodable {
            let full_name: String, html_url: String, description: String?, created_at: String
            let language: String?
            let stargazers_count: Int
        }
        struct Response: Decodable { let items: [Item] }

        let q = query.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))!
        let url = URL(string: "https://api.github.com/search/repositories?q=\(q)&sort=stars&order=desc&per_page=10")!
        return try JSONDecoder().decode(Response.self, from: try await get(url)).items.map {
            Repo(name: $0.full_name, url: URL(string: $0.html_url)!, desc: $0.description ?? "",
                 total: $0.stargazers_count, gained: nil, created: String($0.created_at.prefix(10)),
                 lang: $0.language)
        }
    }

    static func trending(since: String) async throws -> [Repo] {
        let html = String(decoding: try await get(URL(string: "https://github.com/trending?since=\(since)")!), as: UTF8.self)
        return try! NSRegularExpression(pattern: #"<article class="Box-row">.*?</article>"#, options: .dotMatchesLineSeparators)
            .matches(in: html, range: NSRange(html.startIndex..., in: html))
            .compactMap { m -> Repo? in
                guard let range = Range(m.range, in: html) else { return nil }
                let article = String(html[range])
                guard let path = first(#"<h2[^>]*>.*?href="/([^"]+)""#, article) else { return nil }
                let name = clean(path)
                let stars = { (p: String) in first(p, article).flatMap { Int($0.replacingOccurrences(of: ",", with: "")) } }
                let lang = first(#"itemprop="programmingLanguage"[^>]*>(.*?)</span>"#, article).map(clean)
                return Repo(name: name, url: URL(string: "https://github.com/\(name)")!,
                            desc: clean(first(#"<p class="col-9[^"]*">(.*?)</p>"#, article) ?? ""),
                            total: stars(#"href="/[^"]+/stargazers"[^>]*>.*?</svg>\s*([\d,]+)\s*</a>"#) ?? 0,
                            gained: stars(#"([\d,]+)\s+stars\s+(?:today|this week|this month)"#),
                            created: nil,
                            lang: lang?.isEmpty == true ? nil : lang)
            }
            .sorted { ($0.gained ?? 0) > ($1.gained ?? 0) }
            .prefix(10)
            .map { $0 }
    }

    static func first(_ pattern: String, _ text: String) -> String? {
        guard
            let m = try! NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators)
                .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let r = Range(m.range(at: m.numberOfRanges > 1 ? 1 : 0), in: text)
        else { return nil }
        return String(text[r])
    }

    static func clean(_ s: String) -> String {
        var s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// 返回项目列表和一行数据来源说明。
func fetch(_ tag: Tag?, _ keyword: String, _ span: Span) async throws -> ([Repo], String) {
    if keyword.isEmpty, tag?.query == nil, let since = span.trending {
        return (try await Fetcher.trending(since: since), "GitHub 趋势榜：\(span.rawValue)内新增 star 最多的项目")
    }
    var q = keyword.isEmpty ? tag!.searchQuery : keyword
    if let created = span.created { q += " " + created }
    let note = span.created == nil
        ? "GitHub 搜索：累计 star 最多的项目（搜索接口不提供新增 star）"
        : "GitHub 搜索：\(span.rawValue)内新建、按累计 star 排序（搜索接口不提供新增 star）"
    return (try await Fetcher.search(q), note)
}

func message(_ error: Error) -> String {
    if let f = error as? Fetcher.Failure {
        return f.message.lowercased().contains("rate limit")
            ? "GitHub 限制了请求频率（未登录每分钟约 10 次搜索），请等一分钟后再刷新"
            : f.message
    }
    let e = error as NSError
    return e.domain == NSURLErrorDomain ? "网络连接失败，请检查网络或代理后重试" : "加载失败：\(e.localizedDescription)"
}

@MainActor
final class Model: ObservableObject {
    @Published var tag: Tag = tags[1]
    @Published var span: Span = .month
    @Published var keyword = ""
    @Published var repos: [Repo] = []
    @Published var note = ""
    @Published var error: String?
    @Published var loading = false
    private var run = 0

    func pick(_ tag: Tag) {
        self.tag = tag
        if !keyword.isEmpty { keyword = "" }
        load()
    }

    func load() {
        run += 1
        let n = run, t = tag, kw = keyword.trimmingCharacters(in: .whitespaces), sp = span
        error = nil
        loading = true
        Task {
            do {
                let (repos, note) = try await fetch(t, kw, sp)
                // 过期的响应（期间又切换了条件）直接丢弃。
                if n == run { self.repos = repos; self.note = note }
            } catch {
                if n == run { self.error = message(error) }
            }
            if n == run { loading = false }
        }
    }
}

private enum Theme {
    static func adaptive(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    // 浅/深色均满足 WCAG AA 对比度（≥ 4.5:1）
    static let gold = adaptive(light: (0.60, 0.36, 0.00), dark: (0.96, 0.72, 0.25))
    static let silver = adaptive(light: (0.30, 0.34, 0.40), dark: (0.69, 0.73, 0.79))
    static let bronze = adaptive(light: (0.60, 0.29, 0.11), dark: (0.90, 0.58, 0.36))
    static let gainedFg = adaptive(light: (0.72, 0.26, 0.05), dark: (1.00, 0.56, 0.34))
    static let starFg = adaptive(light: (0.72, 0.46, 0.00), dark: (0.96, 0.76, 0.26))

    static let langColors: [String: Color] = [
        "Python": adaptive(light: (0.21, 0.45, 0.65), dark: (0.36, 0.64, 0.88)),
        "TypeScript": adaptive(light: (0.19, 0.47, 0.78), dark: (0.36, 0.66, 0.96)),
        "JavaScript": adaptive(light: (0.76, 0.61, 0.00), dark: (0.95, 0.87, 0.35)),
        "Swift": adaptive(light: (0.85, 0.27, 0.17), dark: (0.98, 0.43, 0.33)),
        "Go": adaptive(light: (0.00, 0.56, 0.72), dark: (0.18, 0.78, 0.92)),
        "Rust": adaptive(light: (0.70, 0.45, 0.32), dark: (0.87, 0.65, 0.52)),
        "C++": adaptive(light: (0.84, 0.22, 0.42), dark: (0.96, 0.40, 0.58)),
        "C": adaptive(light: (0.35, 0.35, 0.35), dark: (0.64, 0.68, 0.73)),
        "Java": adaptive(light: (0.62, 0.39, 0.08), dark: (0.85, 0.59, 0.24)),
        "Shell": adaptive(light: (0.25, 0.58, 0.16), dark: (0.54, 0.88, 0.32)),
        "Jupyter Notebook": adaptive(light: (0.78, 0.33, 0.05), dark: (0.94, 0.52, 0.22)),
    ]
}

private extension Repo {
    static let placeholders: [Repo] = (1...6).map { i in
        Repo(
            name: "owner-name/repository-placeholder-\(i)",
            url: URL(string: "https://github.com")!,
            desc: "正在加载 GitHub 热门项目的简要介绍与核心特性描述文本占位行",
            total: 12_800,
            gained: 640,
            created: "2026-01-01",
            lang: "Swift"
        )
    }
}

private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

struct RepoCard: View {
    let rank: Int
    let repo: Repo
    var isPlaceholder = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var copied = false

    private var splitName: (owner: String, name: String) {
        let parts = repo.name.split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : ("", repo.name)
    }

    private var rankColor: Color {
        switch rank {
        case 1: Theme.gold
        case 2: Theme.silver
        case 3: Theme.bronze
        default: .secondary
        }
    }

    private var accessibilitySummary: String {
        var parts = ["第 \(rank) 名，\(repo.name)"]
        if !repo.desc.isEmpty { parts.append(repo.desc) }
        if let lang = repo.lang { parts.append("语言 \(lang)") }
        if let gained = repo.gained { parts.append("新增 \(gained) star") }
        parts.append("共 \(repo.total) star")
        return parts.joined(separator: "，")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // 排名：前三名轻底高亮，其余纯等宽数字（去框套框）
            Text("\(rank)")
                .font(.system(size: 13, weight: rank <= 3 ? .bold : .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(rankColor)
                .frame(width: 26, height: 26)
                .background {
                    if rank <= 3 {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(rankColor.opacity(0.14))
                    }
                }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if !splitName.owner.isEmpty {
                        Text(splitName.owner + " /")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(splitName.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Text(repo.desc.isEmpty ? "暂无项目描述" : repo.desc)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if repo.lang != nil || repo.created != nil {
                    HStack(spacing: 12) {
                        if let lang = repo.lang {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Theme.langColors[lang] ?? Color.secondary)
                                    .frame(width: 8, height: 8)
                                Text(lang)
                            }
                        }
                        if let created = repo.created {
                            Label("\(created) 新建", systemImage: "calendar")
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 5) {
                if let gained = repo.gained {
                    HStack(spacing: 3) {
                        Image(systemName: "flame.fill").font(.system(size: 10))
                        Text("+\(gained.formatted())")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                    }
                    .foregroundStyle(Theme.gainedFg)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(Theme.gainedFg.opacity(0.12), in: Capsule())
                }
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.starFg)
                    Text(repo.total.formatted())
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
            }

            // 悬停或刚复制时展示快捷复制按钮（热区 26×26pt）
            if !isPlaceholder {
                Button {
                    copyToPasteboard(repo.url.absoluteString)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "link")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hovered || copied ? 1 : 0)
                .help(copied ? "已复制链接" : "复制仓库链接")
                .accessibilityLabel(copied ? "已复制仓库链接" : "复制 \(repo.name) 链接")
            }

            Image(systemName: "arrow.up.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? Color.accentColor : Color.secondary.opacity(0.45))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hovered ? Color.accentColor.opacity(0.06) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(hovered ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture {
            guard !isPlaceholder else { return }
            NSWorkspace.shared.open(repo.url)
        }
        .onHover { over in
            guard !isPlaceholder else { return }
            if reduceMotion {
                hovered = over
            } else {
                withAnimation(.easeOut(duration: 0.14)) { hovered = over }
            }
        }
        .contextMenu {
            if !isPlaceholder {
                Button { NSWorkspace.shared.open(repo.url) } label: {
                    Label("在浏览器中打开", systemImage: "safari")
                }
                Divider()
                Button { copyToPasteboard(repo.url.absoluteString) } label: {
                    Label("复制仓库链接", systemImage: "link")
                }
                Button { copyToPasteboard("git clone \(repo.url.absoluteString).git") } label: {
                    Label("复制 git clone 命令", systemImage: "terminal")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("点击在浏览器中打开仓库")
        .accessibilityAddTraits(.isButton)
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedTagBinding: Binding<Tag?> {
        Binding(
            get: { model.keyword.trimmingCharacters(in: .whitespaces).isEmpty ? model.tag : nil },
            set: { newTag in
                if let newTag { model.pick(newTag) }
            }
        )
    }

    private var viewTitle: String {
        let kw = model.keyword.trimmingCharacters(in: .whitespaces)
        return (kw.isEmpty ? model.tag.label : "搜索“\(kw)”") + " · " + model.span.rawValue
    }

    private var subtitle: String {
        var parts: [String] = []
        if model.note.hasPrefix("GitHub 趋势榜") {
            parts.append("趋势榜 · 按新增 star")
        } else if model.note.hasPrefix("GitHub 搜索") {
            parts.append("搜索 · 按累计 star")
        } else if !model.note.isEmpty {
            parts.append(model.note)
        }
        if !model.repos.isEmpty { parts.append("共 \(model.repos.count) 项") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selectedTagBinding) {
                Section("榜单分类") {
                    ForEach(tags) { tag in
                        Label(tag.label, systemImage: tag.icon)
                            .tag(tag)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 168, ideal: 186, max: 220)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.error {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                        Text(error)
                            .font(.system(size: 12.5))
                        Spacer()
                        Button("重试") { model.load() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(model.loading)
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 4)
                }

                if model.repos.isEmpty && model.loading {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(Repo.placeholders.enumerated()), id: \.offset) { idx, repo in
                                RepoCard(rank: idx + 1, repo: repo, isPlaceholder: true)
                            }
                        }
                        .padding(.horizontal, 18).padding(.vertical, 12)
                    }
                    .redacted(reason: .placeholder)
                    .allowsHitTesting(false)
                    .accessibilityLabel("正在加载 GitHub 热门项目")
                } else if model.repos.isEmpty && model.error == nil {
                    ContentUnavailableView {
                        Label("没有找到相关项目", systemImage: "tray")
                    } description: {
                        Text("可以换个关键词，或者把时间范围调大一些")
                    } actions: {
                        if !model.keyword.isEmpty {
                            Button("清空搜索") { model.pick(model.tag) }
                        } else if model.span != .all {
                            Button("查看总时间") { model.span = .all }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(model.repos.enumerated()), id: \.element.id) { idx, repo in
                                RepoCard(rank: idx + 1, repo: repo)
                            }
                        }
                        .padding(.horizontal, 18).padding(.vertical, 12)
                    }
                    .opacity(model.loading ? 0.6 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.loading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .navigationTitle(viewTitle)
        .navigationSubtitle(subtitle)
        .searchable(text: $model.keyword, placement: .toolbar, prompt: "搜索 GitHub 项目")
        .onSubmit(of: .search) { model.load() }
        .onChange(of: model.keyword) { oldVal, newVal in
            if !oldVal.trimmingCharacters(in: .whitespaces).isEmpty &&
                newVal.trimmingCharacters(in: .whitespaces).isEmpty {
                model.load()
            }
        }
        .onChange(of: model.span) { model.load() }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Picker("时间范围", selection: $model.span) {
                    ForEach(Span.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("时间范围")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.load() } label: {
                    if model.loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(model.loading)
                .help("刷新榜单（⌘R）")
                .accessibilityLabel("刷新榜单")
            }
        }
        .frame(minWidth: 820, minHeight: 580)
        .task { model.load() }
    }
}

struct GitHubTrendApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup("GitHub 热榜") {
            ContentView(model: model)
        }
        .defaultSize(width: 960, height: 680)
        .commands {
            CommandMenu("榜单") {
                Button("刷新") { model.load() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.loading)

                Divider()

                ForEach(Array(Span.allCases.enumerated()), id: \.element.id) { idx, span in
                    Button(span.rawValue) { model.span = span }
                        .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                }
            }
        }
    }
}

/// 命令行加 --selftest 时不开窗口，只跑一遍抓取并打印结果。
enum SelfTest {
    static func main() async {
        var failed = false
        func step(_ label: String, _ body: () async throws -> [Repo]) async {
            do {
                let repos = try await body()
                print("OK   \(label) -> \(repos.count) 个")
                for r in repos { print("     \(r.total)\(r.gained.map { " +\($0)" } ?? "")  \(r.name) \(r.created ?? "")| \(r.desc.prefix(50))") }
            } catch {
                failed = true
                print("FAIL \(label) -> \(message(error))")
            }
        }
        for since in ["daily", "weekly", "monthly"] {
            await step("趋势页 \(since)") { try await Fetcher.trending(since: since) }
        }
        for tag in tags where tag.query != nil {
            await step("\(tag.label) · 最近一个月") { try await fetch(tag, "", .month).0 }
            try? await Task.sleep(nanoseconds: 7_000_000_000)
        }
        // 走和应用里完全相同的 fetch()，这样界面用到的路径（含总榜的搜索回退）都被测到。
        for span in Span.allCases {
            await step("总榜 · \(span.rawValue)") {
                try await fetch(tags[0], "", span).0
            }
            try? await Task.sleep(nanoseconds: 7_000_000_000)
        }
        exit(failed ? 1 : 0)
    }
}

if CommandLine.arguments.contains("--selftest") {
    Task { await SelfTest.main() }
    dispatchMain()
}
GitHubTrendApp.main()

import Foundation

@main
struct ReviewTests {
    static func testSessionTitles() {
        func card(_ title: String, _ questions: [String]) -> ReviewSession {
            let e = DataCollector.HistoryEntry(kind: "pi", sessionId: "demo", project: "/tmp/work",
                                               title: title, updated: 0, archived: false)
            return ReviewSession(entry: e, turns: questions.reversed().map {
                ReviewTurn(entry: e, date: Date(), question: $0, answer: "")
            })
        }
        precondition(card("确认", ["hi", "确认。", "优化搜索", "继续"]).title == "优化搜索")
        precondition(card("项目归档", ["优化搜索"]).title == "项目归档")
        precondition(card("pi · demo", ["https://example.com/a", "继续"]).title == "work · 其他")
        precondition(card("Hi", ["https://example.com/123评估接入方案"]).title == "评估接入方案")
        precondition(card("确认", ["review https://example.com/demo/prs/123/diff"]).title == "demo PR #123 代码审查")
        var sample = card("hi", ["测试"])
        precondition(sample.statusLabel == "未归纳")
        sample.failed = true
        precondition(sample.statusLabel == "归纳失败")
    }

    static func testCache(_ home: URL, turns: [ReviewTurn], cards: [ReviewSession]) async throws {
        let date = turns[0].date
        let range = date.addingTimeInterval(-100)..<date.addingTimeInterval(1)
        let cache = ReviewCache(home: home, range: range)
        let saved = try await cache.saving(cards)
        precondition(saved.errors == 0 && saved.cards.allSatisfy { $0.saved != nil })
        let local = ReviewSession.make(turns)
        let reopened = ReviewCache(home: home, range: range).restore(local)
        precondition(ReviewSession.targets(reopened).isEmpty)
        for route in ReviewModel.allCases where route != .longCat {
            let isolated = ReviewCache(home: home, range: range, route: route)
            precondition(ReviewSession.targets(isolated.restore(local)).count == cards.count)
        }
        precondition(reopened.allSatisfy { $0.status == .active && $0.completion?.done == 1 })
        precondition(reopened[0].related == ["pi:s5"])
        for card in reopened {
            precondition(card.tasks.flatMap(\.sources).sorted() == Array(card.turns.indices))
        }
        let other = ReviewCache(home: home, range: date.addingTimeInterval(-90)..<range.upperBound)
        precondition(ReviewSession.targets(other.restore(local)).count == 9)
        let force = ReviewSession.targets(reopened, sessionID: reopened[1].id)
        precondition(force.count == 1 && force[0].id == reopened[1].id)
        let added = ReviewTurn(entry: turns[1].entry, date: date, question: "跟进", answer: "已验证")
        let incoming = ReviewSession.make(turns + [added])
        let incremental = ReviewSession.targets(cache.restore(incoming))
        precondition(incremental.count == 1 && incremental[0].id == added.entry.id)
        precondition(incremental[0].statusLabel == "有更新" && incremental[0].tasks.isEmpty)
        var amended = turns
        amended[0] = ReviewTurn(entry: turns[0].entry, date: date, question: turns[0].question, answer: "新回复")
        precondition(ReviewSession.targets(cache.restore(ReviewSession.make(amended))).map(\.id) == [turns[0].entry.id])
        var failed = cards[0]
        failed.failed = true
        try cache.save(failed, at: date)
        precondition(cache.restore(local)[0].saved == reopened[0].saved)
        let folder = home.appendingPathComponent("Library/Caches/AgentTaskObserver/review-v1")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        precondition(files.count == cards.count)
        for file in files {
            let info = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition(info[.posixPermissions] as? Int == 0o600)
            let json = try String(contentsOf: file, encoding: .utf8)
            precondition(!json.contains("记录0"))
        }
        try Data("bad".utf8).write(to: files[0])
        precondition(ReviewSession.targets(cache.restore(local)).count == 1)
    }

    static func testProgress(_ turn: ReviewTurn) async throws {
        let report = try await WorkReview.run([turn,turn], budget: 90000, progress: { _ in }) { _ in
            #"[{"title":"开发","result":"完成","status":"已完成","evidence":"已核实","sources":[0]},{"title":"测试","result":"缺测试环境","status":"已阻塞","evidence":"已核实","pending":"申请环境","sources":[1]}]"#
        }
        let card = ReviewSession.make([turn,turn], report: report)[0]
        precondition(card.status == .blocked && card.title == "测试")
        precondition(card.primary?.pending == "申请环境" && card.primary?.result == "缺测试环境")
        precondition(card.completion?.done == 1 && card.completion?.total == 2)
        var partial = card
        partial.failed = true
        precondition(partial.completion == nil && partial.needsSummary)
    }

    static func testChannels() throws {
        let msg = #"{"type":"message_end","message":{"role":"assistant","provider":"friday","model":"LongCat-Flash-Chat","stopReason":"stop","content":[{"type":"text","text":"ok"}]}}"#
        let data = Data(msg.utf8)
        let ok = try ReviewModel.piLongCat.decodeEvents(data)
        precondition(ok == "ok")
        precondition((try? ReviewModel.piDeepSeek.decodeEvents(data)) == nil)
        precondition((try? ReviewModel.piLongCat.decodeEvents(Data(msg.replacingOccurrences(of:"friday", with:"other").utf8))) == nil)
        precondition((try? ReviewModel.piLongCat.decodeEvents(Data(("{\"type\":\"tool_execution_start\"}\n" + msg).utf8))) == nil)
        let cat = """
        {"type":"system","subtype":"init","model":"deepseek-v4.1-flash","tools":[],"mcp_servers":[]}
        {"type":"result","is_error":false,"result":"2"}
        """
        let catResult = try ReviewModel.catPaw.decodeEvents(Data(cat.utf8))
        precondition(catResult == "2")
        let unsafe = cat.replacingOccurrences(of: "[]", with: "[\"shell\"]")
        precondition((try? ReviewModel.catPaw.decodeEvents(Data(unsafe.utf8))) == nil)
        for route in ReviewModel.allCases where route.viaPi {
            let flags = Set(route.arguments)
            precondition(flags.isSuperset(of: ["--no-tools", "--no-extensions", "--no-session", "--no-context-files", "--no-mcp"]))
        }
    }

    static func testTrust() {
        let suite = "ReviewTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(ReviewModel.allCases.allSatisfy { $0.requiresConfirmation(in: defaults) })
        ReviewModel.TrustChannel.friday.setTrusted(true, in: defaults)
        precondition(!ReviewModel.longCat.requiresConfirmation(in: defaults))
        precondition(!ReviewModel.deepSeek.requiresConfirmation(in: defaults))
        precondition(ReviewModel.piLongCat.requiresConfirmation(in: defaults))
        precondition(ReviewModel.catPaw.requiresConfirmation(in: defaults))
        ReviewModel.TrustChannel.piFriday.setTrusted(true, in: defaults)
        precondition(!ReviewModel.piDeepSeek.requiresConfirmation(in: defaults))
        precondition(ReviewModel.catPaw.requiresConfirmation(in: defaults))
        precondition(ReviewModel.piCodex.trustChannel == nil && ReviewModel.piCodex.requiresConfirmation(in: defaults))
        ReviewModel.TrustChannel.friday.setTrusted(false, in: defaults)
        precondition(ReviewModel.longCat.requiresConfirmation(in: defaults))
        precondition(!ReviewModel.piLongCat.requiresConfirmation(in: defaults))
    }

    static func main() async throws {
        testTrust()
        try testChannels()
        testSessionTitles()
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".pi/agent/sessions/project")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try testCatPawConfiguration(home)
        try testCatPawTrust(home)
        let data = """
        {"type":"session","id":"test","cwd":"/work"}
        {"type":"message","timestamp":"2024-12-31T23:59:59Z","message":{"role":"user","content":"old"}}
        {"type":"message","timestamp":"2025-01-01T00:00:00.000Z","message":{"role":"user","content":"排查故障"}}
        {"type":"message","timestamp":"2025-01-01T00:01:00Z","message":{"role":"assistant","content":"找到原因"}}
        {"type":"message","timestamp":"2025-01-01T21:01:00Z","message":{"role":"user","content":"实现新功能"}}
        {"type":"message","timestamp":"2025-01-02T00:00:00Z","message":{"role":"assistant","content":"out of range"}}
        {"type":"message","timestamp":"2025-01-02T10:11:00Z","message":{"role":"user","content":"later"}}
        """
        let file = root.appendingPathComponent("test.jsonl")
        try Data(data.utf8).write(to: file)
        let formatter = ISO8601DateFormatter()
        let start = formatter.date(from: "2025-01-01T00:00:00Z")!
        let rows = WorkReview.collect(home: home, range: start..<start.addingTimeInterval(86400))
        precondition(rows.count == 2 && rows[0].answer.isEmpty)
        precondition(rows[1].category == "故障排查" && rows[1].answer == "找到原因")
        precondition(rows[0].entry.id == rows[1].entry.id && !rows[0].approximate)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let week = ReviewPeriod.week.dates(now: start, calendar: calendar)
        precondition(week.0 == start.addingTimeInterval(-2*86400) && week.1 == start.addingTimeInterval(4*86400))
        let previous = ReviewPeriod.lastMonth.dates(now: start, calendar: calendar)
        precondition(previous.1 == start.addingTimeInterval(-86400))
        let bounds = ReviewPeriod.custom.range(start: start.addingTimeInterval(30),
                                               end: start.addingTimeInterval(75), calendar: calendar)
        precondition(bounds == start..<start.addingTimeInterval(60))
        let one = WorkReview.collect(home: home, range: bounds)
        precondition(one.count == 1 && one[0].answer.isEmpty)
        precondition(ReviewPeriod.custom.range(start: week.1, end: week.0, calendar: calendar).isEmpty)
        let estimated = root.appendingPathComponent("est.jsonl")
        try Data(#"{"type":"session","id":"est","cwd":"/work"}"#.utf8).write(to: estimated)
        try fm.setAttributes([.modificationDate: start], ofItemAtPath: estimated.path)
        precondition(WorkReview.collect(home: home, range: bounds).count == 1)
        let optional = WorkReview.collect(home: home, range: bounds, includeEstimated: true)
        precondition(optional.filter(\.approximate).count == 1)
        precondition(ReviewSession.make(rows).count == 1)
        precondition(ReviewSession.make(rows)[0].status == .unknown)
        let valid = #"[{"title":"工作","result":"待确认","pending":"","sources":[1,0]}]"#
        let groups = try WorkReview.decode(valid, count: 2)
        precondition(groups.count == 1)
        precondition((try? WorkReview.decode(valid, count: 3)) == nil)
        precondition((try? WorkReview.decode(valid.replacingOccurrences(of: "1,0", with: "0,0"), count: 2)) == nil)
        let mixed = #"[{"title":"工作","result":"待确认","sources":["1",0]}]"#
        let tolerant = try WorkReview.decode("~~~json\n" + mixed + "\n~~~", count: 2)
        precondition(tolerant[0].pending.isEmpty && tolerant[0].sources == [1,0])
        precondition((try? WorkReview.decode(mixed, count: 1)) == nil)
        let truncated = Data(#"{"choices":[{"finish_reason":"length","message":{"content":"["}}]}"#.utf8)
        do { _ = try WorkReview.responseText(truncated); fatalError("accepted truncated output") }
        catch WorkReview.Failure.truncated {}
        var turns = [ReviewTurn]()
        for i in 0..<64 {
            let session = i % 9
            let entry = DataCollector.HistoryEntry(kind: "pi", sessionId: "s\(session)",
                project: "p\(session % 5)", title: "history", updated: 0, archived: false)
            turns.append(ReviewTurn(entry: entry, date: start.addingTimeInterval(Double(-i)),
                                    question: "记录\(i)", answer: "已核实"))
        }
        func reply(_ batch: [WorkReview.Input]) throws -> String {
            let bySession = Dictionary(grouping: batch, by: \.session)
            let groups: [[String: Any]] = bySession.map { _, input in
                ["title":"同一主题", "result":"部分完成", "sources":input.map(\.id),
                 "category":"测试验证", "tags":["隔离测试"], "status":"进行中", "evidence":"已核实",
                 "steps":[["name":"测试","status":"已完成"],["name":"验收","status":"待验证"]]]
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: groups), as: UTF8.self)
        }
        var calls = 0
        let normal = try await WorkReview.run(turns, budget: 90000, progress: { _ in }) { batch in
            calls += 1
            precondition(batch.count == 64 && Set(batch.map(\.session)).count == 9)
            precondition(batch.prefix(8).map(\.question) == [63,54,45,36,27,18,9,0].map { "记录\($0)" })
            return try reply(batch)
        }
        precondition(calls == 1 && normal.groups.count == 9 && normal.processed == 64)
        let cards = ReviewSession.make(turns, report: normal)
        precondition(cards.count == 9 && cards.flatMap(\.turns).count == 64)
        precondition(cards[0].related == ["pi:s5"] && cards[4].related.isEmpty)
        precondition(cards.allSatisfy { $0.category == "测试验证" && $0.tags.contains("隔离测试") })
        precondition(cards.allSatisfy { $0.status == .active && $0.completion?.done == 1 && $0.completion?.total == 2 })
        try await testCache(home, turns: turns, cards: cards)
        try await testProgress(turns[0])
        let unverified = try await WorkReview.run([turns[0]], budget: 90000, progress: { _ in }) { _ in
            #" [{"title":"未核实","result":"完成","status":"已完成","evidence":"没有这句话","sources":[0]}] "#
        }
        precondition(unverified.groups.first?.status == .unknown)
        precondition(ReviewSession.make([turns[0]], report: unverified)[0].statusLabel == "进度未知")
        precondition(cards[0].title == "同一主题" && cards[0].statusLabel == "进行中")
        let mixedSessions = [turns[0], turns[5]]
        var mixedCalls = 0
        let repaired = try await WorkReview.run(mixedSessions, budget: 90000, progress: { _ in }) { input in
            mixedCalls += 1
            if mixedCalls == 1 { return valid }
            return try reply(input)
        }
        precondition(mixedCalls == 3 && repaired.groups.count == 2)
        precondition(ReviewSession.make(mixedSessions, report: repaired).allSatisfy { $0.tasks.count == 1 })
        for group in normal.groups {
            precondition(Set(group.sources.map { turns[$0].entry.project }).count == 1)
        }
        precondition(normal.groups.flatMap(\.sources).sorted() == Array(turns.indices))
        calls = 0
        let recovered = try await WorkReview.run(turns, budget: 90000, progress: { _ in }) { batch in
            calls += 1
            if calls == 1 { return "[]" }
            return try reply(batch)
        }
        precondition(calls == 3 && recovered.failed.isEmpty && recovered.processed == 64)
        calls = 0
        let partial = try await WorkReview.run(turns, budget: 90000, progress: { _ in }) { batch in
            calls += 1
            return calls == 2 ? try reply(batch) : "bad JSON"
        }
        precondition(calls == 3 && !partial.failed.isEmpty && !partial.groups.isEmpty)
        precondition((partial.groups.flatMap(\.sources) + Array(partial.failed)).sorted() == Array(turns.indices))
        calls = 0
        let split = try await WorkReview.run(turns, budget: 90000, progress: { _ in }) { batch in
            calls += 1
            if calls <= 2 { return try WorkReview.responseText(truncated) }
            return try reply(batch)
        }
        precondition(calls == 5 && split.failed.isEmpty)
        precondition(split.groups.flatMap(\.sources).sorted() == Array(turns.indices))
        calls = 0
        let capped = try await WorkReview.run(turns, budget: 90000, progress: { _ in }) { _ in
            calls += 1
            throw WorkReview.Failure.truncated
        }
        precondition(calls == 15 && capped.failed == Set(turns.indices))
        calls = 0
        let single = try await WorkReview.run([turns[0]], budget: 90000, progress: { _ in }) { _ in
            calls += 1
            throw WorkReview.Failure.truncated
        }
        precondition(calls == 1 && single.failed == [0])
        calls = 0
        let limited = try await WorkReview.run(turns, budget: 900, progress: { _ in }) { _ in
            calls += 1
            throw WorkReview.Failure.http(429)
        }
        precondition(calls == 1 && limited.failed.count == 64)
        print("ReviewTests passed: 9 sessions / 64 records / 5 projects; recovery and partial results")
    }

    private static func configureCatPaw(_ address: String, home: URL) throws -> URL {
        let file = home.appendingPathComponent("Library/Application Support/AgentTaskObserver/catpaw.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["baseURL": address]).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    static func testCatPawConfiguration(_ home: URL) throws {
        precondition(CatPawEndpoint.load(home: home) == nil)
        for bad in ["", "http://one.invalid", "https://localhost", "https://127.0.0.1",
                    "https://u@one.invalid", "https://one.invalid/path", "https://one.invalid?x",
                    "https://one.invalid#x", "https://one.invalid\n", "https://one.invalid:8080"] {
            _ = try configureCatPaw(bad, home: home)
            precondition(CatPawEndpoint.load(home: home) == nil)
        }
        let fm = FileManager.default
        let file = try configureCatPaw("https://ONE.invalid/", home: home)
        let endpoint = CatPawEndpoint.load(home: home)!
        precondition(endpoint.baseURL == "https://one.invalid")
        precondition(ReviewModel.catPaw.destination(catPaw: endpoint).contains(endpoint.baseURL))
        precondition((try? CatPawEndpoint.requireCurrent(endpoint, home: home)) == endpoint)
        precondition((try? CatPawEndpoint.requireCurrent(nil, home: home)) == nil)
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        precondition(CatPawEndpoint.load(home: home) == nil)
        let original = try configureCatPaw(endpoint.baseURL, home: home)
        let target = original.appendingPathExtension("saved")
        try fm.moveItem(at: original, to: target)
        try fm.createSymbolicLink(at: original, withDestinationURL: target)
        precondition(CatPawEndpoint.load(home: home) == nil)
        try fm.removeItem(at: original)
        precondition((try? CatPawEndpoint.requireCurrent(endpoint, home: home)) == nil)
        print("PASS CatPaw local configuration, HTTPS origin, permissions, missing and invalid files")
    }

    static func testCatPawTrust(_ home: URL) throws {
        let suite = "ReviewTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = try configureCatPaw("https://one.invalid", home: home)
        let first = CatPawEndpoint.load(home: home)!
        let channel = ReviewModel.TrustChannel.catPaw
        func needsPrompt(_ endpoint: CatPawEndpoint?) -> Bool {
            ReviewModel.catPaw.requiresConfirmation(in: defaults, catPaw: endpoint)
        }
        defaults.set(true, forKey: "review.confirmation.trusted.CatPaw")
        precondition(needsPrompt(first))
        channel.setTrusted(true, in: defaults, catPaw: first)
        precondition(!needsPrompt(first) && needsPrompt(nil))
        _ = try configureCatPaw("https://two.invalid", home: home)
        let second = CatPawEndpoint.load(home: home)!
        precondition(needsPrompt(second))
        precondition((try? CatPawEndpoint.requireCurrent(first, home: home)) == nil)
        channel.setTrusted(true, in: defaults, catPaw: second)
        precondition(!needsPrompt(second) && needsPrompt(first))
        channel.setTrusted(false, in: defaults)
        precondition(needsPrompt(second))
        print("PASS CatPaw legacy trust, address change, stale confirmation, rebinding and revocation")
    }
}

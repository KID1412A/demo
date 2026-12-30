import Foundation

@main
struct ReviewTests {
    static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".pi/agent/sessions/project")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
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
            let byProject = Dictionary(grouping: batch, by: \.project)
            let groups: [[String: Any]] = byProject.map { project, input in
                ["title":"项目\(project)", "result":"完成", "sources":input.map(\.id)]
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
        precondition(calls == 1 && normal.groups.count == 5 && normal.processed == 64)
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
}

import Foundation
import Testing
@testable import SturtBarCore

@Suite(.serialized)
struct CostUsageWindowMoveTests {
    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a date change does not reread unchanged files`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)], at: 0)
        try logs.write("b", [logs.line("two", day: -3, tokens: 2222)], at: -3)
        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 3333)

        try logs.alterUnseen("a", from: "1111", to: "9111")
        try logs.alterUnseen("b", from: "2222", to: "9222")

        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 3333)
        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 3333)
        #expect(try logs.scan(day: 2).summary?.totalInputTokens == 3333)
        #expect(try logs.scan(day: 9).summary?.totalInputTokens == 3333)
    }

    @Test
    func `a date change reads only the appended bytes of a grown transcript`() throws {
        let logs = try WindowMoveLogs(lane: .claude)
        defer { logs.cleanup() }
        let padding = (0..<40).map { logs.line("pad\($0)", day: 0, tokens: 1000) }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)] + padding, at: 0)
        _ = try logs.scan(day: 0)

        try logs.alterUnseen("a", from: "1111", to: "9111")
        try logs.append("a", [logs.line("two", day: 1, tokens: 2222)], at: 1)

        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 43333)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a date change rescans inside the refresh interval`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)], at: 0)
        _ = try logs.scan(day: 0)
        try logs.append("a", [logs.line("two", day: 0, tokens: 2222)], at: 0)

        #expect(try logs.scan(day: 0, refreshInterval: 1_000_000).summary?.totalInputTokens == 1111)
        #expect(try logs.scan(day: 1, refreshInterval: 1_000_000).summary?.totalInputTokens == 3333)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `rows dated past the saved window are counted once the window reaches them`(
        lane: WindowMoveLogs.Lane) throws
    {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        let lines = [
            logs.line("now", day: 0, tokens: 1000),
            logs.line("ahead", day: 4, tokens: 2000),
            logs.line("later", day: 6, tokens: 4000),
        ]
        try logs.write("a", lines, at: 0)

        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 1000)
        for day in 1...8 {
            try logs.expectMatchesFullScan(day: day)
        }
        #expect(try logs.scan(day: 8).summary?.totalInputTokens == 7000)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a long-lived file never keeps rows older than the window`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("d0", day: 0, tokens: 1000)], at: 0)
        for day in 1...45 {
            try logs.append("a", [logs.line("d\(day)", day: day, tokens: 1000 + day)], at: day)
            try logs.expectMatchesFullScan(day: day)
        }
        #expect(logs.savedDayKeys().count == 31)
        #expect(logs.savedDayKeys().min() == logs.dayKey(45 - 30))
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases, [3, 29, 30, 31, 45])
    func `a gap between scans matches a full scan`(lane: WindowMoveLogs.Lane, gap: Int) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("quiet", (-20...0).map { logs.line("q\($0)", day: $0, tokens: 1000) }, at: 0)
        try logs.write("busy", (-20...0).map { logs.line("b\($0)", day: $0, tokens: 2000) }, at: 0)
        try logs.expectMatchesFullScan(day: 0)

        try logs.append("busy", [logs.line("back", day: gap, tokens: 4000)], at: gap)
        try logs.write("new", [logs.line("new", day: gap, tokens: 5000)], at: gap)
        try logs.expectMatchesFullScan(day: gap)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases, [0, 1])
    func `changing the history length matches a full scan`(lane: WindowMoveLogs.Lane, step: Int) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", (-28...0).map { logs.line("a\($0)", day: $0, tokens: 1000) }, at: 0)
        try logs.write("b", (-28 ... -12).map { logs.line("b\($0)", day: $0, tokens: 2000) }, at: -12)

        for (index, historyDays) in [30, 7, 14, 1, 30, 7].enumerated() {
            try logs.expectMatchesFullScan(day: index * step, historyDays: historyDays)
        }
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a clock that jumps ahead and back matches a full scan`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", (-28...0).map { logs.line("a\($0)", day: $0, tokens: 1000) }, at: 0)
        try logs.expectMatchesFullScan(day: 0)

        try logs.append("a", [logs.line("jump", day: 10, tokens: 2000)], at: 10)
        try logs.expectMatchesFullScan(day: 10)
        try logs.append("a", [logs.line("back", day: 1, tokens: 4000)], at: 1)
        try logs.expectMatchesFullScan(day: 1, historyDays: 5)
        for day in 2...12 {
            try logs.expectMatchesFullScan(day: day)
        }
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases, [-543, 0, 543])
    func `a cache saved under another calendar matches a full scan`(lane: WindowMoveLogs.Lane, years: Int) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", (-20...0).map { logs.line("a\($0)", day: $0, tokens: 1000) }, at: 0)
        _ = try logs.scan(day: 0)
        try logs.moveCacheToAnotherCalendar(years: years)

        try logs.expectMatchesFullScan(day: 1)
        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 21000)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `files changed between scans match a full scan`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        let names = ["same", "appended", "partial", "replaced", "truncated", "regrown", "deleted"]
        for name in names {
            try logs.write(name, (0..<4).map { logs.line("\(name)\($0)", day: 0, tokens: 1000 + $0) }, at: 0)
        }
        try logs.expectMatchesFullScan(day: 0)

        try logs.append("appended", [logs.line("appended4", day: 1, tokens: 2000)], at: 1)
        let split = logs.line("partial4", day: 1, tokens: 2100)
        try logs.append("partial", raw: String(split.prefix(60)), at: 1)
        try logs.write("replaced", (0..<6).map { logs.line("swapped\($0)", day: 1, tokens: 3000) }, at: 1)
        try logs.rewriteInPlace("truncated", [logs.line("truncated0", day: 0, tokens: 1000)], at: 1)
        try logs.rewriteInPlace("regrown", (0..<6).map { logs.line("rewrote\($0)", day: 1, tokens: 4000) }, at: 1)
        try logs.delete("deleted")
        try logs.write("created", [logs.line("created0", day: 1, tokens: 5000)], at: 1)
        try logs.expectMatchesFullScan(day: 1)

        try logs.append("partial", raw: String(split.dropFirst(60)) + "\n", at: 2)
        try logs.expectMatchesFullScan(day: 2)
        try logs.expectMatchesFullScan(day: 3)
    }

    @Test(arguments: [0, 1])
    func `a transcript rewritten in place and grown is read again in full`(nextDay: Int) throws {
        let logs = try WindowMoveLogs(lane: .claude)
        defer { logs.cleanup() }
        let lines = (0..<30).map { logs.line("m\($0)", day: 0, tokens: 1000 + $0) }
        try logs.write("a", lines, at: 0)
        _ = try logs.scan(day: 0)

        let kept = lines.enumerated().filter { $0.offset != 5 }.map(\.element)
        let added = (0..<3).map { logs.line("n\($0)", day: nextDay, tokens: 2000) }
        try logs.rewriteInPlace("a", kept + added, at: nextDay)

        try logs.expectMatchesFullScan(day: nextDay)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a file replaced with the same size and date is read again`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)], at: 0)
        _ = try logs.scan(day: 0)

        let modified = try logs.modificationDate("a")
        try logs.write("a", [logs.line("two", day: 0, tokens: 2222)], at: 0)
        try logs.setModificationDate("a", modified)

        try logs.expectMatchesFullScan(day: 1)
        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 2222)
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a file that could not be read is retried after a date change`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)], at: 0)
        try logs.setReadable("a", false)
        #expect(try logs.scan(day: 0).data.isEmpty)
        try logs.setReadable("a", true)

        try logs.expectMatchesFullScan(day: 1)
        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 1111)
    }

    @Test
    func `a repeated row survives its winning copy leaving the window`() throws {
        let logs = try WindowMoveLogs(lane: .claude)
        defer { logs.cleanup() }
        try logs.write("a-winner", [logs.line("shared", day: -29, tokens: 1000)], at: 0)
        try logs.write("b-copy", [logs.line("shared", day: -20, tokens: 3000)], at: 0)
        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 1000)

        for day in 1...4 {
            try logs.expectMatchesFullScan(day: day)
        }
        #expect(try logs.scan(day: 4).summary?.totalInputTokens == 3000)
    }

    @Test(arguments: [true, false])
    func `a row whose last copy is dated earlier matches a full scan`(appended: Bool) throws {
        let logs = try WindowMoveLogs(lane: .claude)
        defer { logs.cleanup() }
        let newer = logs.line("shared", day: -20, tokens: 3000)
        let older = logs.line("shared", day: -29, tokens: 1000)
        if appended {
            try logs.write("a", [newer], at: 0)
            _ = try logs.scan(day: 0)
            try logs.append("a", [older], at: 0)
        } else {
            try logs.write("a", [newer, older], at: 0)
        }
        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 1000)

        for day in 1...4 {
            try logs.expectMatchesFullScan(day: day)
        }
        #expect(try logs.scan(day: 4).summary?.totalInputTokens == 3000)
    }

    @Test
    func `codex running totals carry across days and appends`() throws {
        let logs = try WindowMoveLogs(lane: .codex)
        defer { logs.cleanup() }
        func total(day: Int, tokens: Int) -> String {
            #"{"type":"event_msg","timestamp":"\#(logs.timestamp(day))","payload":{"type":"token_count","#
                + #""info":{"total_token_usage":{"input_tokens":\#(tokens),"output_tokens":\#(tokens / 10)}}}}"#
        }
        let lines = [
            #"{"type":"turn_context","payload":{"model":"gpt-5.5"}}"#,
            total(day: -29, tokens: 1000),
            total(day: -28, tokens: 3000),
            total(day: 0, tokens: 7000),
        ]
        try logs.write("a", lines, at: 0)

        for day in 0...3 {
            try logs.expectMatchesFullScan(day: day)
        }
        try logs.append("a", [total(day: 4, tokens: 15000)], at: 4)
        try logs.expectMatchesFullScan(day: 4)
        let report = try logs.scan(day: 4)
        #expect(report.summary?.totalInputTokens == 12000)
        #expect(report.data.flatMap { $0.modelsUsed ?? [] } == ["gpt-5.5", "gpt-5.5"])
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases)
    func `a cache saved by an earlier release still loads and is reread once`(lane: WindowMoveLogs.Lane) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1111)], at: 0)
        _ = try logs.scan(day: 0)
        try logs.downgradeCache()
        try logs.alterUnseen("a", from: "1111", to: "2222")

        #expect(try logs.scan(day: 0).summary?.totalInputTokens == 1111)
        #expect(try logs.scan(day: 1).summary?.totalInputTokens == 2222)
        try logs.alterUnseen("a", from: "2222", to: "3333")
        #expect(try logs.scan(day: 2).summary?.totalInputTokens == 2222)
    }

    @Test
    func `saved claude rows pick up current names and prices when the date changes`() throws {
        let logs = try WindowMoveLogs(lane: .claude)
        defer { logs.cleanup() }
        let lines = [
            logs.line("dated", day: 0, tokens: 1000, model: "claude-opus-5-20260101"),
            logs.line("free", day: 0, tokens: 1000, model: "claude-opus-5"),
            logs.line("gone", day: 0, tokens: 1000, model: "claude-mystery-9"),
        ]
        try logs.write("a", lines, at: 0)
        _ = try logs.scan(day: 0)

        var cache = logs.savedCache()
        for (path, file) in cache.files {
            cache.files[path]?.claudeRows = file.claudeRows?.map { row in
                var row = row
                if row.messageId == "msg_dated" { row.model = "claude-opus-5-20260101" }
                if row.messageId == "msg_free" { row.costNanos = 0 }
                if row.messageId == "msg_gone" { (row.costNanos, row.costPriced) = (5000, true) }
                return row
            }
        }
        CostUsageCacheIO.save(cache: cache, cacheRoot: logs.cacheRoot)
        try logs.expectMatchesFullScan(day: 1, renamed: ["claude-opus-5-20260101"])
    }

    @Test
    func `saved codex model names merge under their current name`() throws {
        let logs = try WindowMoveLogs(lane: .codex)
        defer { logs.cleanup() }
        try logs.write("a", [logs.line("one", day: 0, tokens: 1000, model: "gpt-5.5")], at: 0)
        try logs.write("b", [logs.line("two", day: 0, tokens: 2000, model: "gpt-5.5")], at: 0)
        _ = try logs.scan(day: 0)

        var cache = logs.savedCache()
        let (path, file) = try #require(cache.files.min { $0.key < $1.key })
        cache.files[path]?.days = file.days.mapValues { ["gpt-5.5-2026-04-01": $0["gpt-5.5"] ?? []] }
        CostUsageCacheIO.save(cache: cache, cacheRoot: logs.cacheRoot, provider: .codex)

        let report = try logs.scan(day: 1)
        #expect(try report.data == logs.fullScan(day: 1).report.data)
        #expect(report.data.first?.modelsUsed == ["gpt-5.5"])
    }

    @Test(arguments: WindowMoveLogs.Lane.allCases, 0..<6)
    func `random histories match a full scan`(lane: WindowMoveLogs.Lane, seed: Int) throws {
        let logs = try WindowMoveLogs(lane: lane)
        defer { logs.cleanup() }
        var random = SeededGenerator(state: UInt64(seed) &* 7919 &+ 17)
        let names = ["a", "b", "c", "d"]
        var day = 0
        var historyDays = 30
        var serial = 0

        func lines(_ count: Int) -> [String] {
            (0..<count).map { _ in
                serial += 1
                let repeated = Int.random(in: 0..<4, using: &random) == 0
                let id = repeated ? "r\(Int.random(in: 0..<6, using: &random))" : "u\(serial)"
                let offset = [0, 0, 0, 0, -1, -2, -9, 1, 2, 5].randomElement(using: &random) ?? 0
                return logs.line(id, day: day + offset, tokens: 1000 + serial)
            }
        }

        for _ in 0..<40 {
            day += [0, 0, 1, 1, 1, 2, 9, 33, -1, -4].randomElement(using: &random) ?? 1
            if Int.random(in: 0..<8, using: &random) == 0 {
                historyDays = [1, 7, 14, 30].randomElement(using: &random) ?? 30
            }
            let name = names.randomElement(using: &random) ?? "a"
            let count = Int.random(in: 1...5, using: &random)
            switch logs.exists(name) ? Int.random(in: 0..<10, using: &random) : 9 {
            case 0: try logs.delete(name)
            case 1: try logs.rewriteInPlace(name, lines(count), at: day)
            case 2: try logs.write(name, lines(count), at: day)
            case 3, 4: break
            case 5...8: try logs.append(name, lines(count), at: day)
            default: try logs.write(name, lines(count), at: day)
            }
            if Int.random(in: 0..<4, using: &random) != 0 {
                try logs.expectMatchesFullScan(day: day, historyDays: historyDays)
            }
        }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        self.state &+= 0x9E37_79B9_7F4A_7C15
        var value = self.state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

final class WindowMoveLogs {
    enum Lane: CaseIterable {
        case claude
        case codex
    }

    let lane: Lane
    let root: URL
    let cacheRoot: URL
    private let logsRoot: URL
    private let start: Date
    private var writes = 0

    init(lane: Lane) throws {
        self.lane = lane
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-window-\(UUID().uuidString)", isDirectory: true)
        self.logsRoot = self.root.appendingPathComponent("logs", isDirectory: true)
        self.cacheRoot = self.root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: self.logsRoot, withIntermediateDirectories: true)
        let parts = DateComponents(year: 2026, month: 3, day: 10, hour: 12)
        self.start = try #require(Calendar.current.date(from: parts))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: self.root)
    }

    func date(_ day: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: day, to: self.start) ?? self.start
    }

    func dayKey(_ day: Int) -> String {
        CostUsageScanner.CostUsageDayRange.dayKey(from: self.date(day))
    }

    func timestamp(_ day: Int) -> String {
        ISO8601DateFormatter().string(from: self.date(day))
    }

    func line(_ id: String, day: Int, tokens: Int, model: String? = nil) -> String {
        switch self.lane {
        case .claude:
            #"{"type":"assistant","timestamp":"\#(self.timestamp(day))","requestId":"req_\#(id)","sessionId":"s","#
                + #""message":{"id":"msg_\#(id)","model":"\#(model ?? "claude-opus-5")","#
                + #""usage":{"input_tokens":\#(tokens),"output_tokens":5}}}"#
        case .codex:
            #"{"type":"event_msg","timestamp":"\#(self.timestamp(day))","id":"\#(id)","payload":{"type":"token_count","#
                + #""info":{"model":"\#(model ?? "gpt-5.1-codex")","#
                + #""last_token_usage":{"input_tokens":\#(tokens),"output_tokens":5}}}}"#
        }
    }

    func write(_ name: String, _ lines: [String], at day: Int) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: self.url(name), options: .atomic)
        try self.touch(name, day)
    }

    func append(_ name: String, _ lines: [String], at day: Int) throws {
        try self.append(name, raw: lines.joined(separator: "\n") + "\n", at: day)
    }

    func append(_ name: String, raw: String, at day: Int) throws {
        let handle = try FileHandle(forWritingTo: self.url(name))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(raw.utf8))
        try handle.close()
        try self.touch(name, day)
    }

    func rewriteInPlace(_ name: String, _ lines: [String], at day: Int) throws {
        try self.overwrite(name, lines.joined(separator: "\n") + "\n")
        try self.touch(name, day)
    }

    func alterUnseen(_ name: String, from: String, to: String) throws {
        let modified = try self.modificationDate(name)
        let text = try String(contentsOf: self.url(name), encoding: .utf8)
        let altered = text.replacingOccurrences(of: "\"input_tokens\":\(from)", with: "\"input_tokens\":\(to)")
        try #require(altered != text && altered.utf8.count == text.utf8.count)
        try self.overwrite(name, altered)
        try self.setModificationDate(name, modified)
    }

    func delete(_ name: String) throws {
        try FileManager.default.removeItem(at: self.url(name))
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: self.url(name).path)
    }

    func modificationDate(_ name: String) throws -> Date {
        let attributes = try FileManager.default.attributesOfItem(atPath: self.url(name).path)
        return try #require(attributes[.modificationDate] as? Date)
    }

    func setModificationDate(_ name: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: self.url(name).path)
    }

    func setReadable(_ name: String, _ readable: Bool) throws {
        let permissions = readable ? 0o600 : 0o000
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: self.url(name).path)
    }

    func scan(day: Int, historyDays: Int = 30, refreshInterval: TimeInterval = 0) throws -> CostUsageDailyReport {
        try self.load(
            day: day,
            historyDays: historyDays,
            refreshInterval: refreshInterval,
            cacheRoot: self.cacheRoot)
    }

    func fullScan(day: Int, historyDays: Int = 30) throws -> (report: CostUsageDailyReport, cache: CostUsageCache) {
        let freshRoot = self.root.appendingPathComponent("fresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: freshRoot) }
        let report = try self.load(day: day, historyDays: historyDays, refreshInterval: 0, cacheRoot: freshRoot)
        return (report, self.savedCache(at: freshRoot))
    }

    func expectMatchesFullScan(
        day: Int,
        historyDays: Int = 30,
        renamed: Set<String> = [],
        sourceLocation: SourceLocation = #_sourceLocation) throws
    {
        let report = try self.scan(day: day, historyDays: historyDays)
        let full = try self.fullScan(day: day, historyDays: historyDays)
        let saved = self.savedCache()

        #expect(report.data == full.report.data, "day \(day)", sourceLocation: sourceLocation)
        #expect(report.summary == full.report.summary, "day \(day)", sourceLocation: sourceLocation)
        #expect(saved.days == full.cache.days, "day \(day)", sourceLocation: sourceLocation)
        #expect(saved.files.keys.sorted() == full.cache.files.keys.sorted(), sourceLocation: sourceLocation)
        for (path, file) in full.cache.files {
            #expect(saved.files[path]?.claudeRows == file.claudeRows, "day \(day)", sourceLocation: sourceLocation)
            #expect(saved.files[path]?.days == file.days, "day \(day)", sourceLocation: sourceLocation)
        }
        #expect(report.data.flatMap { $0.modelsUsed ?? [] }.allSatisfy { !renamed.contains($0) })
    }

    func savedCache() -> CostUsageCache {
        self.savedCache(at: self.cacheRoot)
    }

    func savedDayKeys() -> Set<String> {
        let files = self.savedCache().files.values
        return Set(files.flatMap { ($0.claudeRows ?? []).map(\.dayKey) + $0.days.keys })
    }

    func downgradeCache() throws {
        let url = CostUsageCacheIO.cacheFileURL(cacheRoot: self.cacheRoot, provider: self.provider)
        var cache = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let files = try #require(cache["files"] as? [String: [String: Any]])
        let earlierKeys: Set = ["mtimeUnixMs", "size", "days", "parsedBytes", "claudeRows"]
        cache["files"] = files.mapValues { file in file.filter { earlierKeys.contains($0.key) } }
        try JSONSerialization.data(withJSONObject: cache).write(to: url)
    }

    func moveCacheToAnotherCalendar(years: Int) throws {
        let url = CostUsageCacheIO.cacheFileURL(cacheRoot: self.cacheRoot, provider: self.provider)
        let saved = try String(contentsOf: url, encoding: .utf8)
        let calendar = "\"calendarIdentifier\":\"\(CostUsageCacheIO.currentCalendarIdentifier)\""
        try #require(saved.contains(calendar) && saved.contains("\"2026-03-10\""))
        let altered = saved
            .replacingOccurrences(of: calendar, with: "\"calendarIdentifier\":\"other\"")
            .replacingOccurrences(of: "\"2026-03-10\"", with: "\"2026-03-09\"")
            .replacingOccurrences(of: "\"2026-", with: "\"\(2026 + years)-")
        try Data(altered.utf8).write(to: url)
    }

    private var provider: CostUsageCacheProvider {
        self.lane == .claude ? .claude : .codex
    }

    private func savedCache(at cacheRoot: URL) -> CostUsageCache {
        CostUsageCacheIO.load(cacheRoot: cacheRoot, provider: self.provider)
    }

    private func load(
        day: Int,
        historyDays: Int,
        refreshInterval: TimeInterval,
        cacheRoot: URL) throws -> CostUsageDailyReport
    {
        var options = CostUsageScanner.Options(
            claudeProjectsRoots: [self.logsRoot],
            codexSessionsRoots: [self.logsRoot],
            cacheRoot: cacheRoot)
        options.refreshMinIntervalSeconds = refreshInterval
        let now = self.date(day)
        let since = self.date(day - historyDays + 1)
        switch self.lane {
        case .claude:
            return try CostUsageScanner.loadDailyReportCancellable(
                since: since,
                until: now,
                now: now,
                options: options,
                checkCancellation: nil)
        case .codex:
            return try CostUsageScanner.loadCodexDailyReport(
                since: since,
                until: now,
                now: now,
                options: options,
                checkCancellation: nil)
        }
    }

    private func url(_ name: String) -> URL {
        self.logsRoot.appendingPathComponent("\(name).jsonl", isDirectory: false)
    }

    private func overwrite(_ name: String, _ text: String) throws {
        let handle = try FileHandle(forWritingTo: self.url(name))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    private func touch(_ name: String, _ day: Int) throws {
        self.writes += 1
        try self.setModificationDate(name, self.date(day).addingTimeInterval(Double(self.writes) + 0.5))
    }
}

import Foundation
import Testing
@testable import SturtBarCore

struct CostUsageUnpricedTests {
    @Test
    func `a day with an unpriced model keeps its priced portion`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2026, month: 9, day: 20)
        let iso = env.isoString(for: day)
        func entry(id: String, model: String) -> [String: Any] {
            [
                "message": [
                    "model": model,
                    "id": id,
                    "usage": [
                        "input_tokens": 1_000_000,
                        "cache_creation_input_tokens": 0,
                        "cache_read_input_tokens": 0,
                        "output_tokens": 0,
                    ],
                ],
                "requestId": "req_\(id)",
                "type": "assistant",
                "timestamp": iso,
                "sessionId": "session_unpriced",
            ]
        }
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/mixed.jsonl",
            contents: env.jsonl([
                entry(id: "msg_priced", model: "claude-opus-5-5"),
                entry(id: "msg_unknown", model: "claude-mystery-9"),
            ]))

        var options = CostUsageScanner.Options(
            claudeProjectsRoots: [env.claudeProjectsRoot],
            cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        let report = CostUsageScanner.loadDailyReport(since: day, until: day, now: day, options: options)

        let dayEntry = try #require(report.data.first)
        #expect(abs((dayEntry.costUSD ?? 0) - 4) < 1e-9)
        #expect(dayEntry.unpricedTokens == 1_000_000)
        let mystery = try #require(dayEntry.modelBreakdowns?.first { $0.modelName == "claude-mystery-9" })
        #expect(mystery.costUSD == nil)
        #expect(mystery.unpricedTokens == 1_000_000)
        let opus = try #require(dayEntry.modelBreakdowns?.first { $0.modelName == "claude-opus-5-5" })
        #expect(opus.unpricedTokens == nil)

        let snapshot = ClaudeCostFetcher.tokenSnapshot(from: report, now: day)
        #expect(snapshot.isPartial)
        #expect(snapshot.isSessionPartial)
        #expect(snapshot.unpricedModels == [CostUsageUnpricedModel(modelName: "claude-mystery-9", tokens: 1_000_000)])
        #expect(abs((snapshot.last30DaysCostUSD ?? 0) - 4) < 1e-9)
    }

    @Test(arguments: [("claude-opus-5-6", 4.0), ("claude-sonnet-5-6", 2.0)])
    func `turns cached before their model had a price are priced without a rescan`(
        model: String,
        expected: Double) throws
    {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2026, month: 12, day: 20)
        func entry(id: String, model: String) -> [String: Any] {
            [
                "message": [
                    "model": model,
                    "id": id,
                    "usage": ["input_tokens": 1_000_000, "output_tokens": 0],
                ],
                "requestId": "req_\(id)",
                "type": "assistant",
                "timestamp": env.isoString(for: day),
                "sessionId": "session_cached",
            ]
        }
        _ = try env.writeClaudeProjectFile(
            relativePath: "project-a/cached.jsonl",
            contents: env.jsonl([
                entry(id: "msg_direct", model: model),
                entry(id: "msg_vertex", model: "\(model)@default"),
            ]))

        var options = CostUsageScanner.Options(claudeProjectsRoots: [env.claudeProjectsRoot], cacheRoot: env.cacheRoot)
        options.refreshMinIntervalSeconds = 0
        _ = CostUsageScanner.loadDailyReport(since: day, until: day, now: day, options: options)

        var cache = CostUsageCacheIO.load(cacheRoot: env.cacheRoot)
        for (path, file) in cache.files {
            cache.files[path]?.claudeRows = file.claudeRows?.map(Self.withoutPrice)
        }
        #expect(cache.files.values.flatMap { $0.claudeRows ?? [] }.map(\.costPriced) == [false])
        CostUsageCacheIO.save(cache: cache, cacheRoot: env.cacheRoot)

        options.refreshMinIntervalSeconds = 3600
        let report = CostUsageScanner.loadDailyReport(
            since: day,
            until: day,
            now: day.addingTimeInterval(1),
            options: options)

        let breakdown = try #require(report.data.first?.modelBreakdowns)
        #expect(breakdown.map(\.modelName) == [model])
        #expect(abs((breakdown.first?.costUSD ?? 0) - expected) < 1e-9)
        #expect(breakdown.first?.unpricedTokens == nil)
    }

    private static func withoutPrice(_ row: CostUsageScanner.ClaudeUsageRow) -> CostUsageScanner.ClaudeUsageRow {
        CostUsageScanner.ClaudeUsageRow(
            dayKey: row.dayKey,
            model: row.model,
            sessionId: row.sessionId,
            messageId: row.messageId,
            requestId: row.requestId,
            timestampUnixMs: row.timestampUnixMs,
            isSidechain: row.isSidechain,
            pathRole: row.pathRole,
            input: row.input,
            cacheRead: row.cacheRead,
            cacheCreate: row.cacheCreate,
            cacheCreate1h: row.cacheCreate1h,
            output: row.output,
            costNanos: 0,
            costPriced: false,
            isFast: row.isFast)
    }

    @Test
    func `a fully priced snapshot is not partial`() {
        let report = CostUsageDailyReport(
            data: [
                CostUsageDailyReport.Entry(
                    date: "2026-09-20",
                    inputTokens: 10,
                    outputTokens: 5,
                    totalTokens: 15,
                    costUSD: 0.01,
                    modelsUsed: ["claude-opus-5"],
                    modelBreakdowns: [
                        CostUsageDailyReport.ModelBreakdown(modelName: "claude-opus-5", costUSD: 0.01, totalTokens: 15),
                    ]),
            ],
            summary: nil)

        let snapshot = ClaudeCostFetcher.tokenSnapshot(from: report, now: Date())

        #expect(!snapshot.isPartial)
        #expect(snapshot.unpricedModels == nil)
    }

    @Test
    func `a snapshot saved before unpriced tracking still decodes`() throws {
        let json = """
        {
          "sessionTokens": 15,
          "sessionCostUSD": 0.01,
          "last30DaysTokens": 15,
          "last30DaysCostUSD": 0.01,
          "currencyCode": "USD",
          "historyDays": 30,
          "daily": [
            {
              "date": "2026-09-20",
              "totalTokens": 15,
              "costUSD": 0.01,
              "modelBreakdowns": [{ "modelName": "claude-opus-5", "costUSD": 0.01 }]
            }
          ],
          "updatedAt": 780000000
        }
        """
        let snapshot = try JSONDecoder().decode(CostUsageTokenSnapshot.self, from: Data(json.utf8))

        #expect(snapshot.unpricedModels == nil)
        #expect(snapshot.sessionUnpricedTokens == nil)
        #expect(snapshot.daily.first?.unpricedTokens == nil)
        #expect(!snapshot.isPartial)
    }

    @Test
    func `unpriced tokens survive an encode and decode round trip`() throws {
        let breakdown = CostUsageDailyReport.ModelBreakdown(
            modelName: "claude-mystery-9",
            costUSD: nil,
            totalTokens: 42,
            unpricedTokens: 42)
        let data = try JSONEncoder().encode(breakdown)
        let decoded = try JSONDecoder().decode(CostUsageDailyReport.ModelBreakdown.self, from: data)

        #expect(decoded == breakdown)
        #expect(CostUsageDailyReport.ModelBreakdown(modelName: "m", costUSD: 1, unpricedTokens: 0)
            .unpricedTokens == nil)
    }
}

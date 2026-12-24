import Foundation
import Testing
@testable import SturtBar
@testable import SturtBarCore

@MainActor
struct CostScanRestartTests {
    @Test
    func `forcing Desktop sessions off after a scan saved them leaves none in the totals`() async throws {
        let cli = try WindowMoveLogs(lane: .claude)
        let desktop = try WindowMoveLogs(lane: .claude)
        defer {
            cli.cleanup()
            desktop.cleanup()
        }
        try cli.write("cli", [cli.line("cli", day: 0, tokens: 1000)], at: 0)
        try desktop.write("desktop", [desktop.line("desktop", day: 0, tokens: 2000)], at: 0)

        let hold = ScanHold()
        let managed = FakeManagedSettings()
        let ts = self.makeStore(
            clock: TestClock(start: cli.date(0)),
            managed: managed,
            scanner: self.claudeScanner(cli, desktop: desktop, hold: hold))
        ts.settings.claudeDesktopSessionsEnabled = true
        await hold.saved.wait()
        #expect(cli.savedCache().files.count == 2)

        managed.force([.claudeDesktopSessions: .bool(false)])
        ts.settings.refreshManagedSettings()
        await hold.release.open()
        await hold.restarted.wait()
        #expect(ts.store.cost == nil)
        await hold.resume.open()
        await self.waitUntil { ts.store.cost != nil }
        #expect(ts.store.cost?.last30DaysTokens == 1005)
        #expect(cli.savedCache().files.count == 1)
        ts.store.shutdown()
    }

    @Test
    func `changing the history length after a scan saved the old one matches the new length`() async throws {
        let claude = try WindowMoveLogs(lane: .claude)
        let codex = try WindowMoveLogs(lane: .codex)
        defer {
            claude.cleanup()
            codex.cleanup()
        }
        for logs in [claude, codex] {
            let lines = [logs.line("old", day: -20, tokens: 2000), logs.line("new", day: 0, tokens: 1000)]
            try logs.write("a", lines, at: 0)
        }

        let claudeHold = ScanHold()
        let codexHold = ScanHold()
        let ts = self.makeStore(
            clock: TestClock(start: claude.date(0)),
            scanner: self.claudeScanner(claude, hold: claudeHold),
            codexScanner: self.codexScanner(codex, hold: codexHold))
        ts.settings.codexProviderEnabled = true
        await ts.store.refresh(trigger: .manual)
        await claudeHold.saved.wait()
        await codexHold.saved.wait()

        ts.settings.costUsageHistoryDays = 7
        for hold in [claudeHold, codexHold] {
            await hold.release.open()
            await hold.restarted.wait()
        }
        #expect(ts.store.cost == nil)
        #expect(ts.store.codexCost == nil)
        await claudeHold.resume.open()
        await codexHold.resume.open()
        await self.waitUntil { ts.store.cost != nil && ts.store.codexCost != nil }
        #expect(ts.store.cost?.last30DaysTokens == 1005)
        #expect(ts.store.codexCost?.last30DaysTokens == 1005)

        ts.settings.costUsageHistoryDays = 30
        await self.waitUntil { ts.store.cost?.historyDays == 30 && ts.store.codexCost?.historyDays == 30 }
        #expect(ts.store.cost?.last30DaysTokens == 3010)
        #expect(ts.store.codexCost?.last30DaysTokens == 3010)
        ts.store.shutdown()
    }

    @Test
    func `a forced off deletes every file a real scan saved`() async throws {
        let claude = try WindowMoveLogs(lane: .claude)
        let codex = try WindowMoveLogs(lane: .codex)
        defer {
            claude.cleanup()
            codex.cleanup()
        }
        for logs in [claude, codex] {
            try logs.write("a", [logs.line("one", day: 0, tokens: 1000)], at: 0)
        }
        func saved() -> [String] {
            let directory = claude.cacheRoot.appendingPathComponent("cost-usage", isDirectory: true)
            return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        }

        let managed = FakeManagedSettings()
        let ts = self.makeStore(
            clock: TestClock(start: claude.date(0)),
            managed: managed,
            scanner: self.claudeScanner(claude),
            codexScanner: self.codexScanner(codex, cacheRoot: claude.cacheRoot))
        ts.settings.codexProviderEnabled = true
        await ts.store.refresh(trigger: .manual)
        await self.waitUntil { ts.store.cost != nil && ts.store.codexCost != nil }
        #expect(saved() == ["claude-v5.json", "codex-v2.json"])

        managed.force([.claudeProvider: .bool(false)])
        ts.settings.refreshManagedSettings()
        await self.waitUntil { saved() == ["codex-v2.json"] }

        managed.force([.claudeProvider: .bool(false), .costUsage: .bool(false)])
        ts.settings.refreshManagedSettings()
        await self.waitUntil { saved().isEmpty }
        ts.store.shutdown()
    }

    /// Holds the first scan open after it has saved its results, and the second before it starts.
    private actor ScanHold {
        let saved = TestLatch()
        let release = TestLatch()
        let restarted = TestLatch()
        let resume = TestLatch()
        private var scans = 0

        func willScan() async {
            self.scans += 1
            guard self.scans == 2 else { return }
            await self.restarted.open()
            await self.resume.wait()
        }

        func didSave() async {
            guard self.scans == 1 else { return }
            await self.saved.open()
            await self.release.wait()
        }
    }

    private func claudeScanner(
        _ logs: WindowMoveLogs,
        desktop: WindowMoveLogs? = nil,
        hold: ScanHold? = nil) -> CostScanner
    {
        let (root, cacheRoot, desktopRoot) = (logs.logsRoot, logs.cacheRoot, desktop?.logsRoot)
        func fetcher(includesDesktop: Bool) -> ClaudeCostFetcher {
            ClaudeCostFetcher(scannerOptions: CostUsageScanner.Options(
                claudeProjectsRoots: [root] + (includesDesktop ? [desktopRoot].compactMap(\.self) : []),
                cacheRoot: cacheRoot))
        }
        let fetchers = [false: fetcher(includesDesktop: false), true: fetcher(includesDesktop: true)]
        return CostScanner(
            minimumGap: 0,
            removeStoredScanOperation: { fetchers[false]?.removeStoredScan() },
            scanOperation: { now, bypass, days, includesDesktop throws(CancellationError) in
                await hold?.willScan()
                let snapshot = try await fetchers[includesDesktop]?.loadTokenSnapshot(
                    now: now,
                    bypassScanGate: bypass,
                    historyDays: days)
                await hold?.didSave()
                return snapshot
            })
    }

    private func codexScanner(
        _ logs: WindowMoveLogs,
        cacheRoot: URL? = nil,
        hold: ScanHold? = nil) -> CostScanner
    {
        let fetcher = CodexCostFetcher(scannerOptions: CostUsageScanner.Options(
            codexSessionsRoots: [logs.logsRoot],
            cacheRoot: cacheRoot ?? logs.cacheRoot))
        return CostScanner(
            minimumGap: 0,
            removeStoredScanOperation: { fetcher.removeStoredScan() },
            scanOperation: { now, bypass, days, _ throws(CancellationError) in
                await hold?.willScan()
                let snapshot = try await fetcher.loadTokenSnapshot(now: now, bypassScanGate: bypass, historyDays: days)
                await hold?.didSave()
                return snapshot
            })
    }

    private func makeStore(
        clock: TestClock,
        managed: FakeManagedSettings = FakeManagedSettings(),
        scanner: CostScanner,
        codexScanner: CostScanner? = nil) -> TestStore
    {
        let ts = makeTestStore(
            suiteName: "sturtbar-scan-restart-\(UUID())",
            managed: managed,
            clock: clock,
            scanner: scanner,
            codexScanner: codexScanner,
            codexFetch: { makeCodexSnapshot() },
            fetch: { _, _ in makeUsageSnapshot() })
        ts.settings.onProviderEnabledChange = { [weak store = ts.store] provider, enabled in
            store?.providerEnabledDidChange(provider, enabled: enabled)
        }
        ts.settings.onCostSettingsChange = { [weak store = ts.store] in store?.costSettingsDidChange() }
        return ts
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition never held")
    }
}

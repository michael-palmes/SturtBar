// StatePersistenceTests.swift — disk round-trip + corrupt-file tolerance.

import Foundation
import Testing
@testable import SturtBar
@testable import SturtBarCore

struct StatePersistenceTests {
    private func makeTempPersistence() -> (persistence: StatePersistence, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-persistence-tests-\(UUID().uuidString)", isDirectory: true)
        return (StatePersistence(directory: directory), directory)
    }

    @Test
    func `state round-trips through disk`() {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }

        let savedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let state = StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 62.5, secondaryUsedPercent: 30, updatedAt: savedAt),
            cost: makeCostSnapshot(updatedAt: savedAt),
            savedAt: savedAt)

        persistence.saveNow(state)
        let loaded = persistence.loadNow()
        #expect(loaded == state)
    }

    @Test
    func `an impossible saved reset time is dropped on load`() {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }

        let usage = ProviderUsageSnapshot(
            primary: RateWindow(
                usedPercent: 62,
                windowMinutes: 300,
                resetsAt: Date(timeIntervalSince1970: 1e300),
                resetDescription: "saved by an earlier version"),
            secondary: RateWindow(
                usedPercent: 30,
                windowMinutes: 10080,
                resetsAt: Date(timeIntervalSince1970: 1_750_000_000),
                resetDescription: "kept"),
            opus: nil,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000),
            loginMethod: nil)
        persistence.saveNow(StatePersistence.State(usage: usage, cost: nil, savedAt: Date()))

        let loaded = persistence.loadNow()?.usage
        #expect(loaded?.primary.usedPercent == 62)
        #expect(loaded?.primary.resetsAt == nil)
        #expect(loaded?.primary.resetDescription == nil)
        #expect(loaded?.secondary == usage.secondary)
    }

    @Test
    func `nil snapshots round-trip`() {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }

        let state = StatePersistence.State(
            usage: nil,
            cost: nil,
            savedAt: Date(timeIntervalSince1970: 1_750_000_000))
        persistence.saveNow(state)
        #expect(persistence.loadNow() == state)
    }

    @Test
    func `missing file loads as nil`() {
        let (persistence, _) = self.makeTempPersistence()
        #expect(persistence.loadNow() == nil)
    }

    @Test
    func `corrupt file loads as nil instead of throwing`() throws {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{ not json ]".utf8).write(to: directory.appendingPathComponent("state.json"))
        #expect(persistence.loadNow() == nil)
    }

    @Test
    func `save overwrites previous state atomically`() {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 10),
            cost: nil,
            savedAt: Date(timeIntervalSince1970: 1_750_000_000))
        let second = StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 90),
            cost: makeCostSnapshot(),
            savedAt: Date(timeIntervalSince1970: 1_750_000_100))

        persistence.saveNow(first)
        persistence.saveNow(second)
        #expect(persistence.loadNow() == second)
    }

    @Test
    func `a newer save wins over a slower one already being written`() async {
        let (persistence, directory) = self.makeTempPersistence()
        defer { try? FileManager.default.removeItem(at: directory) }
        let savedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let slow = StatePersistence.State(
            usage: nil,
            cost: nil,
            claudeAccountKey: String(repeating: "a", count: 16_000_000),
            savedAt: savedAt)
        let newer = StatePersistence.State(usage: nil, cost: nil, claudeAccountKey: "b", savedAt: savedAt)

        for _ in 0..<3 {
            persistence.saveNow(newer)
            let revision = persistence.nextRevision()
            async let slowSave: Void = persistence.save(slow, revision: revision)
            // A second file is the atomic write's temporary copy: the slow save is now mid-write.
            _ = await eventually(within: .seconds(2), every: .microseconds(50)) {
                (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) ?? 0 > 1
            }
            persistence.saveNow(newer)
            await slowSave
            #expect(persistence.loadNow()?.claudeAccountKey?.count == 1)
        }
    }

    @Test
    func `default directory points at Application Support slash SturtBar`() {
        let persistence = StatePersistence()
        #expect(persistence.directory.path.hasSuffix("Application Support/SturtBar"))
    }
}

// MARK: - Store integration

@MainActor
struct UsageStorePersistenceTests {
    @Test
    func `termination flush writes pending state synchronously`() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-flush-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = StatePersistence(directory: directory)

        let ts = makeTestStore(
            suiteName: "sturtbar-tests-flush",
            persistence: persistence)
        { _, _ in makeUsageSnapshot(primaryUsedPercent: 42) }

        await ts.store.refresh(trigger: .manual)
        // The debounced save has not fired yet; the flush must write it.
        #expect(persistence.loadNow() == nil)

        ts.store.flushPersistedStateForTermination()
        let state = persistence.loadNow()
        #expect(state?.usage?.primary.usedPercent == 42)
    }

    @Test
    func `a delayed save reaches disk on its own`() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-delayed-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = StatePersistence(directory: directory)
        let ts = makeTestStore(
            suiteName: "sturtbar-tests-delayed",
            persistence: persistence,
            persistDebounceSeconds: 0.01)
        { _, _ in makeUsageSnapshot(primaryUsedPercent: 42) }

        await ts.store.refresh(trigger: .manual)
        #expect(await eventually { persistence.loadNow()?.usage?.primary.usedPercent == 42 })
    }

    @Test
    func `quitting while a delayed save is in flight still saves`() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-inflight-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let held = HeldSave()
        let persistence = StatePersistence(directory: directory, saveGate: held.gate)
        let ts = makeTestStore(
            suiteName: "sturtbar-tests-inflight",
            persistence: persistence,
            persistDebounceSeconds: 0.01)
        { _, _ in makeUsageSnapshot(primaryUsedPercent: 42) }
        ts.settings.costUsageEnabled = false

        await ts.store.refresh(trigger: .manual)
        try #require(await eventually { held.isHeld })
        ts.store.flushPersistedStateForTermination()
        #expect(persistence.loadNow()?.usage?.primary.usedPercent == 42)
        #expect(await held.finish())
    }

    @Test
    func `an older save in flight cannot restore a disabled provider after quit`() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-wipe-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let held = HeldSave()
        let persistence = StatePersistence(directory: directory, saveGate: held.gate)
        let ts = makeTestStore(
            suiteName: "sturtbar-tests-inflight-wipe",
            persistence: persistence,
            persistDebounceSeconds: 0.01,
            codexFetch: { makeCodexSnapshot() },
            fetch: { _, _ in makeUsageSnapshot() })
        ts.settings.costUsageEnabled = false
        ts.settings.codexProviderEnabled = true

        await ts.store.refresh(trigger: .manual)
        try #require(await eventually { held.isHeld })
        ts.settings.codexProviderEnabled = false
        ts.store.providerEnabledDidChange(.codex, enabled: false)
        ts.store.flushPersistedStateForTermination()
        #expect(await held.finish())

        let state = try #require(persistence.loadNow())
        #expect(state.codexUsage == nil)
        #expect(state.usage != nil)
    }

    @Test
    func `termination flush without pending changes does not clobber the cache`() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-noclobber-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = StatePersistence(directory: directory)
        let cached = StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 77),
            cost: nil,
            savedAt: Date(timeIntervalSince1970: 1_750_000_000))
        persistence.saveNow(cached)

        let ts = makeTestStore(
            suiteName: "sturtbar-tests-noclobber",
            persistence: persistence)
        { _, _ in makeUsageSnapshot() }

        // No refresh ran — quitting now must not overwrite the good cache with empty state.
        ts.store.flushPersistedStateForTermination()
        #expect(persistence.loadNow() == cached)
    }

    @Test
    func `loadPersistedState seeds usage and cost without clobbering fresher data`() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-load-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = StatePersistence(directory: directory)
        persistence.saveNow(StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 11),
            cost: makeCostSnapshot(sessionCostUSD: 9.99),
            savedAt: Date(timeIntervalSince1970: 1_750_000_000)))

        let ts = makeTestStore(
            suiteName: "sturtbar-tests-load",
            persistence: persistence)
        { _, _ in makeUsageSnapshot(primaryUsedPercent: 55) }

        await ts.store.loadPersistedState()
        #expect(ts.store.usage?.primary.usedPercent == 11)
        #expect(ts.store.cost?.sessionCostUSD == 9.99)

        // A fetched snapshot wins; re-loading afterwards must not regress it.
        ts.clock.advance(by: 100)
        await ts.store.refresh(trigger: .manual)
        #expect(ts.store.usage?.primary.usedPercent == 55)
        await ts.store.loadPersistedState()
        #expect(ts.store.usage?.primary.usedPercent == 55)
    }
}

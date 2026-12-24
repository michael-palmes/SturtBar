// ManagedSettingsGateTests.swift: a forced off holds in Settings, the update lane and both provider lanes.

import Foundation
import Synchronization
import Testing
@testable import SturtBar
@testable import SturtBarCore

@MainActor
struct ManagedSettingsStoreTests {
    private static let toggles: [(key: ManagedSettingKey, path: ReferenceWritableKeyPath<SettingsStore, Bool>)] = [
        (.claudeProvider, \.claudeProviderEnabled),
        (.codexProvider, \.codexProviderEnabled),
        (.costUsage, \.costUsageEnabled),
        (.claudeDesktopSessions, \.claudeDesktopSessionsEnabled),
    ]

    @Test
    func `a forced off locks the switch and gives the stored choice back when it goes`() throws {
        for (index, toggle) in Self.toggles.enumerated() {
            let suite = "sturtbar-managed-lock-\(index)"
            let managed = FakeManagedSettings()
            let settings = makeTestSettings(suiteName: suite, managed: managed)
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            settings[keyPath: toggle.path] = true

            managed.force([toggle.key: .bool(false)])
            settings.refreshManagedSettings()
            #expect(!settings[keyPath: toggle.path])

            defaults.removeObject(forKey: toggle.key.rawValue)
            settings[keyPath: toggle.path] = true
            settings[keyPath: toggle.path] = false
            #expect(!settings[keyPath: toggle.path])
            #expect(defaults.object(forKey: toggle.key.rawValue) == nil) // a locked switch writes nothing

            managed.force([:])
            settings.refreshManagedSettings()
            #expect(settings[keyPath: toggle.path])
        }
    }

    @Test
    func `a forced true never opts anyone in`() throws {
        let suite = "sturtbar-managed-forced-true"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        // UserDefaults answers with the forced value, so the stored choices sit behind these.
        for key in [ManagedSettingKey.codexProvider, .claudeDesktopSessions, .updateChecks, .costUsage] {
            defaults.set(true, forKey: key.rawValue)
        }
        let settings = SettingsStore(userDefaults: defaults, managedSource: FakeManagedSettings(
            [
                .codexProvider: .bool(true),
                .claudeDesktopSessions: .bool(true),
                .updateChecks: .bool(true),
                .costUsage: .bool(true),
            ],
            personal: [.costUsage: false]))

        #expect(!settings.codexProviderEnabled)
        #expect(!settings.claudeDesktopSessionsEnabled)
        #expect(settings.updateChecksEnabled == nil)
        #expect(!settings.costUsageEnabled)

        settings.codexProviderEnabled = true
        #expect(settings.codexProviderEnabled)
    }

    @Test
    func `a policy that arrives runs the turn-off callbacks once`() {
        let managed = FakeManagedSettings()
        let settings = makeTestSettings(suiteName: "sturtbar-managed-callbacks", managed: managed)
        settings.updateChecksEnabled = true
        var providers: [String] = []
        var costChanges = 0
        var updates: [Bool?] = []
        settings.onProviderEnabledChange = { providers.append("\($0) \($1)") }
        settings.onCostSettingsChange = { costChanges += 1 }
        settings.onUpdateChecksEnabledChange = { updates.append($0) }

        // Codex is already off, so forcing it off has nothing to tear down.
        managed.force([
            .claudeProvider: .bool(false),
            .codexProvider: .bool(false),
            .costUsage: .bool(false),
            .updateChecks: .bool(false),
        ])
        settings.refreshManagedSettings()
        settings.refreshManagedSettings()
        #expect(providers == ["claude false"])
        #expect(costChanges == 1)
        #expect(updates == [false])

        managed.force([:])
        settings.refreshManagedSettings()
        #expect(providers == ["claude false"])
        #expect(costChanges == 1)
        #expect(updates == [false, true])
        #expect(settings.claudeProviderEnabled)
    }

    @Test
    func `the switch re-reads the policy before it accepts a change`() {
        let managed = FakeManagedSettings()
        let settings = makeTestSettings(suiteName: "sturtbar-managed-late", managed: managed)
        managed.force([.codexProvider: .bool(false)])
        settings.codexProviderEnabled = true
        #expect(!settings.codexProviderEnabled)
    }

    @Test
    func `forced off updates answer the first-run question`() {
        let managed = FakeManagedSettings([.updateChecks: .bool(false)])
        let settings = makeTestSettings(suiteName: "sturtbar-managed-first-run", managed: managed)
        #expect(settings.updateChecksEnabled == false) // the question is only asked while this is nil

        settings.updateChecksEnabled = true
        #expect(settings.updateChecksEnabled == false)
        managed.force([:])
        settings.refreshManagedSettings()
        #expect(settings.updateChecksEnabled == nil)
    }
}

private struct CountingChecker: UpdateChecking {
    let calls = CallCounter()

    func fetchLatestRelease(etag _: String?) async throws -> LatestReleaseResponse {
        self.calls.increment()
        return .release(makeOfferedRelease(), etag: "\"e1\"")
    }
}

private final class CallCounter: Sendable {
    private let value = Mutex(0)

    var total: Int {
        self.value.withLock { $0 }
    }

    func increment() {
        self.value.withLock { $0 += 1 }
    }
}

private final class FakeInstaller: UpdateInstalling {
    let installs = CallCounter()
    let cleanups = CallCounter()
    private let duringInstall: @Sendable () async -> Void

    init(duringInstall: @escaping @Sendable () async -> Void = {}) {
        self.duringInstall = duringInstall
    }

    func install(
        release _: ReleaseInfo,
        onStage _: @escaping @Sendable (UpdateInstallStage) -> Void) async -> UpdateInstallResult
    {
        self.installs.increment()
        await self.duringInstall()
        return .failed(.downloadFailed)
    }

    func removeStagedUpdates() {
        self.cleanups.increment()
    }
}

private func makeOfferedRelease() -> ReleaseInfo {
    ReleaseInfo(
        version: SemanticVersion(string: "9.9.9")!,
        tagName: "v9.9.9",
        zipAssetURL: URL(string: "https://example.com/SturtBar-9.9.9.zip")!,
        zipAssetName: "SturtBar-9.9.9.zip",
        zipAssetSize: 100,
        zipAssetDigest: nil,
        checksumAssetURL: URL(string: "https://example.com/SturtBar-9.9.9.zip.sha256")!,
        notes: nil)
}

@MainActor
struct ManagedUpdateStoreTests {
    private struct Lane {
        let store: UpdateStore
        let settings: SettingsStore
        let defaults: UserDefaults
        let checker: CountingChecker
        let installer: FakeInstaller
    }

    private func makeLane(
        suiteName: String,
        managed: FakeManagedSettings,
        installer: FakeInstaller = FakeInstaller(),
        storedOffer: Bool = false) throws -> Lane
    {
        let settings = makeTestSettings(suiteName: suiteName, managed: managed)
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        settings.updateChecksEnabled = true
        if storedOffer {
            try defaults.set(JSONEncoder().encode(makeOfferedRelease()), forKey: "sturtbar.updateAvailableRelease")
            defaults.set("\"e1\"", forKey: "sturtbar.updateETag")
            defaults.set(Date(timeIntervalSince1970: 1_000_000), forKey: "sturtbar.updateLastCheckedAt")
        }
        let checker = CountingChecker()
        let store = UpdateStore(
            settings: settings,
            checker: checker,
            installer: installer,
            userDefaults: defaults,
            currentVersion: SemanticVersion(string: "1.2.0"))
        settings.onUpdateChecksEnabledChange = { [weak store] in store?.updateChecksEnabledDidChange($0) }
        return Lane(store: store, settings: settings, defaults: defaults, checker: checker, installer: installer)
    }

    private func expectNoStoredState(_ lane: Lane) {
        #expect(lane.store.availableRelease == nil)
        #expect(lane.store.lastCheckedAt == nil)
        for key in ["sturtbar.updateETag", "sturtbar.updateAvailableRelease", "sturtbar.updateLastCheckedAt"] {
            #expect(lane.defaults.object(forKey: key) == nil, "\(key)")
        }
    }

    @Test
    func `forced off updates never reach the network, not even by hand`() async throws {
        let managed = FakeManagedSettings([.updateChecks: .bool(false)])
        let lane = try self.makeLane(suiteName: "sturtbar-managed-updates-off", managed: managed)
        #expect(await lane.store.performCheck(userInitiated: true) == .managedOff)
        #expect(await lane.store.performCheck(userInitiated: false) == .managedOff)
        #expect(lane.checker.calls.total == 0)
        #expect(lane.store.phase == .idle)
        self.expectNoStoredState(lane)
    }

    @Test
    func `a policy found at launch clears a stored offer and its download`() throws {
        let managed = FakeManagedSettings()
        let suite = "sturtbar-managed-updates-launch"
        let offered = try self.makeLane(suiteName: suite, managed: managed, storedOffer: true)
        #expect(offered.store.availableRelease != nil)
        #expect(offered.installer.cleanups.total == 0)

        managed.force([.updateChecks: .bool(false)])
        let installer = FakeInstaller()
        let relaunched = UpdateStore(
            settings: SettingsStore(userDefaults: offered.defaults, managedSource: managed),
            checker: CountingChecker(),
            installer: installer,
            userDefaults: offered.defaults,
            currentVersion: SemanticVersion(string: "1.2.0"))
        #expect(relaunched.availableRelease == nil)
        #expect(relaunched.lastCheckedAt == nil)
        #expect(offered.defaults.object(forKey: "sturtbar.updateETag") == nil)
        #expect(offered.defaults.object(forKey: "sturtbar.updateAvailableRelease") == nil)
        #expect(installer.cleanups.total == 1)
    }

    @Test
    func `an update already offered cannot be installed once updates are forced off`() async throws {
        let managed = FakeManagedSettings()
        let lane = try self.makeLane(suiteName: "sturtbar-managed-updates-offer", managed: managed, storedOffer: true)
        #expect(lane.store.availableRelease != nil)

        managed.force([.updateChecks: .bool(false)])
        #expect(await lane.store.installAvailableUpdate() == .managedOff)
        #expect(lane.installer.installs.total == 0)
        #expect(lane.store.isManagedOff)
        self.expectNoStoredState(lane)
    }

    @Test
    func `losing the offer mid-download still leaves the lane idle`() async throws {
        let managed = FakeManagedSettings()
        let started = TestLatch()
        let release = TestLatch()
        let installer = FakeInstaller {
            await started.open()
            await release.wait()
        }
        let lane = try self.makeLane(
            suiteName: "sturtbar-managed-updates-midway",
            managed: managed,
            installer: installer,
            storedOffer: true)

        let install = Task { await lane.store.installAvailableUpdate() }
        await started.wait()
        managed.force([.updateChecks: .bool(false)])
        lane.settings.refreshManagedSettings()
        await release.open()
        #expect(await install.value == .failed(.downloadFailed))
        #expect(lane.store.phase == .idle)
    }

    @Test
    func `the menu item says who manages updates`() {
        for phase in [UpdateStore.Phase.idle, .checking, .downloading, .installing] {
            #expect(UpdateMenuPresentation.item(
                phase: phase,
                availableVersion: SemanticVersion(string: "9.9.9"),
                managedOff: true)
                == UpdateMenuPresentation.Item(title: "Updates Managed by Your Organisation", enabled: false))
        }
    }
}

@MainActor
struct ManagedUsageStoreTests {
    private func makeWired(
        suiteName: String,
        managed: FakeManagedSettings,
        scanner: CostScanner? = nil,
        codexScanner: CostScanner? = nil,
        persistence: StatePersistence? = nil,
        codexFetch: @escaping @Sendable () async throws -> ProviderUsageSnapshot = { makeCodexSnapshot() })
        -> TestStore
    {
        let ts = makeTestStore(
            suiteName: suiteName,
            managed: managed,
            scanner: scanner,
            codexScanner: codexScanner,
            persistence: persistence,
            codexFetch: codexFetch,
            fetch: { _, _ in makeUsageSnapshot() })
        let store = ts.store
        ts.settings.onProviderEnabledChange = { [weak store] in store?.providerEnabledDidChange($0, enabled: $1) }
        ts.settings.onCostSettingsChange = { [weak store] in store?.costSettingsDidChange() }
        return ts
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition never held")
    }

    @Test
    func `both providers forced off stay silent for every trigger`() async {
        let managed = FakeManagedSettings([.claudeProvider: .bool(false), .codexProvider: .unreadable])
        let scans = CallRecorder()
        let scanner = CostScanner(minimumGap: 0, scanOperation: { _, bypass, days, _ in
            await scans.recordScan(bypassGate: bypass, historyDays: days)
            return makeCostSnapshot()
        })
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-lanes-off",
            managed: managed,
            scanner: scanner,
            codexScanner: scanner)
        ts.settings.codexProviderEnabled = true
        for trigger in [RefreshTrigger.launch, .interval, .menuOpen, .manual, .wake, .resetBoundary] {
            await ts.store.refresh(trigger: trigger)
        }
        #expect(await ts.recorder.fetchCount == 0)
        #expect(await ts.recorder.codexFetchCount == 0)
        #expect(await scans.scanCount == 0)
    }

    @Test
    func `a policy that arrives between refreshes wipes the lane and stops the next fetch`() async {
        let managed = FakeManagedSettings()
        let ts = self.makeWired(suiteName: "sturtbar-managed-arrives", managed: managed)
        ts.settings.codexProviderEnabled = true
        await ts.store.refresh(trigger: .manual)
        await self.waitUntil { ts.store.usage != nil && ts.store.codexUsage != nil }
        let claudeFetches = await ts.recorder.fetchCount
        let codexFetches = await ts.recorder.codexFetchCount

        managed.force([.claudeProvider: .bool(false), .codexProvider: .bool(false)])
        ts.clock.advance(by: 3600)
        await ts.store.refresh(trigger: .interval)
        #expect(ts.store.usage == nil)
        #expect(ts.store.codexUsage == nil)
        #expect(await ts.recorder.fetchCount == claudeFetches)
        #expect(await ts.recorder.codexFetchCount == codexFetches)
    }

    @Test
    func `a manual refresh queued behind a Codex fetch does not run once Codex is forced off`() async {
        let managed = FakeManagedSettings()
        let started = TestLatch()
        let release = TestLatch()
        let ts = self.makeWired(suiteName: "sturtbar-managed-codex-queued", managed: managed, codexFetch: {
            await started.open()
            await release.wait()
            return makeCodexSnapshot()
        })
        ts.settings.codexProviderEnabled = true
        await started.wait()
        let queued = Task { await ts.store.refresh(trigger: .manual) }
        for _ in 0..<200 {
            await Task.yield()
        }

        managed.force([.codexProvider: .bool(false)])
        ts.settings.refreshManagedSettings()
        await release.open()
        await queued.value
        #expect(await ts.recorder.codexFetchCount == 1)
        #expect(ts.store.codexUsage == nil)
    }

    @Test
    func `a manual refresh queued behind a Claude fetch does not run once Claude is forced off`() async {
        let managed = FakeManagedSettings()
        let started = TestLatch()
        let release = TestLatch()
        let ts = makeTestStore(suiteName: "sturtbar-managed-claude-queued", managed: managed, fetch: { _, _ in
            await started.open()
            await release.wait()
            return makeUsageSnapshot()
        })
        ts.settings.onProviderEnabledChange = { [weak store = ts.store] provider, enabled in
            store?.providerEnabledDidChange(provider, enabled: enabled)
        }
        let running = Task { await ts.store.refresh(trigger: .manual) }
        await started.wait()
        let queued = Task { await ts.store.refresh(trigger: .manual) }
        for _ in 0..<200 {
            await Task.yield()
        }

        managed.force([.claudeProvider: .bool(false)])
        ts.settings.refreshManagedSettings()
        await release.open()
        await running.value
        await queued.value
        #expect(await ts.recorder.fetchCount == 1)
        #expect(ts.store.usage == nil)
    }

    @Test
    func `forcing Claude off mid-fetch deletes the Keychain copy after the fetch ends`() async {
        let events = Mutex<[String]>([])
        let started = TestLatch()
        let release = TestLatch()
        let managed = FakeManagedSettings()
        let ts = makeTestStore(
            suiteName: "sturtbar-managed-claude-copy",
            managed: managed,
            removeCredentialsOperation: { events.withLock { $0.append("deleted") } },
            fetch: { _, _ in
                await started.open()
                await release.wait()
                events.withLock { $0.append("fetched") }
                return makeUsageSnapshot()
            })
        ts.settings.onProviderEnabledChange = { [weak store = ts.store] provider, enabled in
            store?.providerEnabledDidChange(provider, enabled: enabled)
        }
        let running = Task { await ts.store.refresh(trigger: .manual) }
        await started.wait()

        managed.force([.claudeProvider: .bool(false)])
        await ts.store.refresh(trigger: .interval)
        #expect(events.withLock { $0 }.isEmpty)
        await release.open()
        await running.value
        await self.waitUntil { events.withLock { $0.count } == 2 }
        #expect(events.withLock { $0 } == ["fetched", "deleted"])
        #expect(ts.store.usage == nil)
    }

    @Test(arguments: [false, true])
    func `launch deletes the Keychain copy when a policy forced Claude off while the app was closed`(
        forced: Bool) async
    {
        let deletes = CallCounter()
        let managed = FakeManagedSettings([.claudeProvider: .bool(forced)], personal: [.claudeProvider: true])
        let ts = makeTestStore(
            suiteName: "sturtbar-managed-claude-launch-\(forced)",
            managed: managed,
            removeCredentialsOperation: { deletes.increment() },
            fetch: { _, _ in makeUsageSnapshot() })
        ts.store.removeClaudeCredentialsIfDisabled()

        managed.force([:])
        await ts.store.refresh(trigger: .interval)
        #expect(deletes.total == (forced ? 0 : 1))
        #expect(await ts.recorder.fetchCount == 1)
    }

    @Test
    func `a lifted policy brings the provider back without prompt rights`() async {
        let managed = FakeManagedSettings([.claudeProvider: .bool(false)])
        let ts = self.makeWired(suiteName: "sturtbar-managed-lifted", managed: managed)
        await ts.store.refresh(trigger: .interval)
        #expect(await ts.recorder.fetchCount == 0)

        managed.force([:])
        await ts.store.refresh(trigger: .interval)
        #expect(ts.store.usage != nil)
        #expect(await ts.recorder.fetches.map(\.interaction) == [.background])
    }

    @Test
    func `forcing the price fetch off keeps the scan and drops the request`() async {
        let managed = FakeManagedSettings([.pricingFetch: .bool(false)])
        let requests = CallCounter()
        func makeScanner() -> CostScanner {
            CostScanner(
                minimumGap: 0,
                refreshPricing: { _, _ in requests.increment() },
                scanOperation: { _, _, _, _ in makeCostSnapshot() })
        }
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-pricing",
            managed: managed,
            scanner: makeScanner(),
            codexScanner: makeScanner())
        ts.settings.codexProviderEnabled = true
        await self.waitUntil { ts.store.codexCost != nil }
        await ts.store.refresh(trigger: .manual)
        await self.waitUntil { ts.store.cost != nil && ts.store.codexCostScanState == .idle }
        #expect(requests.total == 0)

        managed.force([:])
        await ts.store.refresh(trigger: .manual)
        await self.waitUntil { requests.total == 2 }
    }

    @Test
    func `turning spend tracking off ends the scan, then deletes what it stored`() async {
        let events = Mutex<[String]>([])
        let started = TestLatch()
        let scanner = CostScanner(
            minimumGap: 0,
            removeStoredScanOperation: { events.withLock { $0.append("deleted") } },
            scanOperation: { _, _, _, _ throws(CancellationError) in
                await started.open()
                while !Task.isCancelled {
                    await Task.yield()
                }
                events.withLock { $0.append("scan ended") }
                throw CancellationError()
            })
        let codexDeletes = CallCounter()
        let managed = FakeManagedSettings()
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-spend-off",
            managed: managed,
            scanner: scanner,
            codexScanner: CostScanner(
                removeStoredScanOperation: { codexDeletes.increment() },
                scanOperation: { _, _, _, _ in nil }))
        await ts.store.refresh(trigger: .manual)
        await started.wait()

        managed.force([.costUsage: .bool(false)])
        await ts.store.refresh(trigger: .interval)
        await self.waitUntil { events.withLock { $0.count } == 2 && codexDeletes.total == 1 }
        #expect(events.withLock { $0 } == ["scan ended", "deleted"])
        #expect(ts.store.cost == nil)
        #expect(ts.store.costScanState == .idle)
    }

    @Test
    func `forcing Desktop sessions off mid-scan stops that scan and scans again without them`() async {
        let started = TestLatch()
        let scannedDesktop = Mutex<[Bool]>([])
        let scanner = CostScanner(minimumGap: 0, scanOperation: { _, _, _, desktop throws(CancellationError) in
            scannedDesktop.withLock { $0.append(desktop) }
            guard desktop else { return makeCostSnapshot(sessionCostUSD: 1) }
            await started.open()
            while !Task.isCancelled {
                await Task.yield()
            }
            throw CancellationError()
        })
        let managed = FakeManagedSettings()
        let ts = self.makeWired(suiteName: "sturtbar-managed-desktop-midway", managed: managed, scanner: scanner)
        ts.settings.claudeDesktopSessionsEnabled = true
        await started.wait()

        managed.force([.claudeDesktopSessions: .bool(false)])
        ts.settings.refreshManagedSettings()
        await self.waitUntil { ts.store.cost?.sessionCostUSD == 1 }
        #expect(scannedDesktop.withLock { $0 } == [true, false])
    }

    @Test
    func `a scan cancelled before it reaches the scanner never starts`() async {
        let scans = CallCounter()
        let scanner = CostScanner(minimumGap: 0, scanOperation: { _, _, _, _ in
            scans.increment()
            return makeCostSnapshot()
        })
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await scanner.scan(bypassGate: true, historyDays: 30)
        }.value
        guard case .cancelled = result else {
            Issue.record("expected a cancelled scan")
            return
        }
        #expect(scans.total == 0)
    }

    @Test
    func `switching spend tracking off and on again during a scan still ends with a fresh one`() async {
        let started = TestLatch()
        let scans = CallCounter()
        let scanner = CostScanner(minimumGap: 0, scanOperation: { _, _, _, _ throws(CancellationError) in
            scans.increment()
            guard scans.total == 1 else { return makeCostSnapshot() }
            await started.open()
            while !Task.isCancelled {
                await Task.yield()
            }
            throw CancellationError()
        })
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-spend-flip",
            managed: FakeManagedSettings(),
            scanner: scanner)
        await ts.store.refresh(trigger: .manual)
        await started.wait()
        ts.settings.costUsageEnabled = false
        ts.settings.costUsageEnabled = true
        await self.waitUntil { ts.store.cost != nil }
        #expect(ts.store.costScanState == .idle)
    }

    @Test
    func `a scan asked for after a turn-off waits for the deletion`() async {
        let events = Mutex<[String]>([])
        let scanner = CostScanner(
            minimumGap: 0,
            removeStoredScanOperation: { events.withLock { $0.append("deleted") } },
            scanOperation: { _, _, _, _ in
                events.withLock { $0.append("scanned") }
                return makeCostSnapshot()
            })
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-spend-order",
            managed: FakeManagedSettings(),
            scanner: scanner)
        ts.settings.costUsageEnabled = false
        ts.settings.costUsageEnabled = true
        await self.waitUntil { ts.store.cost != nil }
        #expect(events.withLock { $0 } == ["deleted", "scanned"])
    }

    @Test
    func `launch clears what a lane left behind when it was forced off while the app was closed`() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-managed-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = StatePersistence(directory: directory)
        let savedAt = Date(timeIntervalSince1970: 1_000_000_000)
        persistence.saveNow(StatePersistence.State(
            usage: makeUsageSnapshot(primaryUsedPercent: 40),
            codexUsage: makeCodexSnapshot(),
            cost: makeCostSnapshot(),
            codexCost: makeCodexCostSnapshot(),
            claudeAccountKey: "account",
            savedAt: savedAt))
        let deletes = CallCounter()
        let codexDeletes = CallCounter()
        let ts = self.makeWired(
            suiteName: "sturtbar-managed-launch",
            managed: FakeManagedSettings([.claudeProvider: .bool(false)]),
            scanner: CostScanner(
                removeStoredScanOperation: { deletes.increment() },
                scanOperation: { _, _, _, _ in nil }),
            codexScanner: CostScanner(
                removeStoredScanOperation: { codexDeletes.increment() },
                scanOperation: { _, _, _, _ in nil }),
            persistence: persistence)
        ts.settings.onProviderEnabledChange = nil
        ts.settings.codexProviderEnabled = true

        await ts.store.loadPersistedState()
        #expect(ts.store.usage == nil)
        #expect(ts.store.cost == nil)
        #expect(ts.store.codexUsage != nil)
        #expect(ts.store.codexCost != nil)
        let onDisk = persistence.loadNow()
        #expect(onDisk?.usage == nil)
        #expect(onDisk?.cost == nil)
        #expect(onDisk?.claudeAccountKey == nil)
        #expect(onDisk?.codexUsage != nil)
        #expect(onDisk?.codexCost != nil)
        await self.waitUntil { deletes.total == 1 }
        #expect(codexDeletes.total == 0)
    }
}

struct StoredScanRemovalTests {
    @Test
    func `each lane deletes its own stored scan and leaves the other's`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sturtbar-stored-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("cost-usage", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let claude = ["claude-v5.json", "claude-v4.json", ".tmp-claude-1.json", ".tmp-\(UUID().uuidString).json"]
        let codex = ["codex-v2.json", "codex-v1.json", ".tmp-codex-1.json"]
        for name in claude + codex {
            try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
        }
        func remaining() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        }

        ClaudeCostFetcher(cacheRoot: root).removeStoredScan()
        #expect(try remaining() == codex.sorted())
        CodexCostFetcher(cacheRoot: root).removeStoredScan()
        #expect(try remaining().isEmpty)
        CodexCostFetcher(cacheRoot: root).removeStoredScan()
    }
}

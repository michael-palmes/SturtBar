import Foundation
import Synchronization
import Testing
@testable import SturtBar
@testable import SturtBarCore

@MainActor
struct UsageStoreClaudeDisableTests {
    @Test
    func `turning claude off removes the stored copy after the running refresh`() async {
        let events = Mutex<[String]>([])
        let started = TestLatch()
        let release = TestLatch()
        let ts = makeTestStore(
            suiteName: "disable-removes-\(UUID())",
            removeCredentialsOperation: { events.withLock { $0.append("removed") } },
            fetch: { _, _ in
                await started.open()
                await release.wait()
                events.withLock { $0.append("saved") }
                return makeUsageSnapshot()
            })
        let refresh = Task { await ts.store.refresh(trigger: .manual) }
        await started.wait()
        self.setClaude(false, in: ts)
        for _ in 0..<200 {
            await Task.yield()
        }
        #expect(events.withLock { $0 }.isEmpty)
        await release.open()
        await refresh.value
        #expect(ts.store.usage == nil)
        ts.settings.claudeProviderEnabled = true
        await ts.store.refresh(trigger: .manual)
        #expect(events.withLock { $0 } == ["saved", "removed", "saved"])
        ts.store.shutdown()
    }

    @Test
    func `a waiting manual refresh never starts once claude is off`() async {
        let started = TestLatch()
        let release = TestLatch()
        let ts = makeTestStore(suiteName: "disable-waiting-\(UUID())") { _, _ in
            await started.open()
            await release.wait()
            return makeUsageSnapshot()
        }
        let running = Task { await ts.store.refresh(trigger: .manual) }
        await started.wait()
        let waiting = Task { await ts.store.refresh(trigger: .manual) }
        for _ in 0..<200 {
            await Task.yield()
        }
        self.setClaude(false, in: ts)
        await release.open()
        await running.value
        await waiting.value
        #expect(await ts.recorder.fetchCount == 1)
        ts.store.shutdown()
    }

    @Test
    func `turning claude back on waits for the removal to finish`() async {
        let removing = TestLatch()
        let release = TestLatch()
        let ts = makeTestStore(
            suiteName: "disable-enable-\(UUID())",
            removeCredentialsOperation: {
                await removing.open()
                await release.wait()
            },
            fetch: { _, _ in makeUsageSnapshot() })
        self.setClaude(false, in: ts)
        await removing.wait()
        ts.settings.claudeProviderEnabled = true
        let refresh = Task { await ts.store.refresh(trigger: .manual) }
        for _ in 0..<200 {
            await Task.yield()
        }
        #expect(await ts.recorder.fetchCount == 0)
        await release.open()
        await refresh.value
        #expect(await ts.recorder.fetchCount == 1)
        #expect(ts.store.usage != nil)
        ts.store.shutdown()
    }

    @Test(arguments: [false, true])
    func `launch removes a leftover copy only while claude is off`(enabled: Bool) async {
        let removals = Mutex(0)
        let ts = makeTestStore(
            suiteName: "launch-removes-\(UUID())",
            removeCredentialsOperation: { removals.withLock { $0 += 1 } },
            fetch: { _, _ in makeUsageSnapshot() })
        ts.settings.claudeProviderEnabled = enabled
        ts.store.removeClaudeCredentialsIfDisabled()
        ts.settings.claudeProviderEnabled = true
        await ts.store.refresh(trigger: .manual)
        #expect(removals.withLock { $0 } == (enabled ? 0 : 1))
        ts.store.shutdown()
    }

    private func setClaude(_ enabled: Bool, in ts: TestStore) {
        ts.settings.claudeProviderEnabled = enabled
        ts.store.providerEnabledDidChange(.claude, enabled: enabled)
    }
}

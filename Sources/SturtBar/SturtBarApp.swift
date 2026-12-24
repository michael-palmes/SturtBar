// SturtBarApp.swift — app entry point and composition root.
//
// AppDelegate wires the pieces and owns nothing else:
//   - State layer (Phase 3a): SettingsStore + UsageStore (+ ClaudeUsageClient / CostScanner /
//     StatePersistence collaborators) + RefreshScheduler.
//   - Icon pipeline (Phase 3b): StatusItemController derives IconState from the stores and keeps
//     the NSStatusItem rendered; the full menu (Phase 4b) lives there too.
//   - Windows (Phase 4b): WindowsController owns the lazily-created Settings/About windows; menu
//     actions route into it.
//   - Notifications (Phase 3b): QuotaNotifier consumes the store's quota-crossing callback per
//     its contract — async dispatch only, no synchronous store mutation (posting spawns its own
//     task inside AppNotifications; nothing here re-enters refresh).
//   - Keychain prompt UX (Phase 3b): KeychainPromptCoordinator registers the core handler before
//     the first fetch could possibly preflight a keychain read.
//
// Launch stays fast: store construction is cheap (UserDefaults reads only); persisted-state load
// and the first fetch run in a utility-priority task immediately after launch.

import AppKit
import os
import SturtBarCore

@main
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var settings: SettingsStore?
    private var store: UsageStore?
    private var scheduler: RefreshScheduler?
    private var statusItemController: StatusItemController?
    private var quotaNotifier: QuotaNotifier?
    private var windows: WindowsController?
    private var updateStore: UpdateStore?
    #if DEBUG
    private var menuDebugDriver: MenuDebugDriver?
    #endif

    private static let log = SturtBarLog.logger("app")
    /// MainActor-isolated (statics of a @MainActor type): set in main(), cleared at launch-complete.
    private static var launchSignpostState: OSSignpostIntervalState?

    static func main() {
        self.launchSignpostState = Signposts.launch.beginInterval("launch")
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Suppress the Dock icon when launched via `swift run` (no Info.plist LSUIElement key).
        NSApp.setActivationPolicy(.accessory)

        ClaudeOAuthCredentialsStore.removeRetiredRefreshState()
        HTTPClient.disableSharedDiskCache()
        Task.detached(priority: .utility) { HTTPClient.removeRetiredWebStorage() }

        // Keychain prompt UX: must be installed before anything can trigger a keychain read.
        KeychainPromptCoordinator.install()

        // State layer.
        let settings = SettingsStore()
        // allowStartupBootstrapPrompt: permits the one-time first-run keychain prompt, and only when prompts are enabled.
        let client = ClaudeUsageClient(service: ClaudeUsageService(allowStartupBootstrapPrompt: true))
        // Inert until the opt-in Codex provider is enabled: constructing the service performs no
        // IO; the store's privacy gate keeps the lane idle while the toggle is off.
        let codexClient = CodexUsageClient(service: CodexUsageService())
        let store = UsageStore(
            settings: settings,
            client: client,
            codexClient: codexClient,
            scanner: CostScanner(),
            codexScanner: CostScanner(codexFetcher: CodexCostFetcher()),
            persistence: StatePersistence())
        let scheduler = RefreshScheduler(store: store)

        settings.onRefreshFrequencyChange = { [weak scheduler] frequency in
            scheduler?.start(interval: frequency.interval)
        }
        settings.onCostSettingsChange = { [weak store] in
            store?.costSettingsDidChange()
        }
        settings.onProviderEnabledChange = { [weak store] provider, enabled in
            store?.providerEnabledDidChange(provider, enabled: enabled)
        }
        // Flipping prompts ON refreshes immediately so the prompt appears and the card heals; OFF does nothing.
        settings.onClaudeKeychainPromptsChange = { [weak store] enabled in
            guard enabled, let store else { return }
            Task { await store.refresh(trigger: .manual) }
        }

        // Update lane (strictly opt-in): inert until the gate is true; the toggle arms or wipes it.
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        #if DEBUG
        // Debug builds may point the checker at a scratch repo for end-to-end update testing.
        let updateRepoSlug = UserDefaults.standard.string(forKey: "sturtbar.debug.updateRepoSlug")
            ?? GitHubReleaseClient.defaultRepoSlug
        #else
        let updateRepoSlug = GitHubReleaseClient.defaultRepoSlug
        #endif
        let updateStore = UpdateStore(
            settings: settings,
            checker: GitHubReleaseClient(repoSlug: updateRepoSlug, userAgent: "SturtBar/\(appVersion ?? "dev")"),
            installer: UpdateInstaller())
        settings.onUpdateChecksEnabledChange = { [weak updateStore] enabled in
            updateStore?.updateChecksEnabledDidChange(enabled)
        }

        // Quota notifications. Contract (UsageStore.onQuotaThresholdCrossing): fires synchronously
        // on the MainActor mid-refresh; the notifier only reads settings and enqueues async
        // notification work — it never mutates store state or re-enters refresh.
        let quotaNotifier = QuotaNotifier()
        store.onQuotaThresholdCrossing = { [weak settings, weak quotaNotifier] provider, crossing in
            guard let settings, let quotaNotifier else { return }
            quotaNotifier.post(crossing, provider: provider, soundEnabled: settings.quotaWarningSoundEnabled)
        }

        // Windows (Settings/About) + icon/menu pipeline.
        let windows = WindowsController(settings: settings, updateStore: updateStore)
        let statusItemController = StatusItemController(
            store: store,
            settings: settings,
            windows: windows,
            updateStore: updateStore,
            debugUsageClient: client)
        statusItemController.start()

        self.settings = settings
        self.store = store
        self.scheduler = scheduler
        self.statusItemController = statusItemController
        self.quotaNotifier = quotaNotifier
        self.windows = windows
        self.updateStore = updateStore

        #if DEBUG
        // Live-verification driver (Phase 4b): only when STURTBAR_DEBUG_AUTOMENU=1.
        if MenuDebugDriver.isEnabled {
            let driver = MenuDebugDriver(controller: statusItemController, store: store)
            driver.start()
            self.menuDebugDriver = driver
        }
        // Reauth-banner mock: STURTBAR_DEBUG_MOCK_AUTH=expired|keychain|missing|waiting pins the Claude
        // auth state so the banner and its CTAs can be exercised against the live menu.
        if let pinned = Self.debugMockAuthState() {
            store.debugPinClaudeAuth(pinned)
        }
        #endif

        // Deferred launch work: cached state first, then the scheduler + startup fetch. The
        // update consent ask waits until the launch fetch settles so it never delays first data.
        Task(priority: .utility) {
            store.removeClaudeCredentialsIfDisabled()
            await store.loadPersistedState()
            scheduler.start(interval: settings.refreshFrequency.interval)
            await store.refresh(trigger: .launch)
            UpdateConsentPrompt.presentIfNeeded(settings: settings)
            updateStore.start()
        }

        // First lit 1852; standing watch since you installed it (BRAND.md §3.3 system moment).
        Self.log.info("Cape Willoughby. The light is lit; standing watch. The Keeper watches the water, not you.")
        if let state = Self.launchSignpostState {
            Signposts.launch.endInterval("launch", state)
            Self.launchSignpostState = nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.log.info("Dousing the light. The Passage is on its own.")
        self.statusItemController?.shutdown()
        self.store?.shutdown()
        self.scheduler?.stop()
        self.updateStore?.shutdown()
    }

    #if DEBUG
    private static func debugMockAuthState() -> AuthState? {
        switch ProcessInfo.processInfo.environment["STURTBAR_DEBUG_MOCK_AUTH"] {
        case "expired":
            .needsReauth(message: "Mocked expired session (STURTBAR_DEBUG_MOCK_AUTH).", remedy: .signIn)
        case "keychain":
            .needsReauth(message: "Mocked Keychain block (STURTBAR_DEBUG_MOCK_AUTH).", remedy: .keychainAccess)
        case "missing":
            .credentialsMissing
        case "waiting":
            .awaitingClaudeCode
        default:
            nil
        }
    }
    #endif
}

import Foundation

// MARK: - Links

/// Claude provider display metadata (inlined from the legacy provider descriptor).
public enum ClaudeLinks {
    public static let displayName = "Claude"
}

// MARK: - Errors

public enum ClaudeUsageError: LocalizedError, Sendable {
    static let scopeRemedy =
        "Run `claude /login` to sign in again. If you set STURTBAR_CLAUDE_OAUTH_TOKEN, remove it first."

    case parseFailed(String)
    case oauthFailed(String)
    /// The OAuth token is missing a required scope (e.g. `user:profile`). This is a permanent
    /// user-action state: the user must sign in again via `claude /login` (a `setup-token` token lacks
    /// `user:profile`, so that advice would loop).
    case scopeUnsatisfied(message: String)
    /// Typed pass-through of credential store failures; needs-reauth is derived from the typed cases, never strings.
    case credentials(ClaudeOAuthCredentialsError)
    /// Typed pass-through of usage endpoint failures (401/403/429/5xx/network).
    case fetch(ClaudeOAuthFetchError)

    public var errorDescription: String? {
        switch self {
        case let .parseFailed(details):
            "Could not parse Claude usage: \(details)"
        case let .oauthFailed(details):
            details
        case let .scopeUnsatisfied(message):
            message
        case let .credentials(error):
            error.errorDescription
        case let .fetch(error):
            error.errorDescription
        }
    }

    /// True when the underlying failure means the user must re-authenticate in Claude Code (`needsReauth`).
    public var indicatesAuthenticationRequired: Bool {
        switch self {
        case .scopeUnsatisfied, .fetch(.unauthorized):
            true
        case let .credentials(error):
            switch error {
            case .tokenExpired(source: .environment), .claudeKeychainAccessRequired:
                true
            default:
                false
            }
        default:
            false
        }
    }

    /// True when the token merely expired: Claude Code renews it when it next runs, so SturtBar waits.
    public var indicatesAwaitingClaudeCode: Bool {
        guard case let .credentials(.tokenExpired(source)) = self else { return false }
        return source != .environment
    }

    /// True when the remedy is granting Keychain access, not a fresh sign-in. Typed refinement of
    /// `indicatesAuthenticationRequired`.
    public var indicatesKeychainAccessRequired: Bool {
        guard case .credentials(.claudeKeychainAccessRequired) = self else { return false }
        return true
    }

    /// True when no Claude credentials exist at all and the user needs to run `claude` to log in.
    /// Phase 3 maps this → "run claude to log in" UX.
    public var indicatesCredentialsMissing: Bool {
        guard case let .credentials(error) = self else { return false }
        switch error {
        case .notFound, .missingOAuth, .missingAccessToken, .decodeFailed:
            return true
        default:
            return false
        }
    }
}

// MARK: - ClaudeUsageService

/// Fetches Claude usage via the OAuth usage endpoint.
///
/// Synchronous keychain work happens inside the credentials store (prompts, /usr/bin/security
/// spawn); this service is designed to be wrapped in an actor (`ClaudeUsageClient`) in a later
/// phase, so its public API is async and Sendable-clean.
public struct ClaudeUsageService: Sendable {
    private struct Configuration {
        let environment: [String: String]
        let allowStartupBootstrapPrompt: Bool
    }

    private let configuration: Configuration
    private let credentialSession = ClaudeCredentialSession()
    private let transport: any HTTPTransport
    private static let log = SturtBarLog.logger("claude-usage")
    /// A 401 this close to `expiresAt` is the server's clock running ahead, so it counts as an expiry.
    static let expiryClockSkewAllowance: TimeInterval = 60

    var environment: [String: String] {
        self.configuration.environment
    }

    var allowStartupBootstrapPrompt: Bool {
        self.configuration.allowStartupBootstrapPrompt
    }

    /// Creates a new ClaudeUsageService.
    /// - Parameters:
    ///   - transport: HTTP transport used for the usage endpoint (injectable for tests).
    ///   - environment: Process environment (default: current process environment).
    ///   - allowStartupBootstrapPrompt: Allows one background keychain prompt during app startup
    ///     when no cached credentials exist and the prompt policy is `onlyOnUserAction`.
    public init(
        transport: any HTTPTransport = HTTPClient.shared,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowStartupBootstrapPrompt: Bool = false)
    {
        self.transport = transport
        self.configuration = Configuration(
            environment: environment,
            allowStartupBootstrapPrompt: allowStartupBootstrapPrompt)
    }

    /// Loads the latest Claude usage snapshot.
    /// - Parameters:
    ///   - interaction: Drives keychain prompt policy; background fetches never prompt and respect
    ///     the cooldown; user-initiated fetches may prompt and bypass the cooldown.
    ///   - phase: Refresh phase; `.startup` activates the one-time bootstrap prompt override when
    ///     passed explicitly. The default `.regular` leaves any ambient `RefreshContext.$current`
    ///     binding from the caller untouched, so startup-bootstrap code that binds the TaskLocal
    ///     itself still works without passing the parameter.
    public func fetchUsage(
        interaction: Interaction,
        phase: RefreshPhase = .regular) async throws -> ProviderUsageSnapshot
    {
        try await InteractionContext.$current.withValue(interaction) {
            if phase != .regular {
                try await RefreshContext.$current.withValue(phase) {
                    try await self.fetchWithCredentialChecks()
                }
            } else {
                try await self.fetchWithCredentialChecks()
            }
        }
    }

    private var tracksCredentials: Bool {
        guard self.environment[ClaudeOAuthCredentialsStore.environmentTokenKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return false }
        #if DEBUG
        if Self.credentialSessionOverride != nil { return true }
        if TestEnvironment.isRunningUnderTests { return false }
        #endif
        return true
    }

    private var session: ClaudeCredentialSession {
        #if DEBUG
        if let override = Self.credentialSessionOverride { return override }
        #endif
        return self.credentialSession
    }

    public func currentAccountKey() async -> String? {
        guard self.tracksCredentials else { return nil }
        return await self.session.currentAccountKey()
    }

    /// Deletes SturtBar's stored copy of the sign-in; Claude Code's own stores are never touched.
    public func removeStoredCredentials() async {
        await self.session.reset()
    }

    private func fetchWithCredentialChecks() async throws -> ProviderUsageSnapshot {
        for attempt in 0...1 {
            do {
                let result = try await OAuthExecutor(service: self).load(allowUnauthorizedRetry: attempt == 0)
                try Task.checkCancellation()
                if !self.tracksCredentials { return result.snapshot }
                if await self.session.validateResponse(
                    generation: result.generation, observer: ClaudeCredentialEvents.handler)
                {
                    return result.snapshot
                }
            } catch ClaudeUsageError.fetch(.unauthorized) where attempt == 0 {
                if self.tracksCredentials {
                    _ = await self.session.validateResponse(observer: ClaudeCredentialEvents.handler)
                }
            } catch ClaudeUsageError.credentials(.signInChanging) {
                if attempt == 1 { throw ClaudeUsageError.credentials(.signInChanging) }
            } catch {
                if self.tracksCredentials, !(error is CancellationError) {
                    _ = await self.session.validateResponse(observer: ClaudeCredentialEvents.handler)
                }
                throw error
            }
        }
        throw ClaudeUsageError.credentials(.signInChanging)
    }

    // MARK: - Keychain prompt policy

    struct ClaudeOAuthKeychainPromptPolicy {
        let mode: ClaudeOAuthKeychainPromptMode
        let interaction: Interaction

        var canPromptNow: Bool {
            switch self.mode {
            case .never:
                false
            case .onlyOnUserAction:
                self.interaction == .userInitiated
            case .always:
                true
            }
        }

        /// Respect the Keychain prompt cooldown for background operations to avoid spamming system dialogs.
        /// User actions (menu open / refresh / settings) are allowed to bypass the cooldown.
        var shouldRespectKeychainPromptCooldown: Bool {
            self.interaction != .userInitiated
        }

        var interactionLabel: String {
            self.interaction == .userInitiated ? "user" : "background"
        }
    }

    static func currentClaudeOAuthInteractivePromptPolicy() -> ClaudeOAuthKeychainPromptPolicy {
        let policy = ClaudeOAuthKeychainPromptPolicy(
            mode: ClaudeOAuthKeychainPromptPreference.securityFrameworkFallbackMode(),
            interaction: InteractionContext.current)

        // User actions should be able to immediately retry a Security.framework fallback repair after a background
        // cooldown was recorded, even when /usr/bin/security is the primary reader.
        if policy.interaction == .userInitiated {
            if ClaudeOAuthKeychainAccessGate.clearDenied() {
                Self.log.info("Claude OAuth keychain cooldown cleared by user action")
            }
        }
        return policy
    }

    // MARK: - Testing seams

    #if DEBUG
    @TaskLocal static var credentialSessionOverride: ClaudeCredentialSession?
    @TaskLocal static var loadOAuthCredentialsOverride: (@Sendable (
        [String: String],
        Bool,
        Bool) async throws -> ClaudeOAuthCredentials)?
    @TaskLocal static var fetchOAuthUsageOverride: (@Sendable (String) async throws -> OAuthUsageResponse)?
    @TaskLocal static var hasCachedCredentialsOverride: Bool?
    /// Any saved copy, expired or not; gates the startup bootstrap prompt.
    @TaskLocal static var hasAnyCachedCredentialsOverride: Bool?
    #endif

    // MARK: - OAuth executor

    private struct CredentialUsageResult {
        let snapshot: ProviderUsageSnapshot
        let generation: UUID?
    }

    private struct OAuthExecutor {
        let service: ClaudeUsageService

        func load(allowUnauthorizedRetry: Bool) async throws -> CredentialUsageResult {
            var loadedRecord: ClaudeOAuthCredentialRecord?
            do {
                let promptPolicy = ClaudeUsageService.currentClaudeOAuthInteractivePromptPolicy()
                let fallback: @Sendable () async throws -> ClaudeOAuthCredentialRecord = {
                    let hasCache = self.resolveHasCache()
                    let startupBootstrapOverride = self.shouldAllowStartupBootstrapPrompt(
                        policy: promptPolicy,
                        hasCache: hasCache)
                    let allowKeychainPrompt = (promptPolicy.canPromptNow || startupBootstrapOverride) && !hasCache
                    ClaudeUsageService.logOAuthBootstrapPromptDecision(
                        allowKeychainPrompt: allowKeychainPrompt,
                        policy: promptPolicy,
                        hasCache: hasCache,
                        startupBootstrapOverride: startupBootstrapOverride)
                    return try await ClaudeOAuthCredentialsStore.$allowBackgroundPromptBootstrap
                        .withValue(startupBootstrapOverride) {
                            try await ClaudeOAuthCredentialsStore.$managesFreshness
                                .withValue(self.service.tracksCredentials) {
                                    try await ClaudeUsageService.loadOAuthCredentials(
                                        environment: self.service.environment,
                                        allowKeychainPrompt: allowKeychainPrompt,
                                        respectKeychainPromptCooldown: promptPolicy.shouldRespectKeychainPromptCooldown)
                                }
                        }
                }
                let record: ClaudeOAuthCredentialRecord = if self.service.tracksCredentials {
                    try await self.service.session.load(
                        force: ClaudeCredentialEvents.forceCheck || RefreshContext.current == .startup,
                        allowPrompt: promptPolicy.canPromptNow,
                        observer: ClaudeCredentialEvents.handler,
                        fallback: fallback)
                } else {
                    try await fallback()
                }
                loadedRecord = record
                let credentials = record.credentials
                let generation = self.service.tracksCredentials ? await self.service.session.currentGeneration() : nil

                try self.validateRequiredOAuthScope(credentials)
                let usage = try await self.service.fetchOAuthUsage(accessToken: credentials.accessToken)
                return try CredentialUsageResult(
                    snapshot: ClaudeUsageService.mapOAuthUsage(usage, credentials: credentials, now: Date()),
                    generation: generation)
            } catch let error as CancellationError {
                throw error
            } catch let error as ClaudeUsageError {
                throw error
            } catch let error as ClaudeOAuthCredentialsError {
                throw ClaudeUsageError.credentials(error)
            } catch let error as ClaudeOAuthFetchError {
                if case .rateLimited = error {
                    throw ClaudeUsageError.fetch(error)
                }
                ClaudeOAuthCredentialsStore.invalidateCache()
                if case .unauthorized = error, allowUnauthorizedRetry {
                    ClaudeUsageService.log.info(
                        "Claude OAuth usage fetch unauthorized; invalidated cache and retrying once")
                    throw ClaudeUsageError.fetch(error)
                }
                if case .unauthorized = error,
                   let record = loadedRecord,
                   let expiresAt = record.credentials.expiresAt,
                   expiresAt.timeIntervalSinceNow <= ClaudeUsageService.expiryClockSkewAllowance
                {
                    throw ClaudeUsageError.credentials(.tokenExpired(source: record.expirySource))
                }
                if case let .serverError(statusCode, body) = error,
                   statusCode == 403,
                   body?.contains("user:profile") ?? false
                {
                    throw ClaudeUsageError.scopeUnsatisfied(
                        message: "Claude's sign-in can't read usage (missing the user:profile scope). "
                            + ClaudeUsageError.scopeRemedy)
                }
                throw ClaudeUsageError.fetch(error)
            } catch {
                throw ClaudeUsageError.oauthFailed(error.localizedDescription)
            }
        }

        /// Resolves whether cached credentials already exist.
        ///
        /// **DEBUG seam contract (load-override-set ⇒ hasCache defaults false)**:
        /// 1. `hasCachedCredentialsOverride` explicitly set   → use that value (test controls)
        /// 2. `loadOAuthCredentialsOverride` is non-nil       → treat as no-cache (the override
        ///    supplies its own credentials, so the real keychain state is irrelevant)
        /// 3. Otherwise                                        → query the real credentials store
        private func resolveHasCache(includingExpired: Bool = false) -> Bool {
            #if DEBUG
            if includingExpired, let explicit = ClaudeUsageService.hasAnyCachedCredentialsOverride {
                return explicit
            }
            if let explicit = ClaudeUsageService.hasCachedCredentialsOverride {
                return explicit
            }
            if ClaudeUsageService.loadOAuthCredentialsOverride != nil {
                return false
            }
            #endif
            return ClaudeOAuthCredentialsStore.hasCachedCredentials(
                environment: self.service.environment,
                includingExpired: includingExpired)
        }

        private func shouldAllowStartupBootstrapPrompt(
            policy: ClaudeOAuthKeychainPromptPolicy,
            hasCache: Bool) -> Bool
        {
            guard self.service.allowStartupBootstrapPrompt else { return false }
            guard !hasCache else { return false }
            guard ClaudeOAuthKeychainPromptPreference.securityFrameworkFallbackMode() == .onlyOnUserAction else {
                return false
            }
            guard policy.interaction == .background else { return false }
            guard RefreshContext.current == .startup else { return false }
            // Bootstrap only when nothing is saved: an expired copy means SturtBar was set up and is waiting.
            return !self.resolveHasCache(includingExpired: true)
        }

        private func validateRequiredOAuthScope(_ credentials: ClaudeOAuthCredentials) throws {
            guard credentials.scopes.contains("user:profile") else {
                let scopes = credentials.scopes.joined(separator: ", ")
                let detail = scopes.isEmpty
                    ? "Claude's sign-in can't read usage (missing the user:profile scope)."
                    : "Claude's sign-in can't read usage (missing the user:profile scope; has \(scopes))."
                throw ClaudeUsageError.scopeUnsatisfied(message: detail + " " + ClaudeUsageError.scopeRemedy)
            }
        }
    }

    // MARK: - Store / endpoint access

    private static func logOAuthBootstrapPromptDecision(
        allowKeychainPrompt: Bool,
        policy: ClaudeOAuthKeychainPromptPolicy,
        hasCache: Bool,
        startupBootstrapOverride: Bool)
    {
        guard allowKeychainPrompt else { return }
        self.log.info(
            "Claude OAuth keychain prompt allowed (bootstrap)",
            metadata: [
                "interaction": policy.interactionLabel,
                "promptMode": policy.mode.rawValue,
                "hasCache": "\(hasCache)",
                "startupBootstrapOverride": "\(startupBootstrapOverride)",
            ])
    }

    private static func loadOAuthCredentials(
        environment: [String: String],
        allowKeychainPrompt: Bool,
        respectKeychainPromptCooldown: Bool) async throws -> ClaudeOAuthCredentialRecord
    {
        #if DEBUG
        if let override = loadOAuthCredentialsOverride {
            return try await ClaudeOAuthCredentialRecord(
                credentials: override(environment, allowKeychainPrompt, respectKeychainPromptCooldown),
                owner: .claudeCLI,
                source: .claudeKeychain)
        }
        #endif
        return try ClaudeOAuthCredentialsStore.loadForUsage(
            environment: environment,
            allowKeychainPrompt: allowKeychainPrompt,
            respectKeychainPromptCooldown: respectKeychainPromptCooldown)
    }

    private func fetchOAuthUsage(accessToken: String) async throws -> OAuthUsageResponse {
        #if DEBUG
        if let override = Self.fetchOAuthUsageOverride {
            return try await override(accessToken)
        }
        #endif
        return try await ClaudeOAuthUsageFetcher.fetchUsage(accessToken: accessToken, transport: self.transport)
    }

    // MARK: - OAuth usage mapping

    private static let weeklyWindowMinutes = 7 * 24 * 60

    private static func mapOAuthUsage(
        _ usage: OAuthUsageResponse,
        credentials: ClaudeOAuthCredentials,
        now: Date = Date()) throws -> ProviderUsageSnapshot
    {
        func makeWindow(_ window: OAuthUsageWindow?, windowMinutes: Int?) -> RateWindow? {
            guard let window,
                  let utilization = window.utilization
            else { return nil }
            let resetDate = ServerTime.resetDate(ClaudeOAuthUsageFetcher.parseISO8601Date(window.resetsAt), now: now)
            let resetDescription = resetDate.map(Self.formatResetDate)
            return RateWindow(
                usedPercent: utilization,
                windowMinutes: windowMinutes,
                resetsAt: resetDate,
                resetDescription: resetDescription)
        }

        let loginMethod = ClaudePlan.oauthLoginMethod(
            subscriptionType: credentials.subscriptionType,
            rateLimitTier: credentials.rateLimitTier)
        let primary = makeWindow(usage.fiveHour, windowMinutes: 5 * 60)
            ?? makeWindow(usage.sevenDay, windowMinutes: Self.weeklyWindowMinutes)
            ?? makeWindow(usage.sevenDayOAuthApps, windowMinutes: Self.weeklyWindowMinutes)
            ?? makeWindow(usage.sevenDaySonnet, windowMinutes: Self.weeklyWindowMinutes)
            ?? makeWindow(usage.sevenDayOpus, windowMinutes: Self.weeklyWindowMinutes)
        let treatAsSpendLimit = primary == nil && usage.extraUsage?.isEnabled == true
        let providerCost = Self.oauthExtraUsageCost(
            usage.extraUsage,
            loginMethod: loginMethod,
            treatAsSpendLimit: treatAsSpendLimit,
            now: now)

        let modelWeeklyWindows = Self.oauthModelWeeklyWindows(from: usage, now: now)

        guard let primary else {
            if let spendLimit = Self.oauthSpendLimitWindow(from: providerCost, extraUsage: usage.extraUsage) {
                return ProviderUsageSnapshot(
                    primary: spendLimit,
                    primaryWindowKind: .spendLimit,
                    secondary: nil,
                    opus: nil,
                    extraRateWindows: Self.oauthExtraRateWindows(from: usage, now: now),
                    modelWeeklyWindows: modelWeeklyWindows,
                    providerCost: providerCost,
                    updatedAt: now,
                    loginMethod: loginMethod)
            }
            throw ClaudeUsageError.parseFailed("missing session data")
        }

        let weekly = makeWindow(usage.sevenDay, windowMinutes: Self.weeklyWindowMinutes)
        var modelSpecific = makeWindow(
            usage.sevenDaySonnet ?? usage.sevenDayOpus,
            windowMinutes: Self.weeklyWindowMinutes)
        // A scoped row for the same model supersedes the legacy keyed slot; drop the duplicate.
        let legacyModelName = usage.sevenDaySonnet != nil ? "Sonnet" : "Opus"
        if modelWeeklyWindows.contains(where: { $0.title.caseInsensitiveCompare(legacyModelName) == .orderedSame }) {
            modelSpecific = nil
        }
        let extraRateWindows = Self.oauthExtraRateWindows(from: usage, now: now)

        return ProviderUsageSnapshot(
            primary: primary,
            secondary: weekly,
            opus: modelSpecific,
            extraRateWindows: extraRateWindows,
            modelWeeklyWindows: modelWeeklyWindows,
            providerCost: providerCost,
            updatedAt: now,
            loginMethod: loginMethod)
    }

    private static func oauthExtraUsageCost(
        _ extra: OAuthExtraUsage?,
        loginMethod: String?,
        treatAsSpendLimit: Bool = false,
        now: Date = Date()) -> ProviderCostSnapshot?
    {
        guard let extra, extra.isEnabled == true else { return nil }
        guard let used = extra.usedCredits,
              let limit = extra.monthlyLimit
        else { return nil }
        let currency = extra.currency?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (currency?.isEmpty ?? true) ? "USD" : currency!
        let isSpendLimit = treatAsSpendLimit || ClaudePlan.fromCompatibilityLoginMethod(loginMethod) == .enterprise
        // Claude's OAuth API returns values in cents (minor units); always convert to dollars.
        let normalizedUsed = used / 100.0
        let normalizedLimit = limit / 100.0
        return ProviderCostSnapshot(
            used: normalizedUsed,
            limit: normalizedLimit,
            currencyCode: code,
            period: isSpendLimit ? "Spend limit" : "Monthly cap",
            resetsAt: nil,
            updatedAt: now)
    }

    private static func oauthSpendLimitWindow(
        from providerCost: ProviderCostSnapshot?,
        extraUsage: OAuthExtraUsage?) -> RateWindow?
    {
        guard let providerCost,
              providerCost.limit > 0
        else { return nil }
        let usedPercent = extraUsage?.utilization ?? (providerCost.used / providerCost.limit) * 100
        let used = UsageFormatter.currencyString(providerCost.used, currencyCode: providerCost.currencyCode)
        let limit = UsageFormatter.currencyString(providerCost.limit, currencyCode: providerCost.currencyCode)
        return RateWindow(
            usedPercent: min(100, max(0, usedPercent)),
            windowMinutes: nil,
            resetsAt: providerCost.resetsAt,
            resetDescription: "\(providerCost.period ?? "Spend limit"): \(used) / \(limit)")
    }

    private static func oauthExtraRateWindows(from usage: OAuthUsageResponse, now: Date) -> [NamedRateWindow] {
        let definitions: [(id: String, title: String, window: OAuthUsageWindow?)] = [
            (id: "claude-routines", title: "Daily Routines", window: usage.sevenDayRoutines),
        ]
        return definitions.compactMap { definition in
            guard let window = definition.window, let utilization = window.utilization else { return nil }
            let resetDate = ServerTime.resetDate(ClaudeOAuthUsageFetcher.parseISO8601Date(window.resetsAt), now: now)
            let resetDescription = resetDate.map(Self.formatResetDate)
            return NamedRateWindow(
                id: definition.id,
                title: definition.title,
                window: RateWindow(
                    usedPercent: utilization,
                    windowMinutes: Self.weeklyWindowMinutes,
                    resetsAt: resetDate,
                    resetDescription: resetDescription))
        }
    }

    /// One window per `weekly_scoped` limit entry; skips unnamed/non-finite entries, collapses duplicate models.
    private static func oauthModelWeeklyWindows(from usage: OAuthUsageResponse, now: Date) -> [NamedRateWindow] {
        guard let limits = usage.limits else { return [] }
        var seenIDs: Set<String> = []
        return limits.compactMap { limit in
            guard limit.kind == "weekly_scoped",
                  !(limit.modelID ?? "").hasSuffix("all_models"),
                  let percent = limit.percent, percent.isFinite,
                  let title = limit.modelDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty
            else { return nil }
            let id = "model-weekly-" + title.lowercased().replacingOccurrences(of: " ", with: "-")
            guard seenIDs.insert(id).inserted else { return nil }
            let resetDate = ServerTime.resetDate(ClaudeOAuthUsageFetcher.parseISO8601Date(limit.resetsAt), now: now)
            return NamedRateWindow(
                id: id,
                title: title,
                window: RateWindow(
                    usedPercent: percent,
                    windowMinutes: Self.weeklyWindowMinutes,
                    resetsAt: resetDate,
                    resetDescription: resetDate.map(Self.formatResetDate)))
        }
    }

    private static func formatResetDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d 'at' h:mma"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }
}

#if DEBUG
extension ClaudeUsageService {
    public static func _mapOAuthUsageForTesting(
        _ data: Data,
        rateLimitTier: String? = nil,
        subscriptionType: String? = nil,
        now: Date = Date()) throws -> ProviderUsageSnapshot
    {
        let usage = try ClaudeOAuthUsageFetcher.decodeUsageResponse(data)
        let creds = ClaudeOAuthCredentials(
            accessToken: "test",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            scopes: [],
            rateLimitTier: rateLimitTier,
            subscriptionType: subscriptionType)
        return try Self.mapOAuthUsage(usage, credentials: creds, now: now)
    }
}
#endif

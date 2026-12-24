import Foundation
import Testing
@testable import SturtBarCore

struct ClaudeCredentialCacheTests {
    @Test
    func `account bindings and tokens survive memory and persisted cache reads in both directions`() throws {
        let service = "sturtbar-switch-cache-\(UUID())"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try KeychainCacheStore.withServiceOverrideForTesting(service) {
            KeychainCacheStore.setTestStoreForTesting(true)
            defer { KeychainCacheStore.setTestStoreForTesting(false) }
            try ClaudeOAuthCredentialsStore.withIsolatedCredentialsFileTrackingForTesting {
                try ClaudeOAuthCredentialsStore.withCredentialsURLOverrideForTesting(file) {
                    try ClaudeOAuthCredentialsStore.withIsolatedMemoryCacheForTesting {
                        for account in ["a", "b", "a"] {
                            let data = Data("""
                            {"claudeAiOauth":{"accessToken":"token-\(account)","scopes":["user:profile"],
                            "expiresAt":\(Int(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000))}}
                            """.utf8)
                            let record = try ClaudeOAuthCredentialRecord(
                                credentials: ClaudeOAuthCredentials.parse(data: data),
                                source: .claudeKeychain,
                                cacheData: data)
                            let binding = ClaudeCredentialBinding(
                                observation: ClaudeCredentialObservation(
                                    accountKey: account,
                                    keychain: "item-\(account)"),
                                excludedFile: "stale-file")
                            ClaudeOAuthCredentialsStore.commitRecord(record, binding: binding)
                            try ClaudeOAuthCredentialsStore.$managesFreshness.withValue(true) {
                                let memory = try ClaudeOAuthCredentialsStore.loadForUsage(environment: [:])
                                #expect(memory.source == .memoryCache)
                                #expect(memory.credentials.accessToken == "token-\(account)")
                                try ClaudeOAuthCredentialsStore.withIsolatedMemoryCacheForTesting {
                                    let persisted = try ClaudeOAuthCredentialsStore.loadForUsage(environment: [:])
                                    #expect(persisted.source == .cacheKeychain)
                                    #expect(persisted.credentials.accessToken == "token-\(account)")
                                }
                            }
                            #expect(ClaudeOAuthCredentialsStore.sessionCache()?.binding?.observation
                                .accountKey == account)
                            #expect(ClaudeOAuthCredentialsStore.sessionCache()?.binding?.excludedFile == "stale-file")
                        }
                        let invalidated = ClaudeCredentialBinding(
                            observation: ClaudeCredentialObservation(accountKey: "c", keychain: "item-c"),
                            invalidated: true)
                        ClaudeOAuthCredentialsStore.bindCache(invalidated)
                        #expect(ClaudeOAuthCredentialsStore.hasCachedCredentials(environment: [:]) == false)
                        #expect(ClaudeOAuthCredentialsStore.sessionCache()?.binding?.invalidated == true)
                    }
                }
            }
        }
    }

    @Test
    func `legacy credential cache decodes without an account binding`() throws {
        let data = Data("""
        {"data":"e30=","storedAt":1000}
        """.utf8)
        let entry = try JSONDecoder().decode(ClaudeOAuthCredentialsStore.CacheEntry.self, from: data)
        #expect(entry.binding == nil)
        #expect(entry.owner == nil)
        #expect(entry.data == Data("{}".utf8))
    }

    @Test
    func `the saved copy holds only the fields usage needs`() throws {
        try self.withIsolatedStorage { _ in
            let data = Data(Self.fullRecord.utf8)
            let credentials = try ClaudeOAuthCredentials.parse(data: data)
            let record = ClaudeOAuthCredentialRecord(
                credentials: credentials, source: .claudeKeychain, cacheData: data)
            ClaudeOAuthCredentialsStore.commitRecord(record, binding: Self.binding)
            try self.expectTrimmed(#require(self.storedEntry()), matches: credentials)
        }
    }

    @Test
    func `a copy saved from the credentials file holds only the fields usage needs`() throws {
        try self.withIsolatedStorage { file in
            let data = Data(Self.fullRecord.utf8)
            try data.write(to: file)
            let record = try ClaudeOAuthCredentialsStore.loadForUsage(environment: [:])
            #expect(record.source == .credentialsFile)
            try self.expectTrimmed(#require(self.storedEntry()), matches: ClaudeOAuthCredentials.parse(data: data))
        }
    }

    @Test
    func `a full copy from an earlier version is rewritten on first load`() throws {
        try self.withIsolatedStorage { _ in
            let data = Data(Self.fullRecord.utf8)
            let storedAt = Date(timeIntervalSince1970: 1_700_000_000)
            var full = ClaudeOAuthCredentialsStore.CacheEntry(data: data, storedAt: storedAt, owner: .claudeCLI)
            full.binding = Self.binding
            KeychainCacheStore.store(key: .oauthClaude, entry: full)

            #expect(ClaudeOAuthCredentialsStore.sessionCache()?.storedAt == storedAt)

            let rewritten = try #require(self.storedEntry())
            try self.expectTrimmed(rewritten, matches: ClaudeOAuthCredentials.parse(data: data))
            #expect(rewritten.storedAt == storedAt)
            #expect(rewritten.owner == .claudeCLI)
            #expect(rewritten.binding?.observation == Self.binding.observation)
            #expect(rewritten.binding?.excludedFile == Self.binding.excludedFile)

            let loaded = try ClaudeOAuthCredentialsStore.$managesFreshness.withValue(true) {
                try ClaudeOAuthCredentialsStore.loadForUsage(environment: [:])
            }
            #expect(loaded.source == .cacheKeychain)
            #expect(loaded.credentials.accessToken == "token-full")
            #expect(self.storedEntry()?.data == rewritten.data)
        }
    }

    @Test
    func `an unreadable copy is emptied but keeps its account binding`() {
        self.withIsolatedStorage { _ in
            var damaged = ClaudeOAuthCredentialsStore.CacheEntry(
                data: Data("refresh-full, not json".utf8), storedAt: Date(), owner: .claudeCLI)
            damaged.binding = Self.binding
            KeychainCacheStore.store(key: .oauthClaude, entry: damaged)

            #expect(ClaudeOAuthCredentialsStore.sessionCache()?.binding?.observation == Self.binding.observation)
            #expect(self.storedEntry()?.data.isEmpty == true)
        }
    }

    @Test
    func `removing the stored copy clears the token, the binding and both fingerprints`() throws {
        let fingerprints = ClaudeOAuthCredentialsStore.ClaudeKeychainFingerprintStore(
            fingerprint: .init(modifiedAt: 1, createdAt: 1, persistentRefHash: "fixture"))
        try ClaudeOAuthCredentialsStore.withClaudeKeychainFingerprintStoreOverrideForTesting(fingerprints) {
            try self.withIsolatedStorage { file in
                try Data(Self.fullRecord.utf8).write(to: file)
                _ = try ClaudeOAuthCredentialsStore.loadForUsage(environment: [:])
                ClaudeOAuthCredentialsStore.bindCache(Self.binding)
                #expect(self.storedEntry()?.binding != nil)
                #expect(ClaudeOAuthCredentialsStore.invalidateCacheIfCredentialsFileChanged() == false)
                try FileManager.default.removeItem(at: file)

                ClaudeOAuthCredentialsStore.removeStoredCopy()

                #expect(self.storedEntry() == nil)
                #expect(fingerprints.fingerprint == nil)
                #expect(ClaudeOAuthCredentialsStore.hasCachedCredentials(environment: [:]) == false)
                #expect(ClaudeOAuthCredentialsStore.invalidateCacheIfCredentialsFileChanged() == false)
            }
        }
    }

    private static let fullRecord = """
    {"claudeAiOauth":{"accessToken":"token-full","refreshToken":"refresh-full","expiresAt":4102444800000,
    "scopes":["user:profile","user:inference"],"rateLimitTier":"default_claude_max_20x","subscriptionType":"max"},
    "mcpOAuth":{"server":{"accessToken":"mcp-token","refreshToken":"mcp-refresh"}},"organizationUuid":"org-id"}
    """

    private static let binding = ClaudeCredentialBinding(
        observation: ClaudeCredentialObservation(accountKey: "account", keychain: "item"),
        excludedFile: "stale-file")

    private func storedEntry() -> ClaudeOAuthCredentialsStore.CacheEntry? {
        guard case let .found(entry) = KeychainCacheStore.load(
            key: .oauthClaude, as: ClaudeOAuthCredentialsStore.CacheEntry.self) else { return nil }
        return entry
    }

    private func expectTrimmed(
        _ entry: ClaudeOAuthCredentialsStore.CacheEntry,
        matches expected: ClaudeOAuthCredentials) throws
    {
        let text = try #require(String(bytes: entry.data, encoding: .utf8))
        for unused in ["refresh", "mcp", "org"] {
            #expect(!text.localizedCaseInsensitiveContains(unused))
        }
        let saved = try ClaudeOAuthCredentials.parse(data: entry.data)
        #expect(saved.accessToken == expected.accessToken)
        #expect(saved.expiresAt == expected.expiresAt)
        #expect(saved.scopes == expected.scopes)
        #expect(saved.rateLimitTier == expected.rateLimitTier)
        #expect(saved.subscriptionType == expected.subscriptionType)
    }

    private func withIsolatedStorage(operation: (URL) throws -> Void) rethrows {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try KeychainCacheStore.withServiceOverrideForTesting("sturtbar-stored-copy-\(UUID())") {
            KeychainCacheStore.setTestStoreForTesting(true)
            defer { KeychainCacheStore.setTestStoreForTesting(false) }
            try ClaudeOAuthCredentialsStore.withKeychainAccessOverrideForTesting(true) {
                try ClaudeOAuthCredentialsStore.withIsolatedCredentialsFileTrackingForTesting {
                    try ClaudeOAuthCredentialsStore.withIsolatedMemoryCacheForTesting {
                        try ClaudeOAuthCredentialsStore.withCredentialsURLOverrideForTesting(file) {
                            try operation(file)
                        }
                    }
                }
            }
        }
    }
}

// ManagedSettingsTests.swift: how forced values are read, and what each one means.

import Foundation
import Testing
@testable import SturtBarCore

struct ManagedSettingsTests {
    static let onOffKeys = ManagedSettingKey.allCases.filter { $0 != .keychainReadStrategy }

    @Test
    func `property list values keep their real type`() {
        #expect(ManagedSettingValue(propertyListValue: true as CFPropertyList) == .bool(true))
        #expect(ManagedSettingValue(propertyListValue: false as CFPropertyList) == .bool(false))
        #expect(ManagedSettingValue(propertyListValue: "true" as CFPropertyList) == .string("true"))
        #expect(ManagedSettingValue(propertyListValue: NSNumber(value: 1)) == .unreadable)
        #expect(ManagedSettingValue(propertyListValue: ["a"] as CFPropertyList) == .unreadable)
        #expect(ManagedSettingValue(propertyListValue: nil) == .unreadable)
    }

    @Test(arguments: onOffKeys)
    func `a forced false or a forced value of the wrong type means off`(key: ManagedSettingKey) {
        for value: ManagedSettingValue in [.bool(false), .string("true"), .unreadable] {
            let settings = ManagedSettings(source: FakeManagedSettings([key: value]))
            #expect(settings.forcesOff(key), "\(value)")
            for other in Self.onOffKeys where other != key {
                #expect(!settings.forcesOff(other))
            }
        }
    }

    @Test(arguments: onOffKeys)
    func `a forced true sets no limit`(key: ManagedSettingKey) {
        let settings = ManagedSettings(source: FakeManagedSettings([key: .bool(true)]))
        #expect(!settings.forcesOff(key))
        #expect(settings == ManagedSettings(source: FakeManagedSettings()))
        #expect(settings.summary == nil)
    }

    @Test
    func `the log summary names what is in force`() {
        let settings = ManagedSettings(source: FakeManagedSettings([
            .updateChecks: .bool(false),
            .codexProvider: .bool(false),
            .keychainReadStrategy: .string("securityFramework"),
        ]))
        #expect(settings.summary == "sturtbar.codexProviderEnabled=off sturtbar.updateChecksEnabled=off "
            + "claudeOAuthKeychainReadStrategy=securityFramework")
    }

    @Test
    func `the live reader finds nothing forced in the test process and reads a stored choice`() {
        let live = ManagedPreferences()
        for key in ManagedSettingKey.allCases {
            #expect(live.forcedValue(for: key) == nil)
        }
        let key = ManagedSettingKey.pricingFetch
        defer { UserDefaults.standard.removeObject(forKey: key.rawValue) }
        #expect(live.personalChoice(for: key) == nil)
        UserDefaults.standard.set(false, forKey: key.rawValue)
        #expect(live.personalChoice(for: key) == false)
    }
}

struct ManagedKeychainReadStrategyTests {
    private func strategy(
        forced: ManagedSettingValue?,
        stored: ClaudeOAuthKeychainReadStrategy) -> ClaudeOAuthKeychainReadStrategy
    {
        let name = "sturtbar-managed-strategy-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(stored.rawValue, forKey: ManagedSettingKey.keychainReadStrategy.rawValue)
        let managed = FakeManagedSettings(forced.map { [.keychainReadStrategy: $0] } ?? [:])
        return ClaudeOAuthKeychainReadStrategyPreference.current(userDefaults: defaults, managed: managed)
    }

    @Test
    func `a forced reader wins over the stored one`() {
        #expect(self.strategy(
            forced: .string("securityFramework"),
            stored: .securityCLIExperimental) == .securityFramework)
        #expect(self.strategy(
            forced: .string("securityCLIExperimental"),
            stored: .securityFramework) == .securityCLIExperimental)
    }

    @Test(arguments: [ManagedSettingValue.string("bogus"), .string(""), .bool(true), .bool(false), .unreadable])
    func `a forced value that names no reader means the security framework`(value: ManagedSettingValue) {
        #expect(self.strategy(forced: value, stored: .securityCLIExperimental) == .securityFramework)
    }

    @Test
    func `with nothing forced the stored reader decides`() {
        #expect(self.strategy(forced: nil, stored: .securityCLIExperimental) == .securityCLIExperimental)
        #expect(self.strategy(forced: nil, stored: .securityFramework) == .securityFramework)
    }
}

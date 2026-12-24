import Foundation

/// Every setting a configuration profile can force. docs/mdm.md and the schema list each one.
public enum ManagedSettingKey: String, CaseIterable, Sendable {
    case updateChecks = "sturtbar.updateChecksEnabled"
    case claudeProvider = "sturtbar.claudeProviderEnabled"
    case codexProvider = "sturtbar.codexProviderEnabled"
    case costUsage = "sturtbar.costUsageEnabled"
    case claudeDesktopSessions = "sturtbar.claudeDesktopSessionsEnabled"
    case pricingFetch = "sturtbar.pricingFetchEnabled"
    case keychainReadStrategy = "claudeOAuthKeychainReadStrategy"
}

public enum ManagedSettingValue: Equatable, Sendable {
    case bool(Bool)
    case string(String)
    case unreadable
}

public protocol ManagedSettingsSource: Sendable {
    /// The value a configuration profile forces, or nil when the key is not forced.
    func forcedValue(for key: ManagedSettingKey) -> ManagedSettingValue?
    /// The person's own stored choice, read past any forced value.
    func personalChoice(for key: ManagedSettingKey) -> Bool?
}

public struct ManagedPreferences: ManagedSettingsSource {
    public init() {}

    public func forcedValue(for key: ManagedSettingKey) -> ManagedSettingValue? {
        let name = key.rawValue as CFString
        guard CFPreferencesAppValueIsForced(name, kCFPreferencesCurrentApplication) else { return nil }
        let value = CFPreferencesCopyAppValue(name, kCFPreferencesCurrentApplication)
        return ManagedSettingValue(propertyListValue: value)
    }

    public func personalChoice(for key: ManagedSettingKey) -> Bool? {
        CFPreferencesCopyValue(
            key.rawValue as CFString,
            kCFPreferencesCurrentApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost) as? Bool
    }
}

extension ManagedSettingValue {
    init(propertyListValue value: CFPropertyList?) {
        if let value, CFGetTypeID(value) == CFBooleanGetTypeID() {
            self = .bool((value as? Bool) ?? false)
        } else if let string = value as? String {
            self = .string(string)
        } else {
            self = .unreadable
        }
    }
}

/// One reading of the forced values. Only off can be forced: a forced true leaves the person's choice alone.
public struct ManagedSettings: Equatable, Sendable {
    private let off: Set<ManagedSettingKey>
    public let keychainReadStrategy: ClaudeOAuthKeychainReadStrategy?

    public init(source: any ManagedSettingsSource) {
        self.off = Set(ManagedSettingKey.allCases.filter { key in
            guard key != .keychainReadStrategy, let value = source.forcedValue(for: key) else { return false }
            return value != .bool(true)
        })
        self.keychainReadStrategy = Self.keychainReadStrategy(source: source)
    }

    public func forcesOff(_ key: ManagedSettingKey) -> Bool {
        self.off.contains(key)
    }

    /// A forced value that is not a known reader means the Security framework, which starts no other program.
    static func keychainReadStrategy(source: any ManagedSettingsSource) -> ClaudeOAuthKeychainReadStrategy? {
        switch source.forcedValue(for: .keychainReadStrategy) {
        case nil: nil
        case let .string(raw): ClaudeOAuthKeychainReadStrategy(rawValue: raw) ?? .securityFramework
        case .bool, .unreadable: .securityFramework
        }
    }

    /// What is in force, for the log; nil when nothing is.
    public var summary: String? {
        var parts = self.off.map { "\($0.rawValue)=off" }.sorted()
        if let keychainReadStrategy {
            parts.append("\(ManagedSettingKey.keychainReadStrategy.rawValue)=\(keychainReadStrategy.rawValue)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

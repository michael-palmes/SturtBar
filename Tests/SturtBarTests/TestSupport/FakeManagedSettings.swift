import Synchronization
@testable import SturtBarCore

/// Forced values without a configuration profile; change them mid-test to install or lift a policy.
final class FakeManagedSettings: ManagedSettingsSource {
    private let forced: Mutex<[ManagedSettingKey: ManagedSettingValue]>
    private let personal: [ManagedSettingKey: Bool]

    init(_ forced: [ManagedSettingKey: ManagedSettingValue] = [:], personal: [ManagedSettingKey: Bool] = [:]) {
        self.forced = Mutex(forced)
        self.personal = personal
    }

    func force(_ values: [ManagedSettingKey: ManagedSettingValue]) {
        self.forced.withLock { $0 = values }
    }

    func forcedValue(for key: ManagedSettingKey) -> ManagedSettingValue? {
        self.forced.withLock { $0[key] }
    }

    func personalChoice(for key: ManagedSettingKey) -> Bool? {
        self.personal[key]
    }
}

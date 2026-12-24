// SettingsView.swift: settings form, six panes behind a segmented tab strip.
//
// A segmented Picker rather than TabView: macOS TabView has no intrinsic height, which left the
// hosted window degenerate at 1x32 and Settings invisible.
//
// Every control binds straight to SettingsStore (@Observable; didSet persists to UserDefaults),
// except Launch at Login, where SMAppService is the source of truth (see LaunchAtLoginManager).

import AppKit
import SturtBarCore
import SwiftUI

/// The settings panes, in tab-strip order.
private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case providers = "Providers"
    case display = "Display"
    case cost = "Cost"
    case notifications = "Notifications"
    case updates = "Updates"

    var id: String {
        self.rawValue
    }
}

struct SettingsView: View {
    @Bindable var settings: SettingsStore
    /// Update lane for the Updates section; nil in previews and tests.
    var updateStore: UpdateStore?
    /// Reports the content's natural size so WindowsController can size the window; nil in tests.
    var onNaturalSize: (@MainActor (CGSize) -> Void)?
    @State private var selectedTab: SettingsTab = .general
    /// Rendered strip width; the panes match it so edges align. 600 is the pre-layout fallback.
    @State private var stripWidth: CGFloat = 600
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled
    /// nil until the on-appear stat() resolves; the hint only renders for a definite "absent".
    @State private var codexAuthFileDetected: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Section", selection: self.$selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            // Natural width; the panes copy it so the window grows with the strip, never clips.
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                self.stripWidth = width
            }

            // Hidden panes stay laid out, so tab switches never resize the window.
            ZStack(alignment: .topLeading) {
                ForEach(SettingsTab.allCases) { tab in
                    self.paneContent(for: tab)
                        .opacity(tab == self.selectedTab ? 1 : 0)
                        .allowsHitTesting(tab == self.selectedTab)
                        .accessibilityHidden(tab != self.selectedTab)
                }
            }
        }
        .padding(20)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            self.onNaturalSize?(size)
        }
        .onAppear {
            self.launchAtLogin = LaunchAtLoginManager.isEnabled
            // Decision 7: one stat() per Settings open: never reads file contents, never runs
            // at launch. WindowsController recreates the root view each show, so this re-probes.
            self.codexAuthFileDetected = self.settings.managed.forcesOff(.codexProvider)
                ? nil
                : CodexCredentialsReader.authFileExists()
        }
    }

    @ViewBuilder private func paneContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general: self.pane { self.generalTab }
        case .providers: self.pane { self.providersTab }
        case .display: self.pane { self.displayTab }
        case .cost: self.pane { self.costTab }
        case .notifications: self.pane { self.notificationsTab }
        case .updates: self.pane { self.updatesTab }
        }
    }

    /// Fixed-width column with natural height, giving the form a real fitting size.
    private func pane(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            content()
        }
        .padding(.top, 6)
        .frame(width: self.stripWidth, alignment: .leading)
    }

    // MARK: - Providers

    @ViewBuilder private var providersTab: some View {
        PreferenceToggleRow(
            title: "Claude",
            subtitle: "Track Claude usage (api.anthropic.com, plus local Claude Code logs for cost).",
            iconProvider: .claude,
            isManaged: self.settings.managed.forcesOff(.claudeProvider),
            isOn: self.$settings.claudeProviderEnabled)

        if self.settings.claudeProviderEnabled {
            PreferenceToggleRow(
                title: "Ask for Keychain access when needed",
                subtitle: "Keychain prompts are needed to read Claude Code's sign-in; leaving this "
                    + "off can leave Claude usage blank until you allow access.",
                isOn: self.$settings.claudeKeychainPromptsEnabled)
                .padding(.leading, 20)
        }

        PreferenceToggleRow(
            title: "Codex",
            subtitle: "Track Codex usage (chatgpt.com; reads ~/.codex/auth.json, never writes it).",
            iconProvider: .codex,
            isManaged: self.settings.managed.forcesOff(.codexProvider),
            isOn: self.$settings.codexProviderEnabled)

        if self.codexAuthFileDetected == false {
            Text("codex CLI not detected (no ~/.codex/auth.json)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - General

    @ViewBuilder private var generalTab: some View {
        PreferenceToggleRow(
            title: "Launch at login",
            subtitle: "Start SturtBar automatically when you log in.",
            isOn: Binding(
                get: { self.launchAtLogin },
                set: { enabled in
                    LaunchAtLoginManager.setEnabled(enabled)
                    // SMAppService can refuse (e.g. `swift run` outside an app bundle);
                    // reflect the actual registration state back into the toggle.
                    self.launchAtLogin = LaunchAtLoginManager.isEnabled
                }))

        LabeledPickerRow(
            title: "Refresh usage",
            subtitle: "How often SturtBar fetches usage from enabled providers.")
        {
            Picker("Refresh usage", selection: self.$settings.refreshFrequency) {
                ForEach(RefreshFrequency.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
        }
        if self.settings.refreshFrequency == .manual {
            Text("Usage only refreshes when the menu opens or via Refresh Now.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }

        SettingsSection(title: "Menu bar") {
            LabeledPickerRow(
                title: "Text next to icon",
                subtitle: self.settings.menuBarDisplayMode.description)
            {
                Picker("Text next to icon", selection: self.$settings.menuBarDisplayMode) {
                    ForEach(MenuBarDisplayMode.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
            }

            // Meaningless with a single provider: the winner is always that provider.
            if self.settings.enabledProviders.count >= 2 {
                LabeledPickerRow(
                    title: "Menu bar shows",
                    subtitle: "Which provider drives the icon and its text.")
                {
                    Picker("Menu bar shows", selection: self.$settings.menuBarProviderSource) {
                        ForEach(MenuBarProviderSource.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Display

    @ViewBuilder private var displayTab: some View {
        PreferenceToggleRow(
            title: "Show reset time as clock",
            subtitle: "Display reset times as absolute clock values instead of countdowns.",
            isOn: self.$settings.resetTimesShowAbsolute)

        PreferenceToggleRow(
            title: "Show usage as used",
            subtitle: "Progress bars fill as you consume quota (instead of showing remaining).",
            isOn: self.$settings.usageBarsShowUsed)

        PreferenceToggleRow(
            title: "5-day work week (Mon-Fri)",
            subtitle: "Pace weekly quotas across Monday to Friday and treat weekends as zero usage.",
            isOn: self.$settings.weeklyWorkWeekPacingEnabled)

        PreferenceToggleRow(
            title: "Show model weekly limits",
            subtitle: "Adds a row for model-specific weekly limits, such as Fable.",
            isOn: self.$settings.showModelWeeklyLimits)
    }

    // MARK: - Cost

    @ViewBuilder private var costTab: some View {
        PreferenceToggleRow(
            title: "Track local token cost",
            subtitle: "Estimates spend per provider from your local CLI session logs "
                + "(Claude Code's ~/.claude and Codex's ~/.codex) and shows it in the menu. "
                + "Read-only, on demand, never in the background.",
            isManaged: self.settings.managed.forcesOff(.costUsage),
            isOn: self.$settings.costUsageEnabled)

        if self.settings.costUsageEnabled {
            Stepper(value: self.$settings.costUsageHistoryDays, in: 1...365, step: 1) {
                Text("History window: \(self.settings.costUsageHistoryDays) days")
                    .font(.footnote)
            }

            PreferenceToggleRow(
                title: "Include Claude Desktop sessions",
                subtitle: "Also scans Claude Desktop's local agent transcripts under "
                    + "~/Library/Application Support/Claude, reading the same token counts. "
                    + "Off by default; while off those folders are never touched.",
                isManaged: self.settings.managed.forcesOff(.claudeDesktopSessions),
                isOn: self.$settings.claudeDesktopSessionsEnabled)

            if !self.settings.pricingFetchEnabled {
                PreferenceToggleRow(
                    title: "Fetch model prices",
                    subtitle: "Gets prices for new models from models.dev. While off, SturtBar uses "
                        + "its built-in prices and any it fetched before.",
                    isManaged: true,
                    isOn: .constant(false))
            }
        }
    }

    // MARK: - Notifications

    @ViewBuilder private var notificationsTab: some View {
        PreferenceToggleRow(
            title: "Session quota notifications",
            subtitle: "Notify when the session quota runs out and when it resets.",
            isOn: self.$settings.sessionQuotaNotificationsEnabled)

        PreferenceToggleRow(
            title: "Quota warning notifications",
            subtitle: "Warn before a quota runs out, at the thresholds below.",
            isOn: self.$settings.quotaWarningNotificationsEnabled)

        if self.settings.quotaWarningNotificationsEnabled {
            QuotaWarningSettingsView(settings: self.settings)
        }
    }

    // MARK: - Updates

    @ViewBuilder private var updatesTab: some View {
        PreferenceToggleRow(
            title: "Check for updates daily",
            subtitle: "Asks GitHub once a day whether a newer release exists (api.github.com). "
                + "Sends no identifiers; nothing downloads or installs without your say-so.",
            isManaged: self.settings.managed.forcesOff(.updateChecks),
            isOn: Binding(
                get: { self.settings.updateChecksEnabled ?? false },
                set: { self.settings.updateChecksEnabled = $0 }))

        if let updateStore = self.updateStore, !updateStore.isManagedOff {
            UpdateCheckNowRow(updateStore: updateStore)
        }
    }
}

/// "Check now" plus a quiet status line; a manual check is explicit consent, so it works even
/// while the daily toggle is off (and persists nothing in that case).
private struct UpdateCheckNowRow: View {
    var updateStore: UpdateStore

    var body: some View {
        HStack(spacing: 10) {
            Button("Check now") {
                Task { await self.updateStore.performCheck(userInitiated: true) }
            }
            .controlSize(.small)
            .disabled(self.updateStore.phase != .idle)

            Text(self.statusLine)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var statusLine: String {
        if self.updateStore.phase != .idle {
            return "Checking…"
        }
        if let release = self.updateStore.availableRelease {
            return "Update \(release.version) available; install it from the menu bar menu."
        }
        if let checked = self.updateStore.lastCheckedAt {
            return "Last checked \(checked.formatted(.relative(presentation: .named)))."
        }
        return "Not checked yet."
    }
}

// MARK: - Section / row components (legacy PreferencesComponents port)

struct SettingsSection<Content: View>: View {
    let title: String?
    private let content: () -> Content

    init(title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = self.title, !title.isEmpty {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
            }
            VStack(alignment: .leading, spacing: 12) {
                self.content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct PreferenceToggleRow: View {
    let title: String
    let subtitle: String?
    /// Optional provider glyph between the checkbox and the title (renders nothing while the
    /// icon asset is absent).
    var iconProvider: UsageProviderKind?
    /// Forced off by a configuration profile: the row is locked and says so.
    var isManaged = false
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: self.$isOn) {
                HStack(spacing: 6) {
                    if let iconProvider = self.iconProvider {
                        ProviderIconView(provider: iconProvider)
                    }
                    Text(self.title)
                        .font(.body)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(self.isManaged)

            if let subtitle = self.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if self.isManaged {
                Label("Managed by your organisation", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Title+subtitle on the left, a menu-style picker on the right (legacy GeneralPane row shape).
struct LabeledPickerRow<PickerContent: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let picker: () -> PickerContent

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(self.title)
                    .font(.body)
                if let subtitle = self.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            self.picker()
                .labelsHidden()
                .pickerStyle(.menu)
                // Trailing alignment: the frame caps the picker's width, and without it a
                // narrow picker would float centred inside the 180pt box — ragged right edges
                // across rows ("5 min" / "Hidden" vs "Auto (most used)").
                .frame(maxWidth: 180, alignment: .trailing)
        }
    }
}

// MARK: - Quota warning block (legacy GlobalQuotaWarningSettingsView, trimmed)

struct QuotaWarningSettingsView: View {
    @Bindable var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Toggle(isOn: Binding(
                    get: { self.settings.quotaWarningWindowEnabled(.session) },
                    set: { self.settings.setQuotaWarningWindowEnabled(.session, enabled: $0) }))
                {
                    Text("Session").font(.footnote)
                }
                .toggleStyle(.checkbox)

                Toggle(isOn: Binding(
                    get: { self.settings.quotaWarningWindowEnabled(.weekly) },
                    set: { self.settings.setQuotaWarningWindowEnabled(.weekly, enabled: $0) }))
                {
                    Text("Weekly").font(.footnote)
                }
                .toggleStyle(.checkbox)
            }

            self.thresholdField(.session, title: "Session warns at")
            self.thresholdField(.weekly, title: "Weekly warns at")

            Toggle(isOn: self.$settings.quotaWarningSoundEnabled) {
                Text("Play sound").font(.footnote)
            }
            .toggleStyle(.checkbox)
        }
        .padding(.leading, 20)
    }

    private func thresholdField(_ window: QuotaWindow, title: String) -> some View {
        QuotaWarningThresholdField(
            title: title,
            thresholds: { self.settings.quotaWarningThresholds(window) },
            setThresholds: { self.settings.setQuotaWarningThresholds(window, thresholds: $0) })
            .disabled(!self.settings.quotaWarningWindowEnabled(window))
            .opacity(self.settings.quotaWarningWindowEnabled(window) ? 1 : 0.55)
    }
}

/// Upper/lower remaining-% pair editor (legacy QuotaWarningThresholdField, trimmed: no
/// localization, fixed two slots, Apply commits).
struct QuotaWarningThresholdField: View {
    let title: String
    let thresholds: () -> [Int]
    let setThresholds: ([Int]) -> Void

    @State private var upperText = ""
    @State private var lowerText = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(self.title)
                .font(.footnote.weight(.semibold))
                .frame(width: 110, alignment: .leading)

            Text("upper %")
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField("50", text: self.$upperText)
                .textFieldStyle(.roundedBorder)
                .font(.footnote)
                .frame(width: 56)
                .onChange(of: self.upperText) { _, value in
                    self.upperText = Self.filteredIntegerText(value)
                }
                .onSubmit { self.commit() }

            Text("lower %")
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField("20", text: self.$lowerText)
                .textFieldStyle(.roundedBorder)
                .font(.footnote)
                .frame(width: 56)
                .onChange(of: self.lowerText) { _, value in
                    self.lowerText = Self.filteredIntegerText(value)
                }
                .onSubmit { self.commit() }

            Button("Apply") { self.commit() }
                .controlSize(.small)
        }
        .onAppear { self.updateText(from: self.thresholds()) }
        .onChange(of: self.thresholds()) { _, value in
            self.updateText(from: value)
        }
    }

    private func commit() {
        let sanitized = QuotaWarningThresholds.resolved(
            upper: Self.integer(from: self.upperText),
            lower: Self.integer(from: self.lowerText))
        self.updateText(from: sanitized)
        self.setThresholds(sanitized)
    }

    private func updateText(from thresholds: [Int]) {
        let sanitized = QuotaWarningThresholds.sanitized(thresholds)
        self.upperText = sanitized.first.map(String.init) ?? ""
        self.lowerText = sanitized.dropFirst().first.map(String.init) ?? ""
    }

    private static func integer(from text: String) -> Int? {
        guard !text.isEmpty else { return nil }
        return Int(text)
    }

    private static func filteredIntegerText(_ text: String) -> String {
        String(text.filter(\.isNumber).prefix(2))
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Settings") {
    SettingsView(settings: SettingsStore(userDefaults: UserDefaults(suiteName: "settings-preview")!))
}
#endif

# SturtBar on managed Macs

How to install SturtBar on a fleet, lock its settings with a configuration profile, check the result and remove it. Everyone runs the same build: without a profile, nothing on this page changes the app.

## How a locked setting behaves

- SturtBar locks a setting only while macOS reports the value as forced by a configuration profile. A plain `defaults write` never locks anything.
- A profile can only turn things off. Forcing `true` sets no limit and turns nothing on, so Codex, update checks and Claude Desktop sessions stay off until the person chooses them.
- A forced value of the wrong type counts as off. That includes a number: use `<false/>`, not `<integer>0</integer>`.
- A feature that is forced off behaves as if the person had turned it off, and it stays off. SturtBar stops its reads and requests, and deletes what it stored for it, at the next launch if it is not running. The table says what goes; prices it already fetched stay. A price request, a manual update check or an update install already under way when the policy arrives is not cancelled and may finish.
- The person's own choice is kept. It comes back when the profile goes.
- SturtBar reads the policy at launch, at each refresh, when Settings opens, and before each update check or install, so a change needs no relaunch. In between, a running app keeps the last policy it read. If the refresh interval is set to manual, that is until the menu next opens or the Mac wakes. If a change does not show, quit and reopen SturtBar.

## Keys

The preference domain is `com.michaelpalmes.sturtbar`. The same list is in [a JSON schema](mdm/com.michaelpalmes.sturtbar.schema.json) for MDMs that build a form from one.

| Key | Type | When forced |
| --- | --- | --- |
| `sturtbar.updateChecksEnabled` | boolean | `false` turns off the daily check, Check for Updates and installing from the app, so SturtBar never contacts GitHub. It also skips the first-launch question about update checks, and deletes any update already offered or downloaded. An install already under way when the policy arrives is not stopped |
| `sturtbar.claudeProviderEnabled` | boolean | `false` turns Claude off: no reads of Claude Code's sign-in, account IDs or session logs, and no requests to `api.anthropic.com`. Saved Claude usage, spend and scan results are deleted, and so is SturtBar's own keychain copy of the sign-in |
| `sturtbar.codexProviderEnabled` | boolean | `false` turns Codex off: no reads under `~/.codex` and no requests to `chatgpt.com`. Saved Codex usage, spend and scan results are deleted |
| `sturtbar.costUsageEnabled` | boolean | `false` turns off "Track local token cost" for both providers: no session logs are read and `models.dev` is not contacted. Saved spend and scan results, which include project folder paths, are deleted |
| `sturtbar.claudeDesktopSessionsEnabled` | boolean | `false` keeps "Include Claude Desktop sessions" off, so nothing under `~/Library/Application Support/Claude` is read. A scan already running is stopped and started again without it. At launch, spend already counted from it goes at the next scan, which runs when the menu opens |
| `sturtbar.pricingFetchEnabled` | boolean | `false` stops requests to `models.dev`. Cost tracking carries on with SturtBar's built-in prices and any it fetched before, so a model newer than both shows "no price". Only a profile can set this key |
| `claudeOAuthKeychainReadStrategy` | string | Which reader SturtBar uses for Claude Code's keychain item: `securityFramework` or `securityCLIExperimental`. Any other value, or a value that is not a string, means `securityFramework`. See [Keychain reader](#keychain-reader) |

## What people see

- A locked row in Settings is greyed out, with a lock and "Managed by your organisation" under it.
- "Fetch model prices" appears in Settings > Cost only while the price fetch is forced off.
- With updates forced off, the menu item reads "Updates Managed by Your Organisation" and cannot be clicked.
- The Keychain reader has no row in Settings.

## Sample profile

[sturtbar-sample.mobileconfig](mdm/sturtbar-sample.mobileconfig) turns off updates, Codex, Claude Desktop sessions and the price fetch. It leaves Claude and local cost tracking to the person. Before you use it, replace both `PayloadUUID` values (run `uuidgen` twice) and the `com.example` identifiers.

If your MDM takes custom settings for a preference domain, use `com.michaelpalmes.sturtbar` and only these keys:

```xml
<dict>
	<key>sturtbar.updateChecksEnabled</key>
	<false/>
	<key>sturtbar.codexProviderEnabled</key>
	<false/>
	<key>sturtbar.claudeDesktopSessionsEnabled</key>
	<false/>
	<key>sturtbar.pricingFetchEnabled</key>
	<false/>
</dict>
```

## Keychain reader

Claude Code may keep its sign-in in the login keychain, in an item named `Claude Code-credentials`. SturtBar reads the sign-in from that item only when `~/.claude/.credentials.json` does not give it a current one. It also checks the item's dates to notice a new sign-in. There are two readers:

- `securityCLIExperimental` is the default. SturtBar runs macOS's own `/usr/bin/security` command to read the item. Security tools that watch for that command will see it.
- `securityFramework` reads the item inside SturtBar through Apple's Security framework. SturtBar never runs the `security` command.

To switch your Macs to the Security framework, add this to the forced keys:

```xml
<key>claudeOAuthKeychainReadStrategy</key>
<string>securityFramework</string>
```

Expect one more step for people whose sign-in is in the keychain. macOS decides whether SturtBar itself may read the item, so each person turns on Settings > Providers > "Ask for Keychain access when needed", then approves SturtBar in the macOS dialog. If Claude Code recreates the item, macOS can ask again. Until it is approved, SturtBar shows a reconnect message instead of usage.

## Installing

Each [release](https://github.com/michael-palmes/SturtBar/releases) has a `.dmg` for people and a `.zip` with a `.sha256` for scripts. There is no installer package. SturtBar needs macOS 26 or later on Apple Silicon.

1. Download `SturtBar-<version>.zip` and `SturtBar-<version>.zip.sha256` into the same folder.
2. In that folder, run `shasum -a 256 -c SturtBar-<version>.zip.sha256`. It prints `OK`.
3. Unpack it with `ditto -x -k SturtBar-<version>.zip <folder>`.
4. Run `codesign --verify --deep --strict <folder>/SturtBar.app`. It prints nothing when the signature is intact.
5. Run `spctl -a -t exec -vv <folder>/SturtBar.app`. It prints `accepted` and `source=Notarized Developer ID`.
6. Copy `SturtBar.app` to `/Applications`.

Install the profile before the app, so the policy is there at first launch.

## Holding a version

1. Force `sturtbar.updateChecksEnabled` to `false`.
2. Test a release, then deploy that release.
3. To move to a new one, quit SturtBar, replace `/Applications/SturtBar.app` and open it again. Settings live outside the app, so they stay.

With updates forced off, SturtBar cannot tell anyone about a new release, security fixes included. Watch the [releases page](https://github.com/michael-palmes/SturtBar/releases) yourself.

## Checking a policy

1. Read what macOS has in force. This prints the forced keys, with `0` for off:

   ```sh
   defaults read "/Library/Managed Preferences/com.michaelpalmes.sturtbar"
   ```

   For a profile installed for one user, the file is in `/Library/Managed Preferences/<user>/`. Do not check with `defaults read com.michaelpalmes.sturtbar`: it can leave forced values out.

2. Open SturtBar's Settings. Each forced row has the lock.
3. Read SturtBar's log. It writes one line at launch while a policy is in force, and one each time the policy changes:

   ```sh
   log show --last 1d --predicate 'subsystem == "com.michaelpalmes.sturtbar" AND category == "settings"'
   ```

   ```
   Managed settings in force policy=sturtbar.codexProviderEnabled=off sturtbar.updateChecksEnabled=off
   ```

   Only keys that change something are listed, so a key forced to `true` is not. When SturtBar installs an update, category `updater` has a line starting "Update installed". macOS decides how long it keeps these lines.

To try a profile by hand on one Mac, double-click the file, then install it in System Settings > General > Device Management. Select it there and click Remove to take it off. The `profiles` command cannot install profiles.

## Login item and notifications

macOS manages both of these, so SturtBar has no keys for them. We have not tested either payload with SturtBar.

- **Open at login:** SturtBar adds itself as a login item when the person turns on "Launch at login". Apple's [managed login items payload](https://developer.apple.com/documentation/devicemanagement/servicemanagementmanagedloginitems) (`com.apple.servicemanagement`) can hold that on, with `RuleType` set to `BundleIdentifier` and `RuleValue` set to `com.michaelpalmes.sturtbar`. It needs an MDM: it cannot be installed by hand. Apple does not say it starts an app that never added itself.
- **Notifications:** Apple's [notifications payload](https://developer.apple.com/documentation/devicemanagement/notifications) (`com.apple.notificationsettings`) allows or blocks them for the bundle identifier `com.michaelpalmes.sturtbar`.

## Removing SturtBar

1. Turn off "Launch at login" in Settings, or remove SturtBar in System Settings > General > Login Items.
2. Quit SturtBar and delete `/Applications/SturtBar.app`.
3. In each person's account, delete:
   - `~/Library/Application Support/SturtBar` (last usage, and any staged update)
   - `~/Library/Caches/SturtBar` (spend scan results and prices)
   - `~/Library/Caches/com.michaelpalmes.sturtbar` (1.4.3 and earlier saved a web cache here; later versions delete it and leave the folder)
   - `~/Library/HTTPStorages/com.michaelpalmes.sturtbar` and `com.michaelpalmes.sturtbar.binarycookies` beside it, if they are there (macOS's own connection records, and cookies from 1.4.3 and earlier)
   - `~/Library/Preferences/com.michaelpalmes.sturtbar.plist` (settings)
   - `~/.sturtbar` (the sign-in helper script)
4. As that person, delete the keychain items SturtBar made. This removes one at a time, so repeat it until it says the item could not be found:

   ```sh
   security delete-generic-password -s com.michaelpalmes.sturtbar.cache
   ```

5. Remove the profile.

None of this touches Claude Code's or Codex's own files, or their keychain items.

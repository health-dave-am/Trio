# Critical Alerts patches

> **Never put diff text in this file, or in any other non-patch file in
> this folder.** CI hands every file in `patches/` to `git apply`, which
> finds and applies a unified diff even inside a Markdown code fence. Prose,
> commands, tables and Swift snippets are safe; a pasted hunk is not.
> `scripts/sync-dev.sh` fails if it finds one.

## Goal

Apple has granted this organization the Critical Alerts entitlement. These
patches make Trio's critical alarms use it, so iOS itself sounds them
through Silent mode and Focus, even when Trio is not running.

Upstream Trio (`nightscout/Trio`) cannot ship this, because most builders
do not have the entitlement. The change therefore lives here as patch files
and is never committed to the source tree.

## How the patches are used

- `dev` on the fork stays identical to `upstream/dev`.
- The work branch is `dev` plus commits that only add files: this folder's
  contents and `scripts/sync-dev.sh`.
- `.github/workflows/build_trio.yml` runs, before building:
  `git apply ./patches/* --allow-empty -v --whitespace=fix`
- Files are applied one after another in glob order, so a later patch sees
  the earlier ones. Any failure fails the build.
- The two patches touch no file in common. Keep it that way; it lets either
  one be regenerated or dropped without touching the other.

## Prerequisites outside this repository

These are not something a patch can do, and the build fails at code signing
without them:

- The Critical Alerts capability is enabled on the main app's App ID in the
  Apple Developer portal.
- The provisioning profile that fastlane match uses for that App ID was
  regenerated after the capability was enabled.

`fastlane/Fastfile` is deliberately left alone; its `identifiers` lane does
not manage this capability.

## What each patch does

### `01-critical-alerts-entitlement.patch`

| File | Change |
|------|--------|
| `Trio/Resources/Trio.entitlements` | Adds `com.apple.developer.usernotifications.critical-alerts`. |
| `Trio/Sources/Services/UserNotifications/UserNotificationsManager.swift` | Adds `.criticalAlert` to the onboarding authorization request. |
| `Trio/Sources/Application/TrioApp.swift` | Adds `requestCriticalAlertAuthorizationIfNeeded()`, called from `requestAlarmAuthorizationIfNeeded()`. |

The launch-time request exists because upstream only asks for notification
permission during onboarding, and only while the status is undetermined.
Without it, anyone who onboarded before this patch would never be asked.
It does nothing unless notifications are already authorized and Critical
Alerts are not yet enabled. iOS shows the prompt once.

### `02-critical-alerts-sole-channel.patch`

| File | Change |
|------|--------|
| `Trio/Sources/Services/Alerts/TrioAlertManager.swift` | Makes the notification's critical sound the only audible channel when Critical Alerts are authorized. |
| `TrioTests/CriticalAlertChannelTests.swift` | New. Tests the decision function. |

Why it is needed: upstream assumes the entitlement is absent. It already
posts critical alarms as critical notifications, which iOS downgrades
without the entitlement, and then always sounds a second channel:

- AlarmKit, on iOS 26 and later when the user authorized it. In that case
  upstream posts the notification with no sound.
- Otherwise the in-app `CriticalAlertAudioPlayer`, which loops and raises
  the system volume.

With patch 01 alone, the result is either no audible use of the entitlement
(AlarmKit path) or two alarms at once (in-app player path).

What the patch adds to `BaseTrioAlertManager`:

- `criticalAlertsAuthorized`: a cached copy of iOS's Critical Alerts
  setting. It is true only when notifications are authorized and the
  Critical Alerts setting is enabled. It starts false and is refreshed at
  init, on foreground, and after every issued alert.
- `needsFallbackAudio(for:muted:criticalAlertsAuthorized:)`: a pure static
  function. `issueAlert` uses it in place of upstream's inline condition
  for silencing the notification in favour of AlarmKit.
- `soundedByNotification`: the set of alerts that were issued while
  Critical Alerts were authorized. `playCriticalAudioFallbackIfNeeded`
  returns early for those. A refresh that finds the authorization gone
  empties the set, so alerts already armed get their fallback back.

Both pieces of state are read and written only on the manager's existing
serial `queue`.

The set matters. A delayed alert's notification is armed long before its
fallback would fire. If the two decisions were made separately from the
live flag, an alert armed as "silent notification, AlarmKit will sound it"
could later have its fallback skipped because the user granted Critical
Alerts in between, and nothing would sound. Recording the decision once, at
issue time, makes that combination impossible. An alert the set has never
seen gets the fallback. Every change to the set after issue time removes
entries, which can only add sound.

If the user denies Critical Alerts, nothing changes from upstream.

## Decisions and accepted tradeoffs

| Decision | Reason and cost |
|----------|-----------------|
| The critical notification is the only channel when authorized. | It fires with Trio killed and needs no volume workaround. The cost: the sound plays once, 30 seconds at most, and does not loop until acknowledged the way AlarmKit and the in-app player do. |
| The authorization is cached, not read live per alert. | A live read would make `issueAlert` asynchronous, a much larger change to a file upstream edits often. See the first known gap. |
| Upstream's AlarmKit prompts are untouched. | Users see both the Critical Alerts and the AlarmKit prompt. AlarmKit then only matters if Critical Alerts are denied, where it remains the fallback. |
| No explicit notification volume. | Upstream passes none, so iOS chooses, and the in-app player's volume boost no longer runs. Treat loudness on a real device as a gate before relying on a build; add a third patch if it is too quiet. |
| The Device Alarms help text is unchanged. | It mentions the entitlement and says the picked sound is ignored. Editing it means patching the string catalog and every translation. |
| iPhone target only. | The watch extension already has a "critical alerts" setting, but its target needs its own entitlement key and the capability on its own App ID. If added, make it a separate patch. |
| Patches are kept as small as possible. | Every changed line is a chance for the patch to stop applying after an upstream sync. Prefer adding lines over rewriting upstream's. |

## Known gaps

The first two can lose sound. The rest fail toward more sound.

1. **Revoking Critical Alerts.** If the user turns Critical Alerts off in
   iOS Settings, an alert that sounds before Trio next refreshes the cached
   setting arrives as an ordinary notification with no fallback. The
   refresh runs on foreground and after each issued alert, so the first
   alert issued after the change is the one at risk; its refresh corrects
   every later one and restores the fallback for delayed alerts still
   waiting to fire. Closing this fully means re-running the fallback for
   the just-issued alert when its refresh comes back unauthorized; that was
   left out to keep the patch small.
2. **A notification that fails to post.** When authorized, the
   notification is the only channel. If iOS rejects the request, the error
   is logged by `TrioUserNotificationAlertScheduler` and nothing sounds,
   where upstream would still have run a fallback.
3. **Just after launch.** Until the first refresh returns, alerts are
   treated as unauthorized and get upstream's fallbacks, which can double
   up with the critical notification sound.
4. **Cold-start replay.** A delayed critical alert re-presented after a
   relaunch is unknown to `soundedByNotification`, so its fallback sounds
   in addition to the notification that the previous process armed.
5. **Untested state.** The cached flag and the set live on the manager,
   which needs the dependency graph to construct, so only the pure
   decision function has unit tests.

## Syncing with upstream

Run `scripts/sync-dev.sh` from the work branch. It:

1. Stops if the tree is dirty, the current branch is `dev`, or the branch
   modifies or deletes any upstream file. Only a branch that adds files is
   safe to rebase and force-push unattended.
2. Fetches `upstream/dev` and fast-forwards local `dev` to it, inside
   whichever worktree has `dev` checked out. It stops if `dev` has diverged.
   Submodules in that other worktree are left alone.
3. Pushes `dev` to the fork.
4. Rebases the work branch onto `dev` and updates already-initialized
   submodules.
5. Checks that no non-patch file here contains diff text, then applies the
   patches to a throwaway index in the same order CI does.
6. Force-pushes the work branch only when given `--push`.

Builds of the work branch are started by hand from GitHub Actions. The
scheduled build only runs on the fork's default branch, which carries no
patches.

## Repairing a patch

When step 5 fails, upstream changed code a patch touches.

1. Read the intent above, then the failing patch. Do not just force the old
   hunks in; check whether upstream changed the behaviour they rely on. The
   parts most likely to move are `issueAlert` and
   `playCriticalAudioFallbackIfNeeded` in `TrioAlertManager.swift`.
2. Apply what still fits and resolve the rest by hand:
   `git apply --3way --whitespace=fix patches/<name>.patch`
3. Build and run the alert tests. The CI commands are in
   `.github/workflows/unit_tests.yml`; `CriticalAlertChannelTests` is the
   suite this folder adds. A local build needs the submodules:
   `git submodule update --init --recursive`
4. Regenerate the patch from only the files it owns. A local build runs
   SwiftFormat over the whole tree and can reformat unrelated files, which
   must not end up in a patch. Always name the paths: a bare `git diff`
   redirected into a tracked patch file also captures that file being
   emptied by the redirect.
   - For 01:
     `git diff HEAD -- Trio/Resources/Trio.entitlements Trio/Sources/Services/UserNotifications/UserNotificationsManager.swift Trio/Sources/Application/TrioApp.swift > patches/01-critical-alerts-entitlement.patch`
   - For 02, first make the new test file visible to `git diff`:
     `git add -N TrioTests/CriticalAlertChannelTests.swift`
     then:
     `git diff HEAD -- Trio/Sources/Services/Alerts/TrioAlertManager.swift TrioTests/CriticalAlertChannelTests.swift > patches/02-critical-alerts-sole-channel.patch`
5. Put the source tree back, leaving only the patch files changed:
   `git restore --staged --worktree -- Trio TrioTests`
6. Confirm `git status` lists nothing outside `patches/`, re-run
   `scripts/sync-dev.sh`, and commit the patch files.

If patch 02 cannot be repaired quickly, deleting it still gives a working
build: Critical Alerts are requested and delivered, and upstream's
fallbacks sound as well. That is louder than intended, never quieter.
Patch 02 without patch 01 is harmless but does nothing.

## Verification

Done when the patches were written, against upstream `dev` at `b476ea1e3`:

- Both patches applied with the exact CI command on a clean tree.
- `xcodebuild build-for-testing` for the `Trio Tests` scheme succeeded.
- `CriticalAlertChannelTests` and the existing alert suites passed on an
  iOS simulator.

Only a signed build on a real device can show the rest:

- A fresh install is asked for Critical Alerts during onboarding.
- An existing install is asked once at launch.
- "Critical Alerts" appears for Trio in iOS Settings, under Notifications.
- A critical alarm sounds with the ringer muted and a Focus active.
- That alarm sounds once, not doubled, and no AlarmKit alarm appears.
- With Critical Alerts turned off in iOS Settings, upstream's AlarmKit or
  in-app alarm sounds instead.
- Whether the alarm is loud enough at a low ringer volume.
- Whether the sound picked in Device Alarms is the one that plays.

# App identity from one config file

**Status:** shipped <!-- draft | approved | in progress | shipped -->
**Spec file:** `docs/specs/app-identity.md`  ·  **Tests:** `CaPowHr Watch AppTests/AppIdentityTests.swift`

## Problem / goal
The signing team, bundle-ID prefix and App Group were typed into the project
file (team and bundle ID per target configuration), both entitlements files
and two Swift files. Building under another developer team meant editing all
of them, and those edits ended up in any PR that touched the project. Now they
come from `Config/Identity.xcconfig`, with this app's identity as the defaults.
Nothing changes for the shipped app: same team, bundle IDs and App Group.

## Acceptance criteria
**Reading the App Group** (`AppIdentity`, unit tests)
1. AC1: `AppIdentity.appGroup(in:)` returns the string stored under the
   Info.plist key `CaPowHrAppGroup` (`AppIdentity.appGroupInfoKey`).
2. AC2: It returns `nil` when the dictionary is `nil`, the key is missing, or
   the value is empty, not a string, or an unexpanded build setting
   (contains `$(`).

**The built watch app** (unit tests; they run inside the watch app)
3. AC3: The watch app's Info.plist has a resolved `CaPowHrAppGroup` starting
   with `group.`, and `AppSettings.appGroupIdentifier` equals it.
4. AC4: The watch app's bundle ID is `<prefix>.CaPowHr.watchkitapp` and its
   App Group is `group.<prefix>.CaPowHr`, with the same non-empty `<prefix>`.

**Build settings** (`xcodebuild -showBuildSettings` and the processed entitlements)
5. AC5: With no other identity file, every target resolves to today's
   identity: team `UX8Q7W992R`, bundle IDs `com.MulcahyHeavyIndustries.CaPowHr`,
   `.CaPowHr.watchkitapp`, `.CaPowHr.watchkitapp.complications`,
   `com.MulcahyHeavyIndustries.CaPowHr-Watch-AppTests`, `-Watch-AppUITests`;
   App Group `group.com.MulcahyHeavyIndustries.CaPowHr` in the processed
   entitlements of the watch app and the complication.
6. AC6: A `Config/Identity.local.xcconfig` with `DEVELOPMENT_TEAM` and
   `CAPOWHR_BUNDLE_PREFIX` overrides the team, every bundle ID and the App
   Group, and `git status` doesn't list it (gitignored).
7. AC7: No team, bundle prefix or App Group value appears in Swift, plists,
   entitlements or the project file outside `Config/Identity.xcconfig`.

## Out of scope
- Strava client ID/secret, the `capowhr://` callback and the Keychain service
  name (not tied to the team or bundle IDs).
- Version and build numbers, display names, the Xcode Cloud workflow.

## Design
- **`Config/Identity.xcconfig`** (tracked): `DEVELOPMENT_TEAM = UX8Q7W992R`,
  `CAPOWHR_BUNDLE_PREFIX = com.MulcahyHeavyIndustries`,
  `CAPOWHR_APP_GROUP = group.$(CAPOWHR_BUNDLE_PREFIX).CaPowHr`, then
  `#include?` of `Identity.fork.xcconfig` (a fork's committed values; absent
  here) and `Identity.local.xcconfig` (one machine; already gitignored by
  `*.local.xcconfig`). Later files win. The App Group always follows the
  prefix (AC4).
- **Project:** the project-level Debug and Release configurations are based on
  `Config/Identity.xcconfig` (the watch and container targets keep
  `Secrets.xcconfig` as their own base). Target-level `DEVELOPMENT_TEAM` is
  removed; `PRODUCT_BUNDLE_IDENTIFIER` is `$(CAPOWHR_BUNDLE_PREFIX)` plus
  today's suffix for all five targets.
- **Entitlements:** the watch app and the complication list
  `$(CAPOWHR_APP_GROUP)`.
- **Info.plist:** the watch app and the complication gain `CaPowHrAppGroup` =
  `$(CAPOWHR_APP_GROUP)`.
- **Swift:** new pure `CaPowHr Watch App/AppIdentity.swift` (AC1, AC2).
  `AppSettings.appGroupIdentifier` becomes
  `AppIdentity.appGroup(in: Bundle.main.infoDictionary)` (`String?`);
  `sharedDefaults` is `nil` when it is, so a misconfigured build loses only
  the complication's mirror of `lastWorkoutType`, never a setting. The
  complication reads `CaPowHrAppGroup` from its own Info.plist (it doesn't
  compile watch-app files); missing → today's fallback, "Start Ride".
- **Data / model changes:** none. The identity values are unchanged, so the
  App Group container, `UserDefaults`, Keychain items and Health permissions
  on users' devices stay as they are.
- **Edge cases:** Xcode's Signing tab or App Groups capability editor can
  write literal values back over the variables (CLAUDE.md lesson; AC7).
- **Risk paths touched:** `Config/*.xcconfig`, `**/*.entitlements`,
  `**/Info.plist`, `CaPowHr.xcodeproj/` (build settings), `AppSettings.swift`
  (App Group), `CaPowHrComplications/`.
- **Rejected:** hard-coding the App Group with `#if` (still an identity in
  Swift).

## Plan
- [x] 1. Failing tests for AC1–AC4 in `CaPowHr Watch AppTests/AppIdentityTests.swift`; locked
- [x] 2. `AppIdentity`, `AppSettings`, complication read, both Info.plists, both entitlements, `Config/Identity.xcconfig`
- [x] 3. Project wiring in Xcode; `VERIFY_UI=1 scripts/verify.sh` green; AC5–AC7 checks
- [x] 4. Docs: `docs/ARCHITECTURE.md`, `docs/decisions.md`, `CLAUDE.md` lesson

## Deviations
none

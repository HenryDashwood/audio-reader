# iOS development

Use a released Xcode compatible with the stable simulator runtime pinned in
[`scripts/ios-dev.sh`](../scripts/ios-dev.sh), plus a released iOS 26 runtime for
compatibility checks. Run `make ios-doctor` to check the installed toolchain.
Install missing runtimes in Xcode Settings → Components; a beta does not satisfy
the stable default.

```bash
make ios-doctor       # verify Xcode and choose a compatible simulator
make ios-build        # compile on the pinned stable runtime
make ios-index        # refresh local SourceKit-LSP build settings
make ios-test         # run the full Swift test suite there
make ios-test TEST=VoiceControllerTests # run one suite while iterating
make ios-test-compatibility # check the oldest installed released iOS 26 runtime
make ios-test-latest  # optional preview check on the newest installed runtime
make ios-phone        # Release build, install over Wi-Fi, and launch against staging
make ios-phone-production # same Release install, pointed at production
make ios-phone-debug  # same Release install, pointed at this Mac's local API
```

The commands choose an available iPhone automatically and keep DerivedData in
the ignored `build/` directory. Builds, tests, and index refreshes default to
the pinned released runtime. Advance that pin deliberately after public releases;
installing a newer beta does not change the default. If the required runtime is missing, the command fails
with installation guidance instead of silently testing a different version.

CI and TestFlight build validation run the complete suite on released iOS 27
and iOS 26 runtimes through [the shared iOS workflow](../.github/workflows/ios-tests.yml).
That workflow owns the exact Xcode and runtime versions. Both checks must pass;
Magpie still supports iOS 26. Jobs run on the maintainer's Mac with the
`magpie-ios` runner label, so they wait while it is asleep or offline. Fork pull
requests require workflow approval because the runner executes their code.
The workflow selects Xcode through `DEVELOPER_DIR` and prepares simulators using
`scripts/prepare-ios-simulators.sh`.
`make ios-test-latest` is optional coverage for the newest installed runtime,
including betas. Set `IOS_SIMULATOR_ID` to explicitly override runtime selection
for any local command. Direct `xcodebuild` commands remain useful for one-off
destinations.

`TEST` also accepts a single test, for example
`make ios-test TEST='VoiceControllerTests/playsTheEpisodeTheBackendChose()'`,
or a full `HearfulTests/...` identifier. It works with `ios-test-compatibility` and `ios-test-latest` too.
Omit `TEST` for the complete suite before merging. Focused runs still compile
the test bundle and check your current sources; they only filter execution.

Index refreshes use `build/IndexDerivedData` so their clean build cannot clear
the normal build/test output. Override that location with
`IOS_INDEX_DERIVED_DATA_PATH`; `IOS_DERIVED_DATA_PATH` controls normal builds
and tests. The separate index directory uses additional disk space.

If debug-symbol generation reports missing `.pcm` files under
`SDKExplicitPrecompiledModules` or `SwiftExplicitPrecompiledModules`, clean the
affected build products and rebuild. Previously compiled objects can refer to
expired Clang module-cache entries; rebuilding those objects regenerates the
modules. Keep warning reporting enabled. For XcodeBuildMCP, use its `clean` tool
with the same DerivedData path before repeating the build or test.

Local tests use a single incremental build-and-test invocation and print its
elapsed time. Unformatted Xcode output is retained in `build/ios-logs/` and
printed on failure so the formatter cannot hide compiler crashes. CI and
TestFlight retain those logs and compiler crash reproducers for 14 days, as the
`ios-diagnostics-27` and `ios-diagnostics-26` artifacts. To reproduce CI's phased run, use
`IOS_TEST_PREBOOT=1 IOS_COMPILATION_CACHE=1 make ios-test`. This boots the selected
simulator while building for testing, waits for both to succeed, then tests
those freshly built products. The log reports build time, simulator boot
details, any remaining boot wait, test-and-launch time, and total elapsed time.
Keep the default local mode for a warm simulator to avoid a second Xcode
invocation.

The wrapper disables Xcode's verbose system diagnostic collection, which can
stall for ten minutes even after successful tests. Normal test results and raw
logs are still generated. Set `IOS_TEST_DIAGNOSTICS=on-failure` when investigating
a simulator problem that needs system diagnostics.

Day to day, open `ios/Hearful.xcodeproj` and press ⌘R. The app and test targets
use file-system synchronized groups, so files added under `ios/Hearful/` are
picked up automatically without editing the project file.

## Editor integration

Apple's Xcode tools and XcodeBuildMCP can be configured in the agent's user
settings. Apple's bridge requires Xcode to be running with the
Hearful project open and **Xcode > Settings > Intelligence > Model Context
Protocol > Xcode Tools** enabled for external agents.

For Swift completion and navigation in Zed or Cursor, install
`xcode-build-server` once with Homebrew, then refresh its machine-local compile
settings after project or build-setting changes:

```bash
brew install xcode-build-server
make ios-index
```

The generated `buildServer.json`, `.compile`, and raw indexing build log are
ignored. Restart the editor's Swift language server (or reload the editor) after
the first generation so SourceKit-LSP picks up the build server.

## Local server

Debug builds talk to `http://localhost:8000` by default, which the simulator
can reach but a physical device cannot. Start the local database and backend
with development authentication enabled:

```bash
make backend-dev
```

Then run the app from Xcode, Cursor, or Codex. A Debug build pointed at a loopback
server uses the matching local development account automatically, so Sign in
with Apple is not part of the simulator loop. The token is a non-secret marker:
the backend accepts it only when `AUDIOREADER_DEVELOPMENT_AUTH_TOKEN` is set in
the `development` environment, and refuses that setting in production. Release
builds compile out the client-side bypass and default to the deployed backend.

Override the server with the `HEARFUL_API_URL` environment variable when
needed. Set `HEARFUL_DEVELOPMENT_AUTH_TOKEN` as well if the local backend uses
a token other than the repository's development default.

## Deploying to a physical device

Use **Release**, not Debug. Xcode's Debug builds split the app into a stub
executable plus a `.debug.dylib`, and App Intents are read from the main
binary — so Siri shortcuts silently never register from a Debug build.
(`ENABLE_DEBUG_DYLIB = NO` is set for Debug for the same reason.)

```bash
make ios-phone
```

The command finds the one connected, paired physical iPhone, builds a signed Release app,
installs it over the existing copy, and opens it. The phone may connect by USB
or over the same Wi-Fi network. It launches against the staging Railway API,
replacing any server address remembered by an older development run. Staging has
a separate account and library, so sign in again if prompted. Use
`make ios-phone-production` to install and launch against production, or
`make ios-phone-staging` to select staging explicitly. Set
`IOS_DEVICE_API_URL=http://<mac-lan-ip>:8000` when local phone-to-Mac testing is
intentional. Unavailable paired phones are ignored. If more than one iPhone is connected, select one with
`IOS_DEVICE_ID=<udid> make ios-phone`. To verify device selection without
building or touching the phone, run `IOS_DEVICE_DRY_RUN=1 make ios-phone`.

For phone-to-Mac development, use the combined local-device shortcut:

```bash
make ios-phone-debug
```

`ios-phone-debug` starts PostgreSQL, repairs a stale database container with no
published port if necessary, runs migrations, and leaves a reloadable local
backend running in the background. It waits for that backend to be healthy,
then automatically uses the Mac's active LAN address on port 8000 and installs
a Release build so App Intents and Siri shortcuts register. This specific
local Release build uses the development account; ordinary Release and App
Store builds cannot. Override the address with `IOS_DEVICE_API_URL` if
necessary. Backend output is in `build/phone-debug/backend.log`; stop its
managed process with `make ios-phone-debug-stop`.

Gotchas that cost real time, in the order they bite:

- **Avoid `devicectl device uninstall`.** It revokes the developer trust *and*
  the Local Network permission, and clears `UserDefaults` (so the saved backend
  address is lost). Installing over the top keeps all three.
- **Reboot the phone if Siri shortcuts do not appear** in the Shortcuts app
  after several installs — the system shortcut index goes stale.
- **Local Network permission** must be granted with the app in the foreground;
  a background App Intent cannot show the prompt. Open the app and make one
  request first.
- **Check the Shortcuts app before debugging phrases.** If the app is not
  listed there, nothing is registered and phrase wording is irrelevant.

`HEARFUL_API_URL` is remembered in `UserDefaults` once set, so a debug launch
pointed at a laptop follows the app around afterwards — including when it is
opened from the home screen with no laptop in sight. When an override is in
force, Settings grows a **Server** section showing the address with a button
to forget it. On an ordinary install that section does not appear.

## Continuous integration

`.github/workflows/ci.yml` is the automatic quality gate for every pull request
and push to `main`. Jobs run when their inputs change. Linux jobs run the
backend gate, repository-script tests, App Store listing validation and Android
build/JVM/lint checks. The shared iOS workflow runs the full suite on both
supported runtime generations, as described above.

The iOS job restores Xcode's compilation cache, scoped to the macOS build,
runner architecture, and exact Xcode build. Source changes produce a new cache
snapshot with a fallback to the previous compatible snapshot; Xcode validates
compiler inputs on every build. Tests always run, including on cache hits.
Simulator boot overlaps compilation, and phase timings appear in the job
summary. The first run populates the cache; compare later runs, including
cache transfer time, to measure the benefit.

The Xcode Cloud **Test** workflow is manual-only so it does not duplicate these
checks. GitHub Actions also owns TestFlight releases.

## Voice-flow checks

To exercise the network and playback path without speaking (the simulator has
no useful microphone), launch with a canned transcript:

```bash
SIMCTL_CHILD_HEARFUL_FAKE_TRANSCRIPT="play the one about the aliens lady" xcrun simctl launch booted com.henrydashwood.hearful
```

The canned recogniser supplies the request once per voice sheet, then returns
silence for follow-up listening so it cannot repeat an action indefinitely.

That deterministic path bypasses every recogniser, so command-routing tests do
not depend on acoustic transcription. Unit tests separately cover Realtime
event parsing and the fallback boundary. A physical-device check is still
required when changing microphone capture or provider session settings.

See [Siri and Back Tap](voice/siri-shortcuts.md#conversations-and-triple-back-tap).

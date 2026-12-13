# Magpie for Android

A native Kotlin / Jetpack Compose client. As on iOS, the app opens to sign-in
until a session exists, then loads the account library. The built-in sample
library remains only for instrumentation tests (`MagpieTestApplication`), which
use it without a backend or network connection; a test can set `requireSignIn`
to exercise the sign-in gate. Open this `android/` directory in Android Studio.
The app is labelled **Magpie Preview** and debug installs use
`com.henrydashwood.magpie.dev`.

## Run locally

Use Android Studio **Quail 4 / 2026.1.4** or newer, Android SDK platform **37.0**,
and build tools **36.0.0**. The project uses Android Gradle plugin **9.4.0** and
the checksum-verified Gradle **9.7.1** wrapper. Quail 4 supports this plugin version;
see Google's [Studio compatibility table](https://developer.android.com/studio/releases#android_gradle_plugin_and_android_studio_compatibility).
Create a phone in Device Manager using an ARM64 Google Play image on Apple Silicon
(x86_64 on an Intel host). Android 12 / API 31 is the minimum supported version;
the initial local emulator uses Android 16 / API 36. Google Play images do not
necessarily contain downloaded offline voices.
Use an **API 36.1 or newer** image for the full instrumentation suite: assistant
integration tests need its AppFunctions metadata indexer, which API 36 lacks.

The built-in Kotlin compiler and Compose compiler plugin are both pinned to
**2.4.20**, matching the Kotlin 2.4 libraries used by Coil **3.6.2**. Keep those
compiler versions aligned when upgrading image-loading dependencies.

From the repository root:

```sh
make android-doctor  # launcher/daemon Java, Gradle, required SDK, virtual devices
make android-emulators # list AVDs
make android-emulator  # boot the only AVD, or set ANDROID_AVD=name
make android-build   # compile the debug APK
make android-check   # compile app and test APKs, all JVM tests, Android lint
make android-unit-test # JVM tests only; TEST='*ArticleChunksTest' selects a class
make android-test    # Compose UI and Media3 integration tests on one running emulator
make android-run     # build, install over the existing emulator app, launch
make android-layout  # inspect controls and accessibility labels as JSON
make android-screenshot # save emulator PNG under build/android-artifacts/
make android-logs     # save logs from the running Magpie process there
```

Select a particular emulator with `ANDROID_SERIAL=emulator-5554`. These scripts
refuse physical-device installs. They never uninstall the app or erase its data.

A USB-connected phone with USB debugging enabled has its own commands, which never
select an emulator:

```sh
make android-phone            # build debug, update the existing install, launch
make android-phone-staging    # the same, explicitly against staging (the debug default)
make android-phone-production # the same debug build against production
make android-phone-screenshot # save a phone PNG under build/android-artifacts/
make android-phone-logs       # save logs from Magpie on the phone there
```

They choose the only connected phone, or `ANDROID_SERIAL=serial` from `adb devices`.
Installs update in place, so the account and data survive. Sessions are bound to
their server, so switching backend signs the app out. Production sign-in needs a
production deployment that includes Android sign-in; see [sign-in](../docs/sign-in.md).

The wrapper launches using Android Studio's bundled Java on macOS, unless
`JAVA_HOME` is set. Gradle itself runs on **Java 21**, matching CI. The committed
daemon criteria and Foojay resolver download it automatically when needed.
Java 21 keeps Android's bundled test-runner libraries on a compatible LTS runtime;
Java 25 reports deprecated Unsafe access from the runner's Protobuf dependency.
Set `ANDROID_HOME` for a nonstandard SDK location. Gradle caches from these
commands live under ignored `build/android-gradle/`; Android Studio may use its
own standard cache. The committed wrapper checks its Gradle distribution checksum.

### Android CLI and SDK setup

Install Google's [official Android CLI](https://developer.android.com/tools/agents/android-cli)
using the installer linked from Google's
[Android CLI skill](https://github.com/android/skills/tree/main/devtools/android-cli).
On Apple Silicon, download and inspect the installer, then run it:

```sh
curl -fsSL https://dl.google.com/android/cli/latest/darwin_arm64/install.sh -o /tmp/install-android-cli.sh
less /tmp/install-android-cli.sh
bash /tmp/install-android-cli.sh
```

Google installs the launcher at `~/.local/bin/android`. The repository helper
finds it there even if a GUI-launched terminal has not refreshed its PATH.
Set `ANDROID_CLI` for a different executable. The CLI is needed for emulator
startup and layout inspection, but is not a dependency of the Gradle build/CI.
The September 2026 setup was verified with CLI `1.0.16261425`; use its `--help`
for current syntax. Google now recommends the CLI's SDK commands in place of
[`sdkmanager`](https://developer.android.com/tools/sdkmanager).

The helper supplies the same SDK location to Gradle, adb, and the CLI:

```sh
./scripts/android-dev.sh cli sdk list
./scripts/android-dev.sh cli sdk install platforms/android-37.0 build-tools/36.0.0 platform-tools emulator
./scripts/android-dev.sh cli emulator create --list-profiles
./scripts/android-dev.sh cli emulator create medium_phone
./scripts/android-dev.sh cli docs search 'Compose accessibility semantics'
```

Creating an AVD is a one-time step if none exists. Use Android Studio Device
Manager to choose an exact API/image: API 31 for minimum-version coverage, API 36
for the established preview emulator, and API 37 for current target behaviour.
Match the image ABI to the host. The CLI's template chooses its own API; inspect
the resulting AVD before claiming version coverage. Do not overwrite an existing
AVD to change its API. The CLI downloads tools/images as needed, so first setup
requires network access and additional disk space.

`ANDROID_HOME` takes precedence over legacy `ANDROID_SDK_ROOT`; without either,
the helper uses `~/Library/Android/sdk` on macOS or `~/Android/Sdk` on Linux.
Keep Android Studio's ignored `local.properties` SDK path aligned with that
location. The build also needs Rust (rustup, toolchain 1.97) and an Android NDK, for
the natural voice's phonemizer: Gradle builds `native/g2p` for arm64 with
`scripts/build-g2p.sh`, using `ANDROID_NDK_HOME` or the newest NDK under the SDK
(`./scripts/android-dev.sh cli sdk install ndk/29.0.14206865`). No CMake or separate
system-wide Kotlin/Gradle install is needed.

Codex can use Google's [`android-cli` skill](https://github.com/android/skills/tree/main/devtools/android-cli)
for current command and UI-inspection guidance. It is installed locally on this
development Mac; other machines can install that directory using the Codex Skill
Installer. Repository-specific rules live in `AGENTS.md`, so builds and tests
remain usable without an agent plugin. Android Studio provides Kotlin indexing,
debugging, profiling, and Compose previews; open this directory for those tools.
The CLI also connects directly to a running Studio project for symbol navigation,
file analysis, and Compose previews. On this Mac, `studio check` reported Magpie
ready and Kotlin file analysis succeeded:

```sh
./scripts/android-dev.sh cli studio check
./scripts/android-dev.sh cli studio analyze-file --project=Magpie android/app/src/main/java/com/henrydashwood/magpie/playback/ArticleChunks.kt
```

### Tests, reports, and debugging

```sh
make android-unit-test TEST='*ArticleChunksTest'
make android-test TEST='com.henrydashwood.magpie.MagpieNavigationTest'
ANDROID_AVD=medium_phone make android-emulator
ANDROID_SERIAL=emulator-5554 make android-run
```

For instrumented tests, `TEST` accepts a fully qualified class or `Class#method`;
for JVM tests it accepts Gradle's `--tests` pattern. Omit it for the full suite.
`android-check` ignores `TEST` and always includes all JVM tests. Instrumented
tests change preview state/preferences; run them on development emulators.
The build gate compiles the instrumentation APK even when no emulator is present.
Compose tests use the [v2 test APIs](https://developer.android.com/develop/ui/compose/testing/migrate-v2).
These queue composition coroutines; use `waitForIdle()` or `runOnIdle` before
asserting on asynchronous UI changes.
Espresso is explicitly pinned to 3.7.0: older versions pulled in by Compose
reflect on `InputManager.getInstance`, which is absent on the API 36.1 emulator.
The [AndroidX Test release notes](https://developer.android.com/jetpack/androidx/releases/test#espresso-3.7.0)
document the fix to use the system service instead.

Reports are under `android/app/build/reports/`: `tests/testDebugUnitTest/`,
`androidTests/connected/debug/`, and `lint-results-debug.html`. Raw test XML is
under `android/app/build/test-results/` and `outputs/androidTest-results/`.
Check the XML test counts as well as the build result: a crashed emulator system
process can leave zero executed tests even when Gradle reports success. If Android
is globally unresponsive, close the development emulator and cold-start the same
AVD without wiping its data; verify the installed CLI help for the startup options.
`android-test` checks for a focused crash/ANR dialog before and after instrumentation.
A System UI error can cover the app while Compose semantics continue to work behind
it: real gestures, foreground-only clipboard reads and system confirmations then
fail. The helper reports this as an emulator problem with cold-start instructions.
Application crash dialogs instead direct you to the app's crash/ANR logs.
The same recovery applies when instrumentation reports `UiAutomationService ...
already registered!` after restoring a snapshot. Use
`./scripts/android-dev.sh cli emulator start --cold AVD_NAME` after stopping it.
CI retains these reports even when a check fails. The debug APK is
`android/app/build/outputs/apk/debug/app-debug.apk`.

Screenshot and log filenames include the selected serial and timestamp.
`android-logs` captures the current app process without clearing the log buffer;
if the process crashed, inspect the crash buffer directly:

```sh
"${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb" -s emulator-5554 logcat -b crash -d
```

Use layout inspection to find controls and their bounds, then `adb -s SERIAL
shell input ...` for deliberate taps or swipes. View captured PNGs to verify
appearance; successful capture alone is not a UI check. Neither layout dumps nor
screenshots establish TalkBack speech or audio quality.

Agent sandboxes can block adb's localhost socket, Gradle services, and writes to
the CLI cache under `~/.android/`. Retry the specific development command through
the agent's normal execution approval mechanism when that occurs. No global
permission relaxation is needed. `android-doctor` distinguishes launcher Java
(currently Studio's Java 25) from Gradle's pinned Java 21 runtime.

## Implementation guides

Start with the [feature map](../docs/feature-map.md) for entry points and tests.
The [Android implementation guide](implementation.md) covers narration, the
reader, accessibility, shortcuts, AppFunctions, Ask Magpie and browser capture.

- [Sign-in, account linking and OAuth setup](../docs/sign-in.md)
- [Saved articles](../docs/saved-articles.md) and [capture reliability](../docs/capture-reliability.md)
- [Podcast downloads](../docs/podcast-downloads.md) and [progress sync](../docs/progress-sync.md)
- [Physical device acceptance](../docs/android-acceptance.md) and [releases](../docs/mobile-releases.md#android)

## Offline account library

Following, Latest, Saved, opened feed lists and fetched article text/HTML are saved
in app-private storage outside disposable caches and excluded from backup. A known
session restores only its server-bound account snapshot before refreshing. Failed
refreshes retain the restored content with a retry message; feed browsing and
search retain previously known matching items. Search while offline covers only
items this device has already seen. Podcast audio needs a connection unless
the episode is [downloaded](../docs/podcast-downloads.md#android).

Saved article content IDs and text versions survive restart. Confirmed filing,
removal, replacement and source changes update the snapshot; replacing text cannot
revive the previous copy after restart. Signing out clears that account's snapshot
and immediately replaces its UI with samples. Late reads/writes cannot publish
another account's content. Corrupt or incompatible snapshots are discarded; a disk
write failure warns about offline availability without retrying a server mutation.
Storage uses serialized [AtomicFile](https://developer.android.com/reference/android/util/AtomicFile)
replacement and performs file I/O away from the UI thread.

Podcast bookmarks use seconds. Article bookmarks use a UTF-16 offset in a
specific text version. Never upload locally rendered audio times as podcast
positions. See [progress sync](../docs/progress-sync.md) for retries and filing.

## Verification and next device checks

JVM tests cover Unicode-safe bounded chunking, cross-voice bookmark mapping,
changed-content rejection, WAV metadata/padding, continuous timelines, truncated
files and incompatible formats. Emulator tests cover navigation, toolbar and reader
search, saved-article filing and restoration, separate-speed migration and
playback, selected-voice preview/persistence/narration, 200% text/dark theme, activity recreation, service playback after the
activity stops, seek and speed, and either article playback or the specific
missing-offline-voice explanation. `AppearanceTest` writes screenshots to Gradle's
additional-test-output directory when supplied, otherwise the app's private
`files/screenshots/` directory. GitHub Actions runs the compile, JVM tests and lint
gate; the emulator suite is currently a local check.

## Account configuration

Debug builds default to the registered Google server client and staging backend.
The local debug signing certificate is registered; other machines need their own
fingerprint added. `MAGPIE_GOOGLE_SERVER_CLIENT_ID` and `MAGPIE_ACCOUNT_API_URL`
Gradle properties override these defaults, including empty values to disable them.
Release builds default to production and require private signing inputs and an
explicit certificate fingerprint before they can build. Follow the canonical
[mobile release guide](../docs/mobile-releases.md#android) and
[sign-in acceptance](../docs/sign-in.md); staging verification does not establish
production or Play-distributed sign-in.
Signing in replaces the sample catalogue with the account library. Samples and
local capture inboxes are never attached automatically. Item/bookmark keys include
the server and account identity, and late replies cannot repopulate a signed-out
account. See [offline account library](#offline-account-library).

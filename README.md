# Magpie

**Magpie** is a podcast and RSS reader for iOS and Android. It plays podcast
episodes and reads articles aloud with system voices or an optional downloadable
natural voice. Both content types share playback controls, speed settings,
sleep timers and saved progress. Voice commands work alongside the on-screen
controls; iOS also exposes Siri and Shortcuts actions.

The SwiftUI and Kotlin/Compose clients use a shared FastAPI backend for feed
ingestion, account libraries, discovery and voice-command processing. Downloaded
podcasts and prepared article text can be used offline.

See the [documentation index](docs/README.md) for feature and operations guides,
[Saved articles](docs/saved-articles.md) for browser capture, and the
[Android guide](android/README.md) for development and device acceptance.

## Backend releases

Backend changes go through an isolated Railway staging environment before a manual
production promotion. CI checks both current mobile clients and a frozen Swift release
against the backend. See [the release workflow](docs/backend-releases.md) for deployment,
phone testing, compatibility policy and rollback instructions.

## Layout

- `backend/` — FastAPI + SQLAlchemy 2.0 + Alembic. Feed ingestion, episode
  storage, podcast search, and the voice-command endpoint.
- `ios/` — SwiftUI app, targeting **iOS 26+**. Ships as **Magpie**; the Xcode
  project, target, and bundle identifier keep the original `Hearful` name.
- `android/` — Kotlin / Jetpack Compose Android preview, targeting Android 12+.
- `cloudflare/email-worker/` — the one piece that runs at Cloudflare: the
  Email Worker that receives newsletter mail and hands it to the backend.

## Getting started

For local iOS development, install [uv](https://docs.astral.sh/uv/) and Docker,
start Docker and run `make backend-dev`. Open `ios/Hearful.xcodeproj` and run
the Hearful scheme in a simulator. Android can run with its sample library
without a backend. See [Zed setup](docs/editor-setup.md) for editor integration.

## Android development

Open `android/` in Android Studio. The [Android development guide](android/README.md)
covers SDK installation, Google's Android CLI, emulator setup, and debugging.

```bash
make android-doctor      # verify Java, Gradle, SDK, and emulator tools
make android-emulators   # list virtual devices
make android-emulator    # start the only AVD; use ANDROID_AVD=name if several exist
make android-run         # build, install, and launch Magpie Preview
make android-check       # build app/test APKs, run JVM tests and lint
make android-test        # run UI and playback tests on a booted emulator
make android-layout      # inspect visible controls and accessibility labels
make android-screenshot  # save a screenshot under build/android-artifacts/
make android-logs        # save logs for the running preview process
```

The helpers select only emulators and preserve app data during ordinary installs.
Set `ANDROID_SERIAL=emulator-5554` when more than one is running. The instrumented
suite modifies preview preferences as part of its tests; use a development AVD.

## iOS development

Use a released Xcode compatible with the stable simulator runtime pinned in
[`scripts/ios-dev.sh`](scripts/ios-dev.sh), plus a released iOS 26 runtime for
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

Use a Release build on a phone. Install over the existing app to retain trust,
Local Network permission and preferences. See [iOS development](docs/ios-development.md)
for simulator selection, local server overrides, device setup and voice checks.

## Backend development

Requires [uv](https://docs.astral.sh/uv/) and Docker.

Run the same locked lint, format, type, and test gates used by CI:

```bash
make backend-check
```

For the development server and individual checks:

```bash
docker compose up -d          # Postgres 17 on localhost:5432
cd backend
uv sync                       # install dependencies
uv run alembic upgrade head   # apply migrations
uv run pytest                 # run the test suite (no DB or network needed)
uv run ruff check && uv run ruff format --check
uv run ty check               # type checking
uv run uvicorn audioreader.main:app --reload
uv run python -m audioreader.feeds.poller   # one-shot poll of all feeds
```

Tests run against in-memory SQLite and mocked HTTP, so they need neither the
database container nor a network connection.

For API changes, run `make backend-compatibility-all` on a Mac with both
toolchains. See the [verification matrix](docs/feature-map.md) for focused checks.

## Configuration and operations

- [Backend settings, sign-in and LLM selection](docs/configuration.md)
- [Voice pipeline](docs/voice/pipeline.md) and [paid model evaluations](backend/evals/README.md)
- [Newsletters by email](docs/newsletters.md)
- [Telemetry and backups](docs/operations.md)

## Mobile releases

The [mobile release guide](docs/mobile-releases.md) is the canonical procedure
for TestFlight, App Review, Google Play, signing, version selection, and recovery.
Agents use the [Magpie release skill](.agents/skills/magpie-release/SKILL.md).
Backend promotion remains in [backend releases](docs/backend-releases.md).

### App Store listing

Listing copy, review notes, screenshots, and their authoring instructions live
under [app-store](app-store/README.md). Run `make app-store-validate` after editing
them. Publishing and review submission follow the mobile release guide.

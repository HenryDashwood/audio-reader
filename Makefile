.PHONY: backend-dev backend-check backend-compatibility backend-compatibility-android backend-compatibility-all ios-phone-staging ios-phone-production ios-doctor ios-build ios-index ios-test ios-test-compatibility ios-test-latest ios-screenshot ios-logs ios-phone ios-phone-debug ios-phone-debug-stop app-store-validate app-store-fixtures app-store-backend app-store-screenshot app-store-sync

.PHONY: android-doctor android-build android-check android-unit-test android-emulators android-emulator android-test android-run android-run-bundle android-screenshot android-layout android-logs android-phone android-phone-staging android-phone-production android-phone-screenshot android-phone-logs

android-doctor:
	@./scripts/android-dev.sh doctor

android-build:
	@./scripts/android-dev.sh build

android-check:
	@./scripts/android-dev.sh check

android-unit-test:
	@./scripts/android-dev.sh unit-test

android-emulators:
	@./scripts/android-dev.sh emulators

android-emulator:
	@./scripts/android-dev.sh emulator

android-test:
	@./scripts/android-dev.sh test

android-run:
	@./scripts/android-dev.sh run

android-run-bundle:
	@./scripts/android-dev.sh run-bundle

android-screenshot:
	@./scripts/android-dev.sh screenshot

android-layout:
	@./scripts/android-dev.sh layout

android-logs:
	@./scripts/android-dev.sh logs

android-phone:
	@./scripts/android-dev.sh phone

android-phone-staging:
	@./scripts/android-dev.sh phone-staging

android-phone-production:
	@./scripts/android-dev.sh phone-production

android-phone-screenshot:
	@./scripts/android-dev.sh phone-screenshot

android-phone-logs:
	@./scripts/android-dev.sh phone-logs

backend-dev:
	docker compose up -d db
	cd backend && uv run alembic upgrade head
	cd backend && AUDIOREADER_DEVELOPMENT_AUTH_TOKEN=hearful-local-development AUDIOREADER_POLL_INTERVAL_SECONDS=0 uv run uvicorn audioreader.main:app --reload

backend-check:
	cd backend && uv sync --frozen
	cd backend && uv run ruff check . ../scripts
	cd backend && uv run ruff format --check . ../scripts
	cd backend && uv run ty check
	cd backend && uv run ty check --extra-search-path ../scripts ../scripts/*.py
	cd backend && uv run pytest
	cd backend && uv run pytest ../scripts/tests

backend-compatibility:
	@python3 scripts/check_backend_compatibility.py --target ios

backend-compatibility-android:
	@python3 scripts/check_backend_compatibility.py --target android

backend-compatibility-all:
	@python3 scripts/check_backend_compatibility.py --target all

ios-phone-staging:
	@IOS_DEVICE_API_URL=https://audio-reader-staging.up.railway.app ./scripts/ios-dev.sh device

ios-phone-production:
	@IOS_DEVICE_API_URL=https://audio-reader-production.up.railway.app ./scripts/ios-dev.sh device

ios-doctor:
	@./scripts/ios-dev.sh doctor

ios-build: app-store-validate
	@./scripts/ios-dev.sh build

ios-index:
	@./scripts/ios-dev.sh index

export TEST

ios-test:
	@./scripts/ios-dev.sh test

ios-test-compatibility:
	@./scripts/ios-dev.sh test-compatibility

ios-test-latest:
	@./scripts/ios-dev.sh test-latest

ios-screenshot:
	@./scripts/ios-dev.sh screenshot

ios-logs:
	@./scripts/ios-dev.sh logs

ios-phone:
	@./scripts/ios-dev.sh device

ios-phone-debug:
	@./scripts/ios-phone-debug.sh

ios-phone-debug-stop:
	@./scripts/ios-phone-debug.sh stop

app-store-validate:
	@python3 scripts/app_store_sync.py validate

app-store-fixtures:
	@mkdir -p build
	@cd backend && AUDIOREADER_ENVIRONMENT=development AUDIOREADER_DATABASE_URL="sqlite+aiosqlite:///$(CURDIR)/build/app-store-screenshots.sqlite" uv run python ../scripts/seed_app_store_screenshots.py

# The inbound domain is the real one so the Newsletters screen shows an
# address of the shape she would be given; the fixture token is invented, so
# nothing sent there arrives anywhere. The secret is a placeholder that merely
# switches the feature on for this isolated backend.
app-store-backend:
	@cd backend && AUDIOREADER_ENVIRONMENT=development AUDIOREADER_DEVELOPMENT_AUTH_TOKEN=hearful-local-development AUDIOREADER_POLL_INTERVAL_SECONDS=0 AUDIOREADER_INBOUND_EMAIL_DOMAIN=magpieinbox.com AUDIOREADER_INBOUND_EMAIL_SECRET=app-store-screenshots AUDIOREADER_DATABASE_URL="sqlite+aiosqlite:///$(CURDIR)/build/app-store-screenshots.sqlite" uv run uvicorn audioreader.main:app --reload

app-store-screenshot:
	@./scripts/capture_app_store_screenshot.sh

app-store-sync:
	@test -n "$(VERSION)" || (echo "VERSION is required, for example: make app-store-sync VERSION=1.0" >&2; exit 2)
	@uv run scripts/app_store_sync.py sync --version "$(VERSION)"

.PHONY: android-release-check android-release android-upload android-play-screenshots
android-release-check:
	./scripts/android-dev.sh release-check

android-release:
	./scripts/android-dev.sh release

# Uploads the bundle from android-release to Google Play: internal testing unless
# TRACK=alpha|beta|production (production also needs PLAY_ARGS=--confirm-production).
# DRAFT=1 leaves the release for review in Play Console. See docs/mobile-releases.md.
# Captures the six Play Store phone screenshots on an emulator into play-store/screenshots/phone.
android-play-screenshots:
	./scripts/android-dev.sh play-screenshots

android-upload:
	@uv run scripts/play_upload.py --track "$(or $(TRACK),internal)" $(if $(DRAFT),--draft) $(PLAY_ARGS)

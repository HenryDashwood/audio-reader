#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$repo_root/ios/Hearful.xcodeproj"
scheme="Hearful"
derived_data="${IOS_DERIVED_DATA_PATH:-$repo_root/build/DerivedData}"
minimum_os="${IOS_MINIMUM_OS:-26.0}"
# Advance this deliberately after a public release, never from installed betas.
stable_runtime="27.2"
preferred_name="${IOS_SIMULATOR_NAME:-iPhone 17}"
device_derived_data="${IOS_DEVICE_DERIVED_DATA_PATH:-$repo_root/build/Device}"
bundle_id="com.henrydashwood.hearful"
device_api_url="${IOS_DEVICE_API_URL:-https://audio-reader-staging.up.railway.app}"

usage() {
  echo "Usage: $0 {doctor|build|index|test|test-compatibility|test-latest|screenshot|logs|device|device-local}"
  echo
  echo "Overrides: IOS_SIMULATOR_ID, IOS_SIMULATOR_NAME, IOS_MINIMUM_OS, IOS_DERIVED_DATA_PATH"
  echo "           IOS_INDEX_DERIVED_DATA_PATH, TEST (suite or suite/test identifier)"
  echo "           IOS_TEST_PREBOOT=1 (overlap boot/build and report phase timings)"
  echo "           IOS_TEST_INSTALL_TIMEOUT (seconds pending in Magpie install before recovery; default 180)"
  echo "           IOS_TEST_DIAGNOSTICS=on-failure (opt into slow system diagnostics)"
  echo "           IOS_COMPILATION_CACHE=1 (enable Xcode compilation caching)"
  echo "           IOS_LOG_WINDOW (duration for 'logs', default 5m)"
  echo "           IOS_DEVICE_ID, IOS_DEVICE_API_URL, IOS_DEVICE_DERIVED_DATA_PATH, IOS_DEVICE_DRY_RUN"
}

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: required tool '$1' is not installed" >&2
    exit 1
  fi
}

runtime_policy="stable"
action="${1:-}"
local_device_build=0
if [[ "$action" == "test-latest" ]]; then
  runtime_policy="latest"
  action="test"
elif [[ "$action" == "test-compatibility" ]]; then
  runtime_policy="compatibility"
  action="test"
fi

# Index refreshes need a clean build, so give them their own output even when
# the caller overrides the normal build/test directory.
if [[ "$action" == "index" ]]; then
  derived_data="${IOS_INDEX_DERIVED_DATA_PATH:-$repo_root/build/IndexDerivedData}"
fi

if [[ "$action" == "device-local" ]]; then
  local_device_build=1
  if [[ -z "${IOS_DEVICE_API_URL:-}" ]]; then
    require route
    require ifconfig
    default_interface="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }' || true)"
    local_ip=""
    for candidate_interface in "$default_interface" en0 en1; do
      [[ -n "$candidate_interface" ]] || continue
      local_ip="$(
        ifconfig "$candidate_interface" 2>/dev/null \
          | awk '$1 == "inet" && $2 !~ /^(127\.|169\.254\.)/ { print $2; exit }'
      )"
      [[ -n "$local_ip" ]] && break
    done
    if [[ -z "$local_ip" ]]; then
      echo "error: could not determine this Mac's LAN address" >&2
      echo "Set IOS_DEVICE_API_URL explicitly, for example:" >&2
      echo "  IOS_DEVICE_API_URL=http://192.168.1.20:8000 make ios-phone-debug" >&2
      exit 1
    fi
    device_api_url="http://$local_ip:8000"
  fi
  action="device"
fi

if [[ "$action" != "doctor" && "$action" != "build" && "$action" != "index" && "$action" != "test" && "$action" != "screenshot" && "$action" != "logs" && "$action" != "device" ]]; then
  usage >&2
  exit 2
fi

if [[ "$action" != "screenshot" && "$action" != "logs" ]]; then
  require xcodebuild
fi
require xcrun
require jq
if [[ "$action" == "index" ]]; then
  require xcode-build-server
fi

simulator_id="${IOS_SIMULATOR_ID:-}"
runtime_version=""
simulator_name=""

# The app links native/g2p's XCFramework, a build output: make it when it's
# missing or older than the Rust it comes from.
ensure_g2p() {
  local framework="$repo_root/native/g2p/build/MagpieG2P.xcframework"
  if [[ -d "$framework" ]] && [[ -z "$(find "$repo_root/native/g2p/src" "$repo_root/native/g2p/vendor" \
    "$repo_root/native/g2p/include" "$repo_root/native/g2p/Cargo.toml" "$repo_root/native/g2p/Cargo.lock" \
    -newer "$framework/Info.plist" -print -quit)" ]]; then
    return
  fi
  echo "Building native/g2p for iOS"
  "$repo_root/scripts/build-g2p.sh" ios >/dev/null
}

run_xcodebuild() {
  local log_dir="$repo_root/build/ios-logs" raw_log status=0
  ensure_g2p
  mkdir -p "$log_dir"
  raw_log="$(mktemp "$log_dir/xcodebuild-$1.XXXXXX")"
  echo "Raw Xcode log: $raw_log"
  local runner=(xcodebuild)
  if [[ "$1" == "test" || "$1" == "test-without-building" ]]; then
    runner=(python3 "$repo_root/scripts/ios_test_install.py" "$simulator_id" "$derived_data")
  fi
  if command -v xcbeautify >/dev/null 2>&1; then
    NSUnbufferedIO=YES "${runner[@]}" "$@" 2>&1 | tee "$raw_log" | xcbeautify || status=$?
  else
    "${runner[@]}" "$@" 2>&1 | tee "$raw_log" || status=$?
  fi
  if [[ "$status" != 0 ]]; then
    # Formatters can omit compiler crash stacks and the failed command. Keep
    # the original failure visible even when no ordinary diagnostic was parsed.
    echo "Xcode failed (exit $status). Unformatted output follows:" >&2
    cat "$raw_log" >&2
  fi
  return "$status"
}

report_timing() {
  local label="$1" elapsed="$2" status="$3"
  echo "Timing: $label: ${elapsed}s (exit $status)"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf -- '- %s: %ss (exit %s)\n' "$label" "$elapsed" "$status" >> "$GITHUB_STEP_SUMMARY"
  fi
}

timed_xcodebuild() {
  local label="$1" started=$SECONDS status=0
  shift
  run_xcodebuild "$@" || status=$?
  report_timing "$label" "$((SECONDS - started))" "$status"
  return "$status"
}

test_with_preboot() (
  local started=$SECONDS boot_started=$SECONDS build_status=0 boot_status=0
  local boot_pid boot_log wait_started
  boot_log="$(mktemp "${TMPDIR:-/tmp}/magpie-simulator-boot.XXXXXX")"

  # bootstatus -b also handles an already booted simulator. Run it directly
  # in the background so cleanup can stop this exact process on build failure.
  xcrun simctl bootstatus "$simulator_id" -b > "$boot_log" 2>&1 &
  boot_pid=$!
  trap 'kill "$boot_pid" 2>/dev/null || true; wait "$boot_pid" 2>/dev/null || true; rm -f "$boot_log"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  timed_xcodebuild "Build for testing" build-for-testing \
    "${common_args[@]}" -showBuildTimingSummary || build_status=$?
  if [[ "$build_status" != 0 ]]; then
    cat "$boot_log"
    return "$build_status"
  fi
  wait_started=$SECONDS
  wait "$boot_pid" || boot_status=$?
  cat "$boot_log"
  report_timing "Simulator wait after build" "$((SECONDS - wait_started))" "$boot_status"
  # bootstatus's own log contains its actual boot elapsed time. This measures
  # the combined readiness interval, since build and boot deliberately overlap.
  report_timing "Build and simulator ready" "$((SECONDS - boot_started))" "$boot_status"
  rm -f "$boot_log"
  trap - EXIT INT TERM
  [[ "$boot_status" == 0 ]] || return "$boot_status"

  local test_status=0
  timed_xcodebuild "Test without building (includes app launch)" \
    test-without-building "${test_args[@]}" || test_status=$?
  report_timing "Total phased test run" "$((SECONDS - started))" "$test_status"
  return "$test_status"
)

choose_device() {
  local inventory matches count requested candidate details
  requested="${IOS_DEVICE_ID:-}"
  inventory="$(
    xcrun devicectl list devices --quiet --json-output - --omit-deprecated-fields-in-json
  )"
  # Wireless development connections are opened on demand. Refresh disconnected
  # candidates before deciding that they cannot be used.
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] || continue
    if details="$(xcrun devicectl device info details --device "$candidate" \
      --timeout 10 --quiet --json-output - --omit-deprecated-fields-in-json 2>/dev/null)"; then
      inventory="$(jq --arg id "$candidate" --argjson details "$details" '
        .result.devices |= map(if .identifier == $id then $details.result else . end)
      ' <<<"$inventory")"
    fi
  done < <(jq -r --arg requested "$requested" '
    .result.devices[]
    | select(.properties.hardware.reality == "physical")
    | select(.properties.hardware.deviceType == "iPhone")
    | select(.properties.connection.pairingState == "paired")
    | select(.properties.connection.state == "disconnected")
    | select($requested == "" or .identifier == $requested or .properties.hardware.udid == $requested)
    | .identifier
  ' <<<"$inventory")
  matches="$(jq --arg requested "$requested" '
    [
      .result.devices[]
      | select(.properties.hardware.reality == "physical")
      | select(.properties.hardware.deviceType == "iPhone")
      | select(.properties.connection.pairingState == "paired")
      | select(.properties.connection.state == "connected")
      | select(
          $requested == ""
          or .identifier == $requested
          or .properties.hardware.udid == $requested
        )
    ]
  ' <<<"$inventory")"
  count="$(jq 'length' <<<"$matches")"

  if [[ "$count" -eq 0 ]]; then
    if [[ -n "$requested" ]]; then
      echo "error: IOS_DEVICE_ID '$requested' is not a connected, paired physical iPhone" >&2
    else
      echo "error: no connected, paired physical iPhone is available" >&2
    fi
    echo "Connect the phone by USB, unlock it, accept Trust This Computer if prompted, and finish device setup in Xcode." >&2
    exit 1
  fi

  if [[ "$count" -gt 1 ]]; then
    echo "error: more than one connected, paired physical iPhone is available; choose one with IOS_DEVICE_ID:" >&2
    jq -r '.[] | "  \(.properties.state.name): \(.properties.hardware.udid // .identifier)"' <<<"$matches" >&2
    exit 1
  fi

  device_id="$(jq -r '.[0].properties.hardware.udid // .[0].identifier' <<<"$matches")"
  device_name="$(jq -r '.[0].properties.state.name // .[0].properties.hardware.marketingName' <<<"$matches")"
  device_os="$(jq -r '.[0].properties.software.osVersionNumber.stringValue // "unknown"' <<<"$matches")"
}

choose_simulator() {
  if [[ -n "$simulator_id" ]]; then
    simulator_name="$(xcrun simctl list devices -j | jq -r --arg id "$simulator_id" '
      [.devices[][] | select(.udid == $id)] | first.name // empty
    ')"
    if [[ -z "$simulator_name" ]]; then
      echo "error: IOS_SIMULATOR_ID '$simulator_id' is not an installed simulator" >&2
      exit 1
    fi
    runtime_version="explicit device"
    return
  fi

  local runtime_json runtime_id device_json
  runtime_json="$(xcrun simctl list runtimes -j)"

  runtime_id="$(jq -r --arg minimum "$minimum_os" --arg policy "$runtime_policy" --arg stable "$stable_runtime" '
    [
      .runtimes[]
      | select(.isAvailable == true)
      | select(.identifier | contains(".iOS-"))
      | select(
          (.version | split(".") | map(tonumber))
          >= ($minimum | split(".") | map(tonumber))
        )
      | select(
          if $policy == "stable" then .version == $stable
          elif $policy == "compatibility" then (.version | split(".")[0]) == "26"
          else true end
        )
      # Apple prerelease build numbers end in a lowercase letter. Latest is
      # explicitly opt-in preview coverage, so it may include those builds.
      | select($policy == "latest" or ((.buildversion // "") | test("[a-z]$") | not))
    ]
    | sort_by(.version | split(".") | map(tonumber))
    | if $policy == "compatibility" then first.identifier else last.identifier end
    // empty
  ' <<<"$runtime_json")"

  if [[ -z "$runtime_id" ]]; then
    if [[ "$runtime_policy" == "stable" ]]; then
      echo "error: no available released iOS $stable_runtime simulator runtime satisfies iOS $minimum_os+" >&2
    elif [[ "$runtime_policy" == "compatibility" ]]; then
      echo "error: no available released iOS 26 simulator runtime satisfies iOS $minimum_os+" >&2
    else
      echo "error: no available iOS simulator runtime satisfies iOS $minimum_os+" >&2
    fi
    echo "Install one in Xcode Settings > Components." >&2
    exit 1
  fi

  runtime_version="$(jq -r --arg id "$runtime_id" '
    [.runtimes[] | select(.identifier == $id)] | first.version
  ' <<<"$runtime_json")"

  device_json="$(xcrun simctl list devices available -j)"
  simulator_id="$(jq -r --arg runtime "$runtime_id" --arg preferred "$preferred_name" '
    (.devices[$runtime] // []) as $devices
    | [
        ($devices[] | select(.isAvailable == true and .name == $preferred)),
        ($devices[] | select(.isAvailable == true and (.name | startswith("iPhone"))))
      ]
    | first.udid // empty
  ' <<<"$device_json")"

  if [[ -z "$simulator_id" ]]; then
    echo "error: no available iPhone simulator exists for iOS $runtime_version" >&2
    exit 1
  fi

  simulator_name="$(jq -r --arg runtime "$runtime_id" --arg id "$simulator_id" '
    [.devices[$runtime][] | select(.udid == $id)] | first.name
  ' <<<"$device_json")"
}

if [[ "$action" == "device" ]]; then
  choose_device
  app_path="$device_derived_data/Build/Products/Release-iphoneos/Magpie.app"

  echo "Using $device_name on iOS $device_os ($device_id)"
  echo "Release app: $app_path"
  echo "API: $device_api_url"

  if [[ "${IOS_DEVICE_DRY_RUN:-0}" == "1" ]]; then
    echo "Dry run only; nothing was built, installed, or launched."
    exit 0
  fi

  device_build_settings=()
  if [[ "$local_device_build" == "1" ]]; then
    require curl
    if ! curl --fail --silent --show-error --max-time 3 "$device_api_url/health" >/dev/null; then
      echo "error: the local backend is not reachable at $device_api_url" >&2
      echo "Run 'make ios-phone-debug' to start it and install the app together." >&2
      exit 1
    fi
    # This condition exists only in the local physical-device build. It keeps
    # the ordinary Release/App Store binary free of development authentication
    # while preserving App Intents, which require a Release device build.
    device_build_settings+=(
      'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) HEARFUL_LOCAL_DEVICE'
    )
  fi

  mkdir -p "$device_derived_data"
  # The speech-model removal changed the package graph. Clean this
  # dedicated device DerivedData directory before building so modules from the
  # old package graph cannot be rediscovered as current dependencies. This
  # affects generated build products only, never the installed app or its data.
  run_xcodebuild clean build \
    -project "$project" \
    -scheme "$scheme" \
    -configuration Release \
    -destination "platform=iOS,id=$device_id" \
    -derivedDataPath "$device_derived_data" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    "${device_build_settings[@]}"

  if [[ ! -d "$app_path" ]]; then
    echo "error: Release app was not produced at '$app_path'" >&2
    exit 1
  fi

  # Install over the existing copy. Never uninstall here: doing so clears the
  # app's data, developer trust, and Local Network permission on the phone.
  xcrun devicectl device install app --device "$device_id" "$app_path"
  launch_environment="$(jq -cn --arg url "$device_api_url" '{HEARFUL_API_URL: $url}')"
  xcrun devicectl device process launch \
    --device "$device_id" \
    --terminate-existing \
    --environment-variables "$launch_environment" \
    "$bundle_id"
  exit 0
fi

choose_booted_simulator() {
  if [[ -n "$simulator_id" ]]; then
    return
  fi
  local booted_json count
  booted_json="$(xcrun simctl list devices booted -j)"
  count="$(jq '[.devices | to_entries[] | .value[] | select(.state == "Booted")] | length' <<<"$booted_json")"
  if [[ "$count" -eq 0 ]]; then
    echo "error: no booted iOS simulator found; boot one or set IOS_SIMULATOR_ID" >&2
    exit 1
  fi
  if [[ "$count" -gt 1 ]]; then
    echo "error: multiple booted iOS simulators found; set IOS_SIMULATOR_ID:" >&2
    jq -r '.devices | to_entries[] | .value[] | select(.state == "Booted") | "  \(.name) (\(.udid))"' <<<"$booted_json" >&2
    exit 1
  fi
  simulator_id="$(jq -r '.devices | to_entries[] | .value[] | select(.state == "Booted") | .udid' <<<"$booted_json")"
}

if [[ "$action" == "screenshot" || "$action" == "logs" ]]; then
  choose_booted_simulator
  artifacts_dir="${IOS_ARTIFACTS_DIR:-$repo_root/build/ios-artifacts}"
  mkdir -p "$artifacts_dir"
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ "$action" == "screenshot" ]]; then
    output="$artifacts_dir/screenshot-$simulator_id-$stamp-$$.png"
    xcrun simctl io "$simulator_id" screenshot "$output" >/dev/null
    echo "$output"
  else
    log_window="${IOS_LOG_WINDOW:-5m}"
    output="$artifacts_dir/simlog-$simulator_id-$stamp-$$.txt"
    xcrun simctl spawn "$simulator_id" log show --last "$log_window" --style compact \
      --predicate 'process == "Magpie" OR subsystem BEGINSWITH "com.henrydashwood.hearful"' \
      > "$output"
    echo "$output"
  fi
  exit 0
fi

choose_simulator

if [[ "$action" == "doctor" ]]; then
  developer_dir="$(xcode-select -p)"
  # Capture each producer completely before selecting a line from its output.
  # With `pipefail`, `grep -m 1` and `head -n 1` can close their pipe while
  # Xcode is still writing; the resulting SIGPIPE is exit 141 and used to make
  # CI fail in the doctor step before it could print a single diagnostic.
  xcode_output="$(xcodebuild -version)"
  swift_output="$(xcrun swift --version 2>&1)"
  xcode_version="$(paste -sd ' ' - <<<"$xcode_output")"
  swift_version="$(awk '/Apple Swift version/ && !found { print; found=1 }' <<<"$swift_output")"
  xcode_major="$(sed -nE '1s/Xcode ([0-9]+).*/\1/p' <<<"$xcode_output")"

  echo "Developer directory: $developer_dir"
  echo "Xcode: $xcode_version"
  echo "Swift: $swift_version"
  echo "Default simulator: $simulator_name ($runtime_version, $simulator_id)"
  echo "Build output: $derived_data"
  if command -v xcbeautify >/dev/null 2>&1; then
    echo "Output formatter: $(xcbeautify --version)"
  else
    echo "Output formatter: not installed (optional: brew install xcbeautify)"
  fi

  if (( xcode_major < 26 )); then
    echo "error: Hearful requires Xcode 26 or newer" >&2
    exit 1
  fi
  if ! xcodebuild -checkFirstLaunchStatus >/dev/null; then
    echo "error: Xcode first-launch setup is incomplete; run 'sudo xcodebuild -runFirstLaunch'" >&2
    exit 1
  fi
  echo "iOS toolchain is ready."
  exit 0
fi

mkdir -p "$derived_data"
echo "Using $simulator_name on iOS $runtime_version"

common_args=(
  -project "$project"
  -scheme "$scheme"
  -configuration Debug
  -destination "platform=iOS Simulator,id=$simulator_id"
  -derivedDataPath "$derived_data"
)

if [[ "${IOS_COMPILATION_CACHE:-0}" == "1" ]]; then
  common_args+=(COMPILATION_CACHE_ENABLE_CACHING=YES)
fi

# Keep this array nonempty: macOS's Bash 3.2 treats an empty array as unset
# under nounset, even when expanded with [@].
test_args=("${common_args[@]}")
if [[ "$action" == "test" ]]; then
  # Xcode's simulator log collection can stall for ten minutes even after a
  # passing suite. Ordinary test results and our raw logs remain available.
  test_diagnostics="${IOS_TEST_DIAGNOSTICS:-never}"
  case "$test_diagnostics" in
    never|on-failure) ;;
    *) echo "error: IOS_TEST_DIAGNOSTICS must be never or on-failure" >&2; exit 2 ;;
  esac
  test_args+=(-collect-test-diagnostics "$test_diagnostics")
fi
if [[ "$action" == "test" && -n "${TEST:-}" ]]; then
  test_identifier="$TEST"
  if [[ "$test_identifier" != HearfulTests && "$test_identifier" != HearfulTests/* ]]; then
    test_identifier="HearfulTests/$test_identifier"
  fi
  test_args+=("-only-testing:$test_identifier")
  echo "Testing only: $test_identifier"
fi

if [[ "$action" == "build" ]]; then
  run_xcodebuild build "${common_args[@]}"
elif [[ "$action" == "index" ]]; then
  index_log="$repo_root/build/xcodebuild-index.log"
  mkdir -p "$repo_root/build"
  echo "Refreshing SourceKit-LSP build settings"
  # The build server needs a complete, unformatted xcodebuild log. A clean
  # build-for-testing covers both app and test sources and replaces stale
  # compile flags when files or settings are removed.
  NSUnbufferedIO=YES xcodebuild clean build-for-testing "${common_args[@]}" 2>&1 \
    | tee "$index_log" \
    | (cd "$repo_root" && xcode-build-server parse -v -v)
  echo "Build-server config: $repo_root/buildServer.json"
  echo "Build log: $index_log"
else
  if [[ "${IOS_TEST_PREBOOT:-0}" == "1" ]]; then
    test_with_preboot
  else
    timed_xcodebuild "Build and test" test "${test_args[@]}"
  fi
fi

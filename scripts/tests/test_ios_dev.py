"""Regression checks for the shell wrapper around the iOS toolchain."""

import json
import os
import shutil
import stat
import subprocess
from pathlib import Path

import pytest


def _executable(path: Path, contents: str) -> None:
    path.write_text("#!/bin/bash\nset -euo pipefail\n" + contents)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def test_doctor_consumes_version_output_without_sigpipe(tmp_path: Path) -> None:
    """A slow second line must not turn `pipefail` into exit 141.

    GitHub's macOS runner exposed this race when `grep -m 1` and `head -n 1`
    exited after their first match while Xcode was still writing its ordinary
    second version line.
    """
    tools = tmp_path / "bin"
    tools.mkdir()
    _executable(
        tools / "xcodebuild",
        """
if [[ "${1:-}" == "-version" ]]; then
  printf 'Xcode 26.4\\n'
  sleep 0.05
  printf 'Build version 17A400\\n'
elif [[ "${1:-}" == "-checkFirstLaunchStatus" ]]; then
  exit 0
else
  exit 2
fi
""",
    )
    _executable(
        tools / "xcrun",
        """
if [[ "${1:-}" == "simctl" ]]; then
  printf '{}\\n'
elif [[ "${1:-}" == "swift" ]]; then
  printf 'Apple Swift version 6.2 (swiftlang-6.2.0.1)\\n'
  sleep 0.05
  printf 'Target: arm64-apple-macosx\\n'
else
  exit 2
fi
""",
    )
    _executable(tools / "jq", "cat >/dev/null\nprintf 'iPhone 17\\n'\n")
    _executable(tools / "xcode-select", "printf '/Applications/Xcode.app/Contents/Developer\\n'\n")

    repo = Path(__file__).resolve().parents[2]
    environment = os.environ | {
        "PATH": f"{tools}:/usr/bin:/bin",
        "IOS_SIMULATOR_ID": "test-simulator",
    }
    result = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "doctor"],
        cwd=repo,
        env=environment,
        text=True,
        capture_output=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert "Xcode: Xcode 26.4 Build version 17A400" in result.stdout
    assert "Swift: Apple Swift version 6.2" in result.stdout
    assert "iOS toolchain is ready." in result.stdout


@pytest.fixture
def ios_runner(tmp_path: Path):
    """Run the real Makefile/wrapper with a controlled Apple toolchain.

    The boot/build handshake proves overlap without relying on elapsed time.
    No simulator, Xcode installation or network is required.
    """
    tools = tmp_path / "bin"
    tools.mkdir()
    calls = tmp_path / "calls"
    calls.mkdir()
    _executable(
        tools / "xcodebuild",
        """
printf '%s\\n' "$@" > "$FAKE_CALLS/$1.args"
if [[ -n "${FAKE_INSTALL:-}" && "$1" != build-for-testing ]]; then
  echo "$*" >> "$FAKE_CALLS/attempts"
  result="${!#}"
  session="$result/Staging/1_Test/Diagnostics/target/session/Session-HearfulTests.log"
  mkdir -p "$(dirname "$session")"
  device="${FAKE_INSTALL_DEVICE:-$IOS_SIMULATOR_ID}"
  echo "12:00:00 xcodebuild[$$:1] $device: Installing app at path: /app/Magpie.app and options: {" > "$session"
  case "$FAKE_INSTALL" in
    always) exec sleep 60 ;;
    once) [[ -f "$FAKE_CALLS/shutdown.args" ]] || exec sleep 60 ;;
    completed)
      echo "12:00:01 xcodebuild[$$:1] $device: Installed app at path: /app/Magpie.app and options: {" >> "$session"
      ;;
  esac
  sleep "${FAKE_AFTER_INSTALL_SLEEP:-0}"
fi
if [[ -n "${FAKE_DIAGNOSTIC:-}" ]]; then
  echo "$FAKE_DIAGNOSTIC" >&2
fi
if [[ "$1" == build-for-testing ]]; then
  if [[ "${FAKE_HANDSHAKE:-0}" == 1 ]]; then
    for ((i=0; i<200; i++)); do
      [[ -f "$FAKE_CALLS/boot-started" ]] && break
      sleep 0.01
    done
    [[ -f "$FAKE_CALLS/boot-started" ]] || exit 99
  fi
  touch "$FAKE_CALLS/build-finished"
  exit "${FAKE_BUILD_STATUS:-0}"
fi
if [[ "$1" == test-without-building ]]; then
  [[ -f "$FAKE_CALLS/boot-finished" ]] || exit 98
fi
exit "${FAKE_TEST_STATUS:-0}"
""",
    )
    _executable(
        tools / "xcrun",
        """
if [[ "$2" == shutdown ]]; then
  printf '%s\\n' "$@" > "$FAKE_CALLS/shutdown.args"
  exit "${FAKE_SHUTDOWN_STATUS:-0}"
fi
if [[ "$2" == bootstatus ]]; then
  printf '%s\\n' "$@" > "$FAKE_CALLS/boot.args"
  touch "$FAKE_CALLS/boot-started"
  if [[ "${FAKE_BLOCK_BOOT:-0}" == 1 ]]; then
    echo "$$" > "$FAKE_CALLS/boot.pid"
    exec sleep 60
  fi
  if [[ "${FAKE_HANDSHAKE:-0}" == 1 ]]; then
    for ((i=0; i<200; i++)); do
      [[ -f "$FAKE_CALLS/build-finished" ]] && break
      sleep 0.01
    done
    [[ -f "$FAKE_CALLS/build-finished" ]] || exit 97
  fi
  touch "$FAKE_CALLS/boot-finished"
  echo 'Simulator boot elapsed time: 0s'
  exit "${FAKE_BOOT_STATUS:-0}"
fi
if [[ -n "${FAKE_RUNTIMES:-}" ]]; then
  if [[ "$3" == runtimes ]]; then
    cat "$FAKE_RUNTIMES"
  else
    cat "$FAKE_DEVICES"
  fi
  exit 0
fi
printf '{}\\n'
""",
    )
    _executable(tools / "jq", "cat >/dev/null\nprintf 'iPhone 17\\n'\n")
    _executable(tools / "xcbeautify", 'if [[ "${FAKE_HIDE_OUTPUT:-0}" == 1 ]]; then cat >/dev/null; else cat; fi\n')
    _executable(tools / "xcode-build-server", "cat >/dev/null\n")
    # Copy the wrapper/Makefile so even the index log stays in the test sandbox.
    repo = Path(__file__).resolve().parents[2]
    sandbox = tmp_path / "repo"
    (sandbox / "scripts").mkdir(parents=True)
    wrapper = sandbox / "scripts" / "ios-dev.sh"
    wrapper.write_bytes((repo / "scripts" / "ios-dev.sh").read_bytes())
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IXUSR)
    shutil.copy(repo / "scripts/ios_test_install.py", sandbox / "scripts")
    (sandbox / "Makefile").write_bytes((repo / "Makefile").read_bytes())

    def run(target="ios-test", *, test=None, runtimes=None, devices=None, **overrides):
        if runtimes is not None:
            # Exercise the actual jq selector, not a mock of its result.
            jq = shutil.which("jq")
            assert jq is not None, "Runtime selection tests require jq (also required by ios-dev.sh)"
            (tools / "jq").unlink()
            (tools / "jq").symlink_to(jq)
            runtime_file = tmp_path / "runtimes.json"
            runtime_file.write_text(json.dumps({"runtimes": runtimes}))
            device_file = tmp_path / "devices.json"
            device_file.write_text(json.dumps({"devices": devices or {}}))
            overrides = {
                "IOS_SIMULATOR_ID": "",
                "FAKE_RUNTIMES": str(runtime_file),
                "FAKE_DEVICES": str(device_file),
            } | overrides
        environment = (
            {
                key: value
                for key, value in os.environ.items()
                if not key.startswith(("IOS_", "GITHUB_", "MAKE")) and key != "TEST"
            }
            | {
                "PATH": f"{tools}:/usr/bin:/bin",
                "IOS_SIMULATOR_ID": "test-simulator",
                "IOS_DERIVED_DATA_PATH": str(tmp_path / "normal output"),
                "FAKE_CALLS": str(calls),
                "GITHUB_STEP_SUMMARY": str(tmp_path / "summary.md"),
            }
            | overrides
        )
        command = ["make", target]
        if test is not None:
            command.append(f"TEST={test}")
        result = subprocess.run(
            command, cwd=sandbox, env=environment, text=True, capture_output=True, timeout=10, check=False
        )
        arguments = {path.stem: path.read_text().splitlines() for path in calls.glob("*.args")}
        return result, arguments

    return run


@pytest.mark.parametrize(
    ("target", "test", "expected"),
    [
        ("ios-test", None, None),
        ("ios-test", "VoiceControllerTests", "HearfulTests/VoiceControllerTests"),
        ("ios-test-latest", "VoiceControllerTests/example()", "HearfulTests/VoiceControllerTests/example()"),
        ("ios-test-compatibility", "VoiceControllerTests", "HearfulTests/VoiceControllerTests"),
        ("ios-test", "HearfulTests/VoiceControllerTests", "HearfulTests/VoiceControllerTests"),
    ],
)
def test_local_filter_preserves_single_incremental_invocation(ios_runner, target, test, expected):
    result, calls = ios_runner(target, test=test)
    assert result.returncode == 0, result.stderr
    assert set(calls) == {"test"}
    filters = [argument for argument in calls["test"] if argument.startswith("-only-testing:")]
    assert filters == ([] if expected is None else [f"-only-testing:{expected}"])
    assert "clean" not in calls["test"]


def test_boot_overlaps_build_and_tests_wait_for_both(ios_runner, tmp_path):
    result, calls = ios_runner(
        test="VoiceControllerTests", IOS_TEST_PREBOOT="1", IOS_COMPILATION_CACHE="1", FAKE_HANDSHAKE="1"
    )
    assert result.returncode == 0, result.stderr
    assert set(calls) == {"build-for-testing", "test-without-building", "boot"}
    assert calls["boot"] == ["simctl", "bootstatus", "test-simulator", "-b"]
    for action in ("build-for-testing", "test-without-building"):
        assert "COMPILATION_CACHE_ENABLE_CACHING=YES" in calls[action]
        assert str(tmp_path / "normal output") in calls[action]
        assert "platform=iOS Simulator,id=test-simulator" in calls[action]
    assert "-only-testing:HearfulTests/VoiceControllerTests" in calls["test-without-building"]
    summary = (tmp_path / "summary.md").read_text()
    assert "Build for testing:" in summary
    assert "Simulator wait after build:" in summary
    assert "Total phased test run:" in summary


@pytest.mark.parametrize("failure", ["FAKE_BUILD_STATUS", "FAKE_BOOT_STATUS", "FAKE_TEST_STATUS"])
def test_phased_failures_fail_make_and_never_test_after_failed_preparation(ios_runner, failure):
    result, calls = ios_runner(IOS_TEST_PREBOOT="1", **{failure: "65"})
    assert result.returncode != 0
    assert "Error 65" in result.stderr
    assert ("test-without-building" in calls) == (failure == "FAKE_TEST_STATUS")


@pytest.mark.parametrize("phased", ["0", "1"])
def test_stalled_install_reboots_only_target_and_retries_same_tests(ios_runner, tmp_path, phased):
    result, calls = ios_runner(
        test="VoiceControllerTests", FAKE_INSTALL="once", IOS_TEST_INSTALL_TIMEOUT="1", IOS_TEST_PREBOOT=phased
    )
    assert result.returncode == 0, result.stderr
    assert calls["shutdown"] == ["simctl", "shutdown", "test-simulator"]
    assert calls["boot"] == ["simctl", "bootstatus", "test-simulator", "-b"]
    first, second = (tmp_path / "calls/attempts").read_text().splitlines()
    assert first.split(" -resultBundlePath ")[0] == second.split(" -resultBundlePath ")[0]
    assert "-only-testing:HearfulTests/VoiceControllerTests" in second
    assert first != second  # Independent result bundles preserve the stalled attempt.


@pytest.mark.parametrize(
    ("mode", "shutdown", "attempts", "code"),
    [
        ("always", "0", 2, 124),
        ("once", "17", 1, 17),
        ("once", "0", 2, 65),
    ],
)
def test_install_recovery_is_bounded_and_preserves_failure(ios_runner, tmp_path, mode, shutdown, attempts, code):
    result, _ = ios_runner(
        FAKE_INSTALL=mode, IOS_TEST_INSTALL_TIMEOUT="1", FAKE_SHUTDOWN_STATUS=shutdown, FAKE_TEST_STATUS="65"
    )
    assert f"Error {code}" in result.stderr
    assert len((tmp_path / "calls/attempts").read_text().splitlines()) == attempts


@pytest.mark.parametrize(("mode", "device"), [("completed", "test-simulator"), ("pending", "other-device")])
def test_slow_tests_or_other_simulators_do_not_trigger_recovery(ios_runner, mode, device):
    result, calls = ios_runner(
        FAKE_INSTALL=mode,
        FAKE_INSTALL_DEVICE=device,
        IOS_TEST_INSTALL_TIMEOUT="1",
        FAKE_AFTER_INSTALL_SLEEP="3",
        FAKE_TEST_STATUS="65",
    )
    assert "Error 65" in result.stderr
    assert "shutdown" not in calls


def test_formatter_does_not_hide_local_test_failure(ios_runner):
    result, _ = ios_runner(FAKE_TEST_STATUS="65")
    assert result.returncode != 0
    assert "Error 65" in result.stderr


@pytest.mark.parametrize("phased", [False, True])
@pytest.mark.parametrize("diagnostics", [None, "on-failure"])
def test_system_diagnostics_are_opt_in_without_masking_test_failure(ios_runner, phased, diagnostics):
    overrides = {"IOS_TEST_PREBOOT": "1"} if phased else {}
    if diagnostics is not None:
        overrides["IOS_TEST_DIAGNOSTICS"] = diagnostics
    result, calls = ios_runner(FAKE_TEST_STATUS="65", **overrides)
    assert result.returncode != 0
    action = "test-without-building" if phased else "test"
    arguments = calls[action]
    index = arguments.index("-collect-test-diagnostics")
    assert arguments[index + 1] == (diagnostics or "never")
    if phased:
        assert "-collect-test-diagnostics" not in calls["build-for-testing"]


def test_invalid_diagnostic_policy_does_not_start_xcode(ios_runner):
    result, calls = ios_runner(IOS_TEST_DIAGNOSTICS="invalid")
    assert result.returncode != 0
    assert "IOS_TEST_DIAGNOSTICS must be never or on-failure" in result.stderr
    assert not calls


@pytest.mark.parametrize("phased", [False, True])
def test_compiler_crash_survives_formatter_and_is_saved(ios_runner, tmp_path, phased):
    diagnostic = "swift-frontend crashed: diagnostic omitted by formatter"
    overrides = {"IOS_TEST_PREBOOT": "1", "FAKE_BUILD_STATUS": "65"} if phased else {"FAKE_TEST_STATUS": "65"}
    result, calls = ios_runner(FAKE_DIAGNOSTIC=diagnostic, FAKE_HIDE_OUTPUT="1", **overrides)
    assert result.returncode != 0
    assert "Error 65" in result.stderr
    assert diagnostic in result.stderr
    logs = list((tmp_path / "repo/build/ios-logs").glob("xcodebuild-*"))
    assert len(logs) == 1
    assert diagnostic in logs[0].read_text()
    assert "test-without-building" not in calls


def test_build_failure_stops_background_boot(ios_runner, tmp_path):
    result, calls = ios_runner(IOS_TEST_PREBOOT="1", FAKE_BUILD_STATUS="65", FAKE_BLOCK_BOOT="1", FAKE_HANDSHAKE="1")
    assert result.returncode != 0
    assert "Error 65" in result.stderr
    assert "test-without-building" not in calls
    boot_pid = int((tmp_path / "calls/boot.pid").read_text())
    with pytest.raises(ProcessLookupError):
        os.kill(boot_pid, 0)


@pytest.mark.parametrize("custom", [False, True])
def test_index_clean_uses_separate_output_even_with_normal_override(ios_runner, tmp_path, custom):
    index_path = tmp_path / "custom index" if custom else tmp_path / "repo/build/IndexDerivedData"
    overrides = {"IOS_INDEX_DERIVED_DATA_PATH": str(index_path)} if custom else {}
    result, calls = ios_runner("ios-index", **overrides)
    assert result.returncode == 0, result.stderr
    assert calls["clean"][:2] == ["clean", "build-for-testing"]
    assert str(index_path) in calls["clean"]
    assert str(tmp_path / "normal output") not in calls["clean"]


def runtime(version, *, build="24B52", available=True):
    return {
        "identifier": f"com.apple.CoreSimulator.SimRuntime.iOS-{version.replace('.', '-')}",
        "version": version,
        "buildversion": build,
        "isAvailable": available,
    }


@pytest.mark.parametrize(
    ("target", "expected"),
    [("ios-test", "27.2"), ("ios-test-compatibility", "26.2"), ("ios-test-latest", "28.0")],
)
def test_runtime_policy_and_preferred_phone(ios_runner, target, expected):
    runtimes = [
        runtime("28.0", build="25A5000a"),
        runtime("26.10"),
        runtime("27.2"),
        runtime("26.2"),
        runtime("27.3", build="24D5000a"),
        runtime("26.0", available=False),
    ]
    devices = {
        item["identifier"]: [
            {"udid": "air", "name": "iPhone Air", "isAvailable": True},
            {"udid": item["version"], "name": "iPhone 17", "isAvailable": True},
        ]
        for item in runtimes
    }
    result, calls = ios_runner(target, runtimes=runtimes, devices=devices)
    assert result.returncode == 0, result.stderr
    assert f"platform=iOS Simulator,id={expected}" in calls["test"]
    assert f"Using iPhone 17 on iOS {expected}" in result.stdout


@pytest.mark.parametrize(
    ("target", "runtimes", "required"),
    [
        ("ios-test", [runtime("26.5"), runtime("28.0")], "27.2"),
        ("ios-test", [runtime("27.2", build="24A5000a")], "27.2"),
        ("ios-test", [runtime("27.2", available=False)], "27.2"),
        ("ios-test-compatibility", [runtime("27.2")], "26"),
        ("ios-test-compatibility", [runtime("26.0", build="23A5000a")], "26"),
    ],
)
def test_required_runtime_never_silently_falls_back(ios_runner, target, runtimes, required):
    result, calls = ios_runner(target, runtimes=runtimes)
    assert result.returncode != 0
    assert f"no available released iOS {required} simulator runtime" in result.stderr
    assert "Install one in Xcode Settings > Components" in result.stderr
    assert not calls


def test_explicit_simulator_can_opt_into_preview(ios_runner):
    devices = {"preview": [{"udid": "preview-id", "name": "iPhone 17", "isAvailable": True}]}
    result, calls = ios_runner(runtimes=[], devices=devices, IOS_SIMULATOR_ID="preview-id")
    assert result.returncode == 0, result.stderr
    assert "platform=iOS Simulator,id=preview-id" in calls["test"]


@pytest.mark.parametrize("wireless", [False, True])
@pytest.mark.parametrize(
    ("connected_ids", "requested", "expected_id", "error"),
    [
        (["new-phone"], "", "new-phone", ""),
        ([], "", "", "no connected, paired physical iPhone"),
        (["new-phone"], "old-phone", "", "not a connected, paired physical iPhone"),
        (["new-phone", "other-phone"], "", "", "more than one connected"),
        (["new-phone", "other-phone"], "other-phone", "other-phone", ""),
    ],
)
def test_phone_selection_ignores_unavailable_pairings(
    tmp_path: Path,
    connected_ids: list[str],
    requested: str,
    expected_id: str,
    error: str,
    wireless: bool,
) -> None:
    tools = tmp_path / "bin"
    tools.mkdir()
    jq = shutil.which("jq")
    assert jq is not None, "jq is required by the iOS wrapper"
    (tools / "jq").symlink_to(jq)
    inventory = tmp_path / "devices.json"
    inventory.write_text(
        json.dumps(
            {
                "result": {
                    "devices": [
                        {
                            "identifier": device_id,
                            "properties": {
                                "hardware": {
                                    "reality": "physical",
                                    "deviceType": "iPhone",
                                    "udid": device_id,
                                },
                                "connection": {
                                    "pairingState": "paired",
                                    "state": state,
                                },
                                "state": {"name": "iPhone (60)"},
                            },
                        }
                        for device_id, state in [("old-phone", "unavailable")]
                        + [(device_id, "disconnected" if wireless else "connected") for device_id in connected_ids]
                    ]
                }
            }
        )
    )
    _executable(tools / "xcodebuild", "exit 99\n")
    _executable(
        tools / "xcrun",
        """if [[ "$1 $2 $3" == "devicectl list devices" ]]; then
  cat "$PHONE_INVENTORY"
elif [[ "$1 $2 $3 $4" == "devicectl device info details" ]]; then
  jq --arg id "$6" '{result: (.result.devices[] | select(.identifier == $id)
    | .properties.connection.state = "connected")}' "$PHONE_INVENTORY"
else
  exit 99
fi
""",
    )
    repo = Path(__file__).resolve().parents[2]
    result = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "device"],
        env=os.environ
        | {
            "PATH": f"{tools}:/usr/bin:/bin",
            "PHONE_INVENTORY": str(inventory),
            "IOS_DEVICE_DRY_RUN": "1",
            "IOS_DEVICE_ID": requested,
        },
        text=True,
        capture_output=True,
        check=False,
    )
    if error:
        assert result.returncode == 1
        assert error in result.stderr
    else:
        assert result.returncode == 0, result.stderr
        assert f"({expected_id})" in result.stdout
        assert "Dry run only" in result.stdout


def test_screenshot_and_logs_capture_into_ios_artifacts(tmp_path: Path) -> None:
    tools = tmp_path / "bin"
    tools.mkdir()
    artifacts = tmp_path / "artifacts"
    booted = json.dumps(
        {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone 17", "udid": "SIM-BOOTED-1", "state": "Booted"},
                ]
            }
        }
    )
    _executable(
        tools / "xcrun",
        f"""if [[ "$1 $2 $3 $4" == "simctl list devices booted" ]]; then
  printf '%s\\n' '{booted}'
elif [[ "$1 $2" == "simctl io" && "$4" == "screenshot" ]]; then
  printf 'fake-png-%s' "$3" > "$5"
elif [[ "$1 $2" == "simctl spawn" && "$4" == "log" ]]; then
  printf 'simlog for %s window=%s\\n' "$3" "$7"
else
  echo "unexpected xcrun call: $*" >&2
  exit 99
fi
""",
    )
    repo = Path(__file__).resolve().parents[2]
    env = os.environ | {
        "PATH": f"{tools}:/usr/bin:/bin",
        "IOS_ARTIFACTS_DIR": str(artifacts),
        "IOS_SIMULATOR_ID": "",
        "IOS_LOG_WINDOW": "10m",
    }

    shot = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "screenshot"],
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )
    assert shot.returncode == 0, shot.stderr
    shot_path = Path(shot.stdout.strip())
    assert shot_path.parent == artifacts
    assert shot_path.read_text() == "fake-png-SIM-BOOTED-1"

    logs = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "logs"],
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )
    assert logs.returncode == 0, logs.stderr
    log_path = Path(logs.stdout.strip())
    assert log_path.parent == artifacts
    assert "simlog for SIM-BOOTED-1 window=10m" in log_path.read_text()


def test_screenshot_refuses_when_no_or_multiple_simulators_booted(tmp_path: Path) -> None:
    tools = tmp_path / "bin"
    tools.mkdir()
    _executable(
        tools / "xcrun",
        """if [[ "$1 $2 $3 $4" == "simctl list devices booted" ]]; then
  cat "$FAKE_BOOTED"
else
  exit 99
fi
""",
    )
    repo = Path(__file__).resolve().parents[2]

    none_file = tmp_path / "none.json"
    none_file.write_text(json.dumps({"devices": {}}))
    result_none = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "screenshot"],
        env=os.environ | {"PATH": f"{tools}:/usr/bin:/bin", "FAKE_BOOTED": str(none_file), "IOS_SIMULATOR_ID": ""},
        text=True,
        capture_output=True,
        check=False,
    )
    assert result_none.returncode == 1
    assert "no booted iOS simulator" in result_none.stderr

    two_file = tmp_path / "two.json"
    two_file.write_text(
        json.dumps(
            {
                "devices": {
                    "rt": [
                        {"name": "iPhone 17", "udid": "SIM-1", "state": "Booted"},
                        {"name": "iPhone 17 Pro", "udid": "SIM-2", "state": "Booted"},
                    ]
                }
            }
        )
    )
    result_two = subprocess.run(
        [repo / "scripts" / "ios-dev.sh", "screenshot"],
        env=os.environ | {"PATH": f"{tools}:/usr/bin:/bin", "FAKE_BOOTED": str(two_file), "IOS_SIMULATOR_ID": ""},
        text=True,
        capture_output=True,
        check=False,
    )
    assert result_two.returncode == 1
    assert "multiple booted iOS simulators" in result_two.stderr

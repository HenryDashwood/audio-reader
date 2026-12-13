#!/usr/bin/env python3
"""Replay live backend exchanges through frozen and current mobile clients."""

from __future__ import annotations

import argparse
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

CURRENT_SWIFT_SOURCES = (
    "ios/Hearful/API/APIModels.swift",
    "ios/Hearful/API/ArticleExport.swift",
    "ios/Hearful/API/ArticleProgress.swift",
    "ios/Hearful/API/HearfulAPI.swift",
    "ios/Hearful/API/HearfulAPI+Account.swift",
    "ios/Hearful/API/HearfulAPI+Discovery.swift",
    "ios/Hearful/API/HearfulAPI+Library.swift",
    "ios/Hearful/API/HearfulAPI+Newsletters.swift",
    "ios/Hearful/API/HearfulAPI+Progress.swift",
    "ios/Hearful/API/HearfulAPI+Voice.swift",
    "ios/Hearful/API/PodcastProgress.swift",
    "ios/Hearful/API/SubscriptionExport.swift",
    "ios/Hearful/API/SubscriptionImport.swift",
    "ios/Hearful/Voice/Conversation.swift",
)


def export_exchanges(test_path: str, env_var: str, destination: Path) -> None:
    subprocess.run(
        ["uv", "run", "pytest", test_path, "-q"],
        cwd=ROOT / "backend",
        check=True,
        env=os.environ | {env_var: str(destination)},
    )


def run_released_ios(work: Path) -> None:
    exchanges = work / "released-exchanges.json"
    export_exchanges("tests/test_released_client_contract.py", "MAGPIE_CONTRACT_OUTPUT", exchanges)
    binary = work / "check-released-ios"
    subprocess.run(
        [
            "swiftc",
            "-swift-version",
            "6",
            "-parse-as-library",
            *map(str, sorted((ROOT / "compatibility/ios-v1.4.1").glob("*.swift"))),
            str(ROOT / "compatibility/ClientSupport.swift"),
            str(ROOT / "compatibility/CheckClient.swift"),
            "-o",
            str(binary),
        ],
        check=True,
    )
    subprocess.run([str(binary), str(exchanges)], check=True)


def run_current_ios(work: Path, exchanges: Path) -> None:
    binary = work / "check-current-ios"
    subprocess.run(
        [
            "swiftc",
            "-swift-version",
            "6",
            "-parse-as-library",
            *(str(ROOT / rel) for rel in CURRENT_SWIFT_SOURCES),
            str(ROOT / "compatibility/CurrentClientSupport.swift"),
            str(ROOT / "compatibility/CheckCurrentClient.swift"),
            "-o",
            str(binary),
        ],
        check=True,
    )
    subprocess.run([str(binary), str(exchanges)], check=True)


def run_current_android(exchanges: Path) -> None:
    subprocess.run(
        [str(ROOT / "scripts/android-dev.sh"), "unit-test"],
        cwd=ROOT,
        check=True,
        env=os.environ
        | {
            "TEST": "com.henrydashwood.magpie.data.BackendContractReplayTest",
            "MAGPIE_CURRENT_CONTRACT_EXCHANGES": str(exchanges),
        },
    )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--target",
        choices=("ios", "android", "all"),
        default="ios",
        help="Which client suite to replay: ios (frozen v1.4.1 + current Swift), android (current Kotlin), or all.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> None:
    args = parse_args(argv)
    with tempfile.TemporaryDirectory(prefix="magpie-compatibility-") as directory:
        work = Path(directory)
        if args.target in ("ios", "all"):
            run_released_ios(work)
        current_exchanges = work / "current-exchanges.json"
        export_exchanges("tests/test_current_client_contract.py", "MAGPIE_CURRENT_CONTRACT_OUTPUT", current_exchanges)
        if args.target in ("ios", "all"):
            run_current_ios(work, current_exchanges)
        if args.target in ("android", "all"):
            run_current_android(current_exchanges)


if __name__ == "__main__":
    main()

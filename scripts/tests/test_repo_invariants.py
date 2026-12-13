"""Deterministic architectural and hygiene checks encoded from AGENTS.md.

Rather than relying on prose reminders alone, these invariants run in
`make backend-check` and CI so recurring mistakes fail fast.
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

ANDROID_MAIN = ROOT / "android/app/src/main/java/com/henrydashwood/magpie"
ANDROID_UI = ANDROID_MAIN / "ui"
SWIFT_APP_DIRS = (
    ROOT / "ios/Hearful",
    ROOT / "ios/HearfulShare",
    ROOT / "ios/HearfulControls",
)
PYTHON_PROD_FILES = (
    *sorted((ROOT / "backend/src").rglob("*.py")),
    *sorted((ROOT / "scripts").glob("*.py")),
)

# User-facing product brand mistakes use the standalone word "Hearful" rather
# than technical camelCase/kebab-case/reverse-DNS identifiers (e.g.
# HearfulArticleReadingMarker, com.henrydashwood.hearful.*, hearful-page).
_HEARFUL_BRAND_WORD = re.compile(r"(?<![A-Za-z0-9_.-])Hearful(?![A-Za-z0-9_.-])")

_PYTHON_SUPPRESSION = re.compile(
    r"#\s*(?:noqa(?::\s*[A-Z0-9,\s]+)?|ty:\s*ignore(?:\[[^\]]+\])?|type:\s*ignore(?:\[[^\]]+\])?)(?P<tail>.*)$"
)
_SWIFT_CONCURRENCY_ESCAPE = re.compile(r"@unchecked\s+Sendable|nonisolated\(unsafe\)")
_SWIFT_FORCE_OP = re.compile(r"\b(?:try|as)!")
_KOTLIN_SUPPRESSION = re.compile(r"@Suppress(?:Lint)?\([^)]*\)(?P<tail>.*)$")
_STRING_LITERAL = re.compile(r'"([^"\\]*(?:\\.[^"\\]*)*)"')


def _rel(path: Path) -> str:
    return path.relative_to(ROOT).as_posix()


def _has_preceding_comment(lines: list[str], index: int, comment_prefix: tuple[str, ...]) -> bool:
    """Return True when the immediately preceding non-blank line is a comment."""
    cursor = index - 1
    while cursor >= 0:
        stripped = lines[cursor].strip()
        if not stripped:
            return False
        if stripped.startswith(comment_prefix) or stripped.endswith("*/"):
            return True
        # Allow stacked annotations/attributes between a doc comment and its target.
        if stripped.startswith("@"):
            cursor -= 1
            continue
        return False
    return False


def _has_rationale_text(tail: str) -> bool:
    """Return True when inline text after a suppression contains an explanation."""
    cleaned = re.sub(r"^[\s\-:/#]+", "", tail).strip()
    return len(cleaned) >= 4


def test_android_ui_does_not_import_media3_or_playback_service() -> None:
    """android/AGENTS.md: playback belongs to the service, not UI composables."""
    forbidden = ("import androidx.media3.", "import com.henrydashwood.magpie.playback.PlaybackService")
    violations: list[str] = []
    for path in sorted(ANDROID_UI.rglob("*.kt")):
        for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            stripped = line.strip()
            if any(stripped.startswith(prefix) for prefix in forbidden):
                violations.append(f"{_rel(path)}:{line_no}: {stripped}")
    assert not violations, "Android UI composables must not import Media3 or PlaybackService directly:\n" + "\n".join(
        violations
    )


def test_swift_app_targets_forbid_force_try_and_force_cast() -> None:
    """Production Swift targets must handle errors/casts instead of using try! or as!."""
    violations: list[str] = []
    for directory in SWIFT_APP_DIRS:
        for path in sorted(directory.rglob("*.swift")):
            for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
                code = line.split("//", 1)[0]
                if _SWIFT_FORCE_OP.search(code):
                    violations.append(f"{_rel(path)}:{line_no}: {line.strip()}")
    assert not violations, "Remove force try!/as! from production Swift targets:\n" + "\n".join(violations)


def test_python_suppressions_include_rationale() -> None:
    """Every # noqa or # ty: ignore in production Python must explain why."""
    violations: list[str] = []
    for path in PYTHON_PROD_FILES:
        lines = path.read_text(encoding="utf-8").splitlines()
        for index, line in enumerate(lines):
            match = _PYTHON_SUPPRESSION.search(line)
            if not match:
                continue
            if _has_rationale_text(match.group("tail")) or _has_preceding_comment(lines, index, ("#",)):
                continue
            violations.append(f"{_rel(path)}:{index + 1}: {line.strip()}")
    assert not violations, (
        "Every Python suppression must explain why it is safe (inline or on the preceding line):\n"
        + "\n".join(violations)
    )


def test_swift_concurrency_escapes_include_rationale() -> None:
    """AGENTS.md: never silence Sendable or actor-isolation checks without explaining why."""
    violations: list[str] = []
    for directory in SWIFT_APP_DIRS:
        for path in sorted(directory.rglob("*.swift")):
            lines = path.read_text(encoding="utf-8").splitlines()
            for index, line in enumerate(lines):
                code, _, comment = line.partition("//")
                if not _SWIFT_CONCURRENCY_ESCAPE.search(code):
                    continue
                if _has_rationale_text(comment) or _has_preceding_comment(lines, index, ("//", "/*", "*")):
                    continue
                violations.append(f"{_rel(path)}:{index + 1}: {line.strip()}")
    assert not violations, (
        "Every @unchecked Sendable or nonisolated(unsafe) declaration must explain why access is safe:\n"
        + "\n".join(violations)
    )


def test_kotlin_suppressions_include_rationale() -> None:
    """Every @Suppress / @SuppressLint in Android production code must explain why."""
    violations: list[str] = []
    for path in sorted(ANDROID_MAIN.rglob("*.kt")):
        lines = path.read_text(encoding="utf-8").splitlines()
        for index, line in enumerate(lines):
            code = line.split("//", 1)[0]
            if not _KOTLIN_SUPPRESSION.search(code):
                continue
            match = _KOTLIN_SUPPRESSION.search(line)
            tail = match.group("tail") if match else ""
            if _has_rationale_text(tail) or _has_preceding_comment(lines, index, ("//", "/*", "*")):
                continue
            violations.append(f"{_rel(path)}:{index + 1}: {line.strip()}")
    assert not violations, (
        "Every Kotlin @Suppress/@SuppressLint in main must include a rationale comment:\n" + "\n".join(violations)
    )


def test_kotlin_main_forbids_force_non_null_operator() -> None:
    """Production Android Kotlin must handle nullability safely instead of using `!!`."""
    violations: list[str] = []
    for path in sorted(ANDROID_MAIN.rglob("*.kt")):
        for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            code = _STRING_LITERAL.sub('""', line.split("//", 1)[0])
            if "!!" in code:
                violations.append(f"{_rel(path)}:{line_no}: {line.strip()}")
    assert not violations, "Remove `!!` force-unwraps from Android main sources:\n" + "\n".join(violations)


def test_ui_copy_does_not_leak_internal_hearful_name() -> None:
    """AGENTS.md: user-facing copy and spoken strings must say Magpie, never Hearful."""
    copy_files = (
        *sorted((ROOT / "ios/Hearful/Views").rglob("*.swift")),
        *sorted((ROOT / "ios/Hearful/Voice").rglob("*.swift")),
        *sorted(ANDROID_UI.rglob("*.kt")),
        *sorted((ANDROID_MAIN / "voice").rglob("*.kt")),
        *sorted((ROOT / "backend/src/audioreader/commands").rglob("*.py")),
    )
    violations: list[str] = []
    for path in copy_files:
        for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            code = line.split("//", 1)[0]
            if path.suffix == ".py":
                code = code.split("#", 1)[0]
            for literal in _STRING_LITERAL.findall(code):
                if _HEARFUL_BRAND_WORD.search(literal):
                    violations.append(f"{_rel(path)}:{line_no}: {literal!r}")
    assert not violations, "User-facing copy and spoken strings must use Magpie instead of Hearful:\n" + "\n".join(
        violations
    )

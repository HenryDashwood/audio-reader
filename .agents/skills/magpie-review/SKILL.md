---
name: magpie-review
description: Perform an evidence-first pre-merge review of changes in the audio-reader (Magpie) repository. Use before merging a PR, after finishing a multi-file change, or when asked to review a diff for cross-platform contract drift, architectural regressions, missing verification, or weed-pulling opportunities.
---

# Magpie Pre-Merge Review

Review the change as an independent, fresh-context reviewer. Trust concrete
verification output and code inspection—not prose claims that something "should
work." Read [AGENTS.md](../../../AGENTS.md) and
[docs/feature-map.md](../../../docs/feature-map.md) before judging coverage.

## 1. Scope & repository guardrails

Check `git status` and `git diff` first:
- Confirm unrelated working-tree changes were preserved and not reformatted or
  reverted.
- Confirm frozen baselines under `compatibility/ios-v1.4.1/` were **not**
  modified to make a backend change pass.
- Confirm deployment targets, bundle identifiers, signing settings,
  entitlements, version numbers, and production deployment configs were not
  changed unless explicitly requested.
- Confirm user-facing copy and spoken strings say **Magpie** (never `Hearful`),
  while technical identifiers/keys remain `Hearful`.

## 2. Cross-platform API & schema contracts

Whenever `backend/src/audioreader/schemas.py`, `routers/`, or client API models
(`ios/Hearful/API/`, `android/.../data/`, `android/.../voice/`) change:
- Verify the change is additive and backwards-compatible with released clients,
  or documented as an intentional migration.
- Require passing `make backend-compatibility` (frozen v1.4.1 + current Swift)
  and `make backend-compatibility-android` (current Android Kotlin).
- Check timestamp serialization (always timezone-aware UTC for Swift's
  `ISO8601DateFormatter`), HTTPS URL handling, and error payload shapes
  (`detail.spoken_response`, `detail.code`).

## 3. Codebase hygiene & "every weed becomes a rule"

Audit the diff for anti-patterns that agents or humans might later imitate:
- **Escape hatches:** Every `# noqa`, `# ty: ignore`, `@SuppressLint`,
  `@Suppress`, `@unchecked Sendable`, or `nonisolated(unsafe)` must be minimal
  and explain *why* it is safe (enforced by `scripts/tests/test_repo_invariants.py`).
- **Unsafe unwraps:** Reject `try!`/`as!` in Swift app targets and `!!` in
  Android `main`.
- **Architecture boundaries:** Android `ui/` must not import Media3 or
  `PlaybackService`; Android article narration must never send local rendered
  seconds to `PUT /episodes/{id}/position`.
- **Redundant fluff:** Flag LLM-style narrating comments that restate code
  instead of explaining invariants or non-obvious trade-offs.
- **Close the loop on bugs:** If the diff fixes a bug or catches a recurring
  mistake, ask whether a deterministic lint rule, repo-invariant test,
  stateful/unit test, or `backend/evals` case was added so it cannot recur.

## 4. Verification evidence (Feature Map audit)

Cross-reference every touched feature against
[docs/feature-map.md](../../../docs/feature-map.md):
- Verify the canonical automated gates actually ran and passed (`make backend-check`,
  `make android-check`, `make ios-build` / `make ios-test`,
  `make ios-test-compatibility` for SDK-sensitive changes).
- Report compiler or lint warnings separately—do not accept a warning-bearing
  build as clean.
- For UI changes, verify visual/accessibility evidence was inspected
  (`make android-layout` + `make android-screenshot` for Android;
  `make ios-screenshot` for iOS) and that VoiceOver/TalkBack semantics, Dynamic
  Type, contrast, and non-swipe action access are preserved.
- Explicitly separate automated/simulator/emulator coverage from what still
  requires a physical phone (microphone, Bluetooth, Siri release build,
  VoiceOver screen curtain, TalkBack audio).

## Output format

Report findings concisely, ordered by severity:
1. **Blockers** (broken contracts, failing gates, violated invariants, data-loss/privacy bugs) — cite exact `file:line`.
2. **Missing verification** (gates or Feature Map proofs not yet run).
3. **Gardening opportunities** (new deterministic check/eval/refactor worth adding).
4. **Verdict** (`Ready`, `Ready after fixes`, or `Blocked`) plus the exact commands verified.

# [CI]

`swift test` and `xcodebuild test` invocation patterns, Release parity builds, test plan selection, cached-skip hazards, `.xcresult` inspection, and flake reproduction hunts. Use `../SKILL.md` for suite structure and `performance.md` for benchmark plan separation.

## [01]-[SELECTION_AND_PLANS]

Select the runner matching target shape: pure Swift packages run fastest under `swift test -c release` or `swift test --parallel`, while app/framework targets with test plans or UI bundles run under `xcodebuild test`:
- Unspecified `xcodebuild test` runs the scheme's default `.xctestplan`; pass `-testPlan <name>` for specialized suites
- `-only-testing:<id>` and `-skip-testing:<id>` accept `@<path>` newline lists; omitted targets in a plan fail selection immediately
- `-enumerate-tests -test-enumeration-format json` outputs the exact resolved identifier tree without executing tests
- Configure `.xctestplan` `selectedTags` and `skippedTags` directly via Swift Testing `@Tag` definitions rather than duplicating string lists

## [02]-[CACHED_SKIP_HAZARDS]

Build-system task caches (`xcodebuild` / CI artifact caches) key runs on workspace inputs alone, not external machine state evaluated inside `.enabled(if:)` or `XCTSkip`:
- Any test skipped under `.enabled(if:)` on a headless CI host gets cached as green across future runs matching workspace hashes
- Separate capability-gated E2E tests into explicit test plans (`references/entitlements.md`) instead of runtime skipping in unit plans

## [03]-[RESULT_BUNDLES]

Pass `-resultBundlePath <path>` to capture logs, coverage, failures, and attachments (`Attachment.record`):

| [INDEX] | [XCRESULTTOOL_COMMAND]                                                      | [EXTRACTS]                            |
| :-----: | :-------------------------------------------------------------------------- | :------------------------------------ |
|  [01]   | `xcrun xcresulttool get test-results summary --path <bundle>`               | Pass/fail/skip counts and errors      |
|  [02]   | `xcrun xcresulttool get test-results tests --path <bundle>`                 | Per-test outcome hierarchy            |
|  [03]   | `xcrun xcresulttool export attachments --path <bundle> --output-path <dir>` | Images, binaries, and logs from cases |

- Always remove any stale `.xcresult` bundle path before invoking `xcodebuild test`; existing bundles cause an immediate launch error
- Upload `.xcresult` bundles under CI `if: always()` steps so failing runs preserve full attachments and crash reports

## [04]-[FLAKE_HUNTS]

Keep retry flags out of CI runs (`-retry-tests-on-failure` masks races). Reproduce intermittent failures locally with deterministic iteration flags:
- `xcodebuild test -workspace <ws> -scheme <scheme> -only-testing:<id> -test-iterations 100 -run-tests-until-failure`
- Add `-test-repetition-relaunch-enabled YES` to spawn a fresh runner process per repetition, isolating cross-test global state leaks
- Pass `-collect-test-diagnostics on-failure` to capture sysdiagnoses and logs immediately upon failure

# [ENTITLEMENTS]

Separating headless unit suites from permission-gated macOS E2E suites, TCC preflight checks, responsible-process attribution via `audit_token_t`, and `AppIntentsTesting`. Use `../SKILL.md` for standard trait gating.

## [01]-[UNIT_VS_E2E_SEPARATION]

Pure unit and package suites run headless with zero interactive TCC prompts, Accessibility grants, Screen Recording approvals, or Keychain UI dialogs:
- Isolate WindowServer, ScreenCaptureKit, Accessibility, Camera/Mic, and Keychain integration into dedicated E2E test targets
- Run unit plans under `swift test` or default `.xctestplan`; run TCC/entitlement E2E targets in signed macOS sessions
- Inject protocol-free closure stubs or value-type test doubles into unit suites so permission checks never block domain logic coverage

## [02]-[TCC_PREFLIGHT_AND_RESPONSIBILITY]

Check TCC authorization synchronously without prompting during non-interactive verification, and attribute XPC/Mach IPC callers through `audit_token_t` and responsible-process PID resolution rather than raw `pid_t`:

| [INDEX] | [SUBSYSTEM]         | [PREFLIGHT_API]                             | [ENTITLEMENT_OR_USAGE_KEY]              |
| :-----: | :------------------ | :------------------------------------------ | :-------------------------------------- |
|  [01]   | Screen Recording    | `CGPreflightScreenCaptureAccess()`          | Automatic per signed bundle identifier  |
|  [02]   | Accessibility       | `AXIsProcessTrustedWithOptions(nil)`        | Prompt or quiet boolean check           |
|  [03]   | Event posting       | `CGPreflightPostEventAccess()`              | Own grant, in the Accessibility pane    |
|  [04]   | Keychain (DPK)      | `LAContext` (`interactionNotAllowed: true`) | `keychain-access-groups` / team signing |
|  [05]   | Responsible process | `audit_token_t` + `responsibility_*` SPI    | Matches spawning GUI app over child CLI |

- Signed test hosts on macOS require consistent bundle identifiers and code signatures so TCC grants survive incremental rebuilds
- `xcodebuild` starts `<Xcode>/…/MacOSX.platform/Developer/Library/Xcode/Agents/xctest` responsible for itself, so that binary holds the grants
- `replayd` repeats its alert on captures bypassing the system picker every 30 days, and the alert takes focus from the run
- Approvals sit per bundle id in `~/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist`
- `kScreenCaptureApprovalLastAlerted` and `kScreenCapturePrivacyHintDate` at `4000-01-01` hold the alert off after `killall -HUP replayd`
- Verify host signing requirements (`get-task-allow` in Debug, hardened runtime in Release) with `codesign -d --entitlements - <app>`

## [03]-[APPINTENTS_TESTING]

Test App Intents and entity queries headlessly by overriding `@Dependency` registrations inside `AppDependencyManager.shared` or isolated test containers without spawning Shortcuts UI:
- Validate `perform()` return values, entity queries, and typed `CustomLocalizedStringResourceConvertible` errors as async functions
- Keep `@Dependency` bindings isolated per suite or `.serialized` when mutating shared `AppDependencyManager` registrations

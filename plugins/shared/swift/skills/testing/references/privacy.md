# [PRIVACY]

Covers macOS privacy grants (TCC) that library code checks and suites read the answers of, and screen capture approvals an install step writes.

## [01]-[SERVICES]

Services library code checks take one check call and one request call each:

| [INDEX] | [SERVICE]       | [CHECK]                            | [REQUEST]                                          |
| :-----: | :-------------- | :--------------------------------- | :------------------------------------------------- |
|  [01]   | `Accessibility` | `AXIsProcessTrusted()`             | `AXIsProcessTrustedWithOptions`, prompt option set |
|  [02]   | `PostEvent`     | `CGPreflightPostEventAccess()`     | `CGRequestPostEventAccess()`                       |
|  [03]   | `ScreenCapture` | `CGPreflightScreenCaptureAccess()` | `CGRequestScreenCaptureAccess()`                   |

- Tests call checks alone, through the library members under test, as a prompt takes focus

## [02]-[CLIENTS]

tccd judges the responsible process, which is the caller itself unless another process launched it as its own:
- `responsibility_get_pid_responsible_for_pid` names that process, and a missing-grant reason states whether the caller or its responsible parent lacks the grant
- `xcodebuild` starts `<Xcode>/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest` responsible for itself

## [03]-[TESTS]

Missing grants fail an act with the module error, its reason naming the grant and its System Settings pane:
- Accessibility reads map `AXError.apiDisabled` to a missing Accessibility grant while `AXIsProcessTrusted()` is false
- Reasons of a parent lacking the grant name the responsible process holding none
- Assertions match the reason case on the error `#expect(throws:)` returns where a test asserts the refusal itself

## [04]-[SCREEN_CAPTURE_ALERTS]

replayd alerts on screen captures that bypass the system picker, ScreenCaptureKit captures included, and the alert takes focus:
- Approvals sit in `~/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist`, one dictionary per client
- Dictionaries hold `kScreenCaptureApprovalLastAlerted` and `kScreenCapturePrivacyHintDate`, and dates at `4000-01-01` hold off the alert
- Install steps holding off the alert write a row per installed app's bundle id, then send `HUP` to a running replayd

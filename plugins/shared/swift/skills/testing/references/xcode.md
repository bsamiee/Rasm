# [XCODE]

`xcodebuild` runs tests that need a host app, a simulator, a signature, or a Metal library Xcode builds. Its text output is for progress, and its result bundle holds every failure.

## [01]-[SELECTION]

Test products from `build-for-testing` run in any folder, so one build serves many selections. Use `swift:build` for test products:

```sh
xcodebuild test-without-building -testProductsPath <build>.xctestproducts -destination 'platform=macOS' -resultBundlePath <run>.xcresult \
  -only-testing:'<Target>/<Suite>/<test>()'
```

- Swift Testing identifiers keep their parentheses and labels (`readsAPort(text:expected:)`), and XCTest ones have neither
- `-enumerate-tests -test-enumeration-style flat` beside a `-destination` prints each identifier as `-only-testing` takes it, and runs nothing
- `-only-testing:@<path>` and `-skip-testing:@<path>` read a file of identifiers, one a line, so a job reruns a failure list as given
- `-resultBundlePath` fails for a path that exists, so each run names a new one
- Plans select by `selectedTags` and `skippedTags`, so a tag on a suite moves it between plans with no edit to their files

## [02]-[PLANS]

Test plans hold the environment a run needs (`SWIFT_BACKTRACE`, Metal validation), as a shell variable reaches no test process:

```json
{
  "configurations": [{ "id": "<uuid>", "name": "<name>", "options": {} }],
  "defaultOptions": {
    "environmentVariableEntries": [{ "key": "MTL_SHADER_VALIDATION", "value": "1" }],
    "parallelizationMode": "swiftTestingOnly",
    "testInteropMode": "strict",
    "testTimeoutsEnabled": true
  },
  "testTargets": [{ "target": { "containerPath": "container:<project>", "identifier": "<Target>", "name": "<Target>" } }],
  "version": 1
}
```

- Each configuration reruns every selected test, so a plan holds one configuration with its environment in `defaultOptions`
- Sanitizers are `xcodebuild` switches (`-enableAddressSanitizer YES`, `-enableThreadSanitizer YES`), as Address and Thread refuse one process
- `testInteropMode` (`none`, `limited` by default, `complete`, `strict`) decides if XCTest API in a Swift Testing test warns, fails, or traps
- `parallelizationMode: swiftTestingOnly` parallelizes Swift Testing in one process and clones no runner, and `-parallel-testing-enabled` overrides it
- `testTimeoutsEnabled: true` caps each test at the execution allowance (10 minutes when unset), and `.timeLimit` tightens it per test
- `TEST_RUNNER_<NAME>=<value>` before `xcodebuild` sets `<NAME>` in the test process for one run, without an edit to a plan
- Tests needing a grant, a device, or a person stand in a plan that a machine holding them runs, as a skip elsewhere reads as green
- Build caches keyed by source files replay a green result, so a test reading machine state (a GPU, a grant, an installed app) runs uncached

## [03]-[RESULTS]

`xcresulttool` reads a bundle as JSON, and a failure starts from its summary:

```sh
xcrun xcresulttool get test-results summary --path <run>.xcresult --compact
xcrun xcresulttool get test-results test-details --path <run>.xcresult --test-id '<Suite>/<test>()' --compact
xcrun xcresulttool export attachments --path <run>.xcresult --output-path <folder> --only-failures
```

| [INDEX] | [FIELD]                                       | [READ_AS]                                                             |
| :-----: | :-------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `result` is `unknown`, no tests counted       | Run ended before its tests, so its build log or runner launch decides |
|  [02]   | `testFailures[].testIdentifierString`         | Identifier `--test-id` takes, and `-only-testing` after `<Target>/`   |
|  [03]   | `failureText` opens with `Crash:`             | Trap or signal, with its `.ips` report under `export attachments`     |
|  [04]   | `Arguments` nodes in `get test-results tests` | Each case of a parameterized test, failed one included                |
|  [05]   | `Runtime Warning` nodes                       | Main thread checker and similar findings, which fail no test          |
|  [06]   | `skippedTests` above what a plan expects      | Condition traits refused this machine                                 |

- `Restarting after unexpected exit, crash, or test timeout` follows a process that ended, and tests it had started without a result are the suspects
- `export attachments` writes a `manifest.json` naming the test each file came from
- `compare <run>.xcresult --baseline-path <earlier>.xcresult --test-failures` separates a new failure from a standing one
- `export diagnostics --output-path <folder>` writes what the test process printed, a trap's text included
- `get build-results` holds compiler errors of a run with no tests
- Bundles without an `Info.plist` come from a run killed before it ended, and every `get` refuses them

## [04]-[REPETITION]

Intermittent failures reproduce under repetition, and each option decides when it stops:

```sh
xcodebuild test-without-building -testProductsPath <build>.xctestproducts -destination 'platform=macOS' \
  -only-testing:'<Target>/<Suite>/<test>()' -test-iterations 500 -run-tests-until-failure
```

- `-test-repetition-relaunch-enabled YES` starts a process for each repetition, so a failure that goes away came from state an earlier one left
- Runs of one test hide overlap with its neighbors, so a failure seen only in whole runs repeats the suite
- `-retry-tests-on-failure` reports a test that failed and then passed as passed, so continuous integration leaves it out
- `-collect-test-diagnostics never` skips the system diagnosis and log archive a failure otherwise collects
- Jobs upload the result bundle on failure as well, as their text log holds no attachment and no crash report

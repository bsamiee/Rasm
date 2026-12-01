# [CI]

Covers `xcodebuild test` runs on a Mac and in a CI job on a hosted macOS runner.

## [01]-[SELECTION]

`xcodebuild test` runs the tests its scheme, test plan, and selection options name (`xcodebuild -help`):
- Runs naming no `-testPlan` take the scheme's default plan alone, and `-testPlan <name>` takes another plan the scheme references
- `-only-testing` reaches no target outside the selected plan or marked skipped in the scheme, failing with "isn't a member of the specified test plan or scheme"
- `-only-testing` and `-skip-testing` also take `@<path>`, a file of newline-delimited identifiers composing with inline ones
- `-enumerate-tests` lists the tests the same command selects, as identifiers `-only-testing` takes, and runs none, `-test-enumeration-format json` for machine output
- Test plans select or skip tests by identifier (`selectedTests`, `skippedTests`) and by Swift Testing tag (`selectedTags`, `skippedTags`), keys of Xcode's `IDEFoundation`

## [02]-[SKIPS]

Task caches keying a test run by its inputs store a skipped test as a pass:
- Cache inputs (workspace files, `Package.resolved`, `xcodebuild -version`, compiler and SDK builds) hold no workflow file and no machine state a skip condition reads
- Skipped green results restore on every later run with those inputs

## [03]-[RESULT_BUNDLES]

Each `xcodebuild test` run writes a result bundle:
- `-resultBundlePath` writes build logs, test results, coverage, attachments, and diagnostic logs, creating its parent folders (`man xcodebuild`)
- Bundles take one path per run, named by scheme, test plan, and configuration, under `<artifacts>`
- `xcodebuild` exits with an error where the path exists (`man xcodebuild`), so each run first removes a bundle a checkout or cache restore left
- Cached runs declare the bundles as outputs, so a cache hit restores the bundle of the run it replays
- CI jobs upload `<artifacts>/**/*.xcresult` in a step under `if: always()`, which runs past a red test step
- `upload-artifact` uploads a matched folder with every descendant and skips names opening with `.` below its search root (`@actions/glob`)

`gh run download <run> -n <artifact>` fetches a run's uploaded bundles, and `xcrun xcresulttool` reads each bundle (`xcresulttool help`):

| [INDEX] | [SUBCOMMAND]                                                             | [PRINTS]                                |
| :-----: | :----------------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | `get test-results summary --path <bundle>`                               | Result, counts, skipped count, failures |
|  [02]   | `get test-results tests --path <bundle>`                                 | Each test with its result               |
|  [03]   | `export attachments --path <bundle> --output-path <dir> --only-failures` | Attachments of failing tests            |

## [04]-[FLAKES]

CI runs pass no repetition or retry option to `xcodebuild test`:
- Hunts reproduce a red CI test on a Mac: `xcodebuild test -workspace <workspace> -scheme <scheme> -only-testing:<id> -test-iterations <n> -run-tests-until-failure`
- `-run-tests-until-failure` stops at the first failure, after 100 iterations where `-test-iterations` is absent (`xcodebuild -help`)
- `-test-repetition-relaunch-enabled YES` starts each repetition in a new process, so a failure it ends names process state one repetition leaves
- `-collect-test-diagnostics on-failure` adds sysdiagnoses and log archives to a hunt's bundle (`man xcodebuild`)
- `-retry-tests-on-failure` excludes `-run-tests-until-failure` (`man xcodebuild`) and stays out of CI runs and hunts

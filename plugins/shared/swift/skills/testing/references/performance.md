# [PERFORMANCE]

Performance cases measure on the owner's Mac through XCTest metrics, and hosted runs check cost through counts that hold on every machine.

## [01]-[CASES]

Swift Testing declares no measuring member, and `.timeLimit` ends a hung test without judging its cost. Measurement runs in an `XCTestCase` subclass through `measure(metrics:options:block:)`:
- Package test targets link XCTest with no dependency row, so `import XCTest` sits beside `import Testing` in any test target
- Performance classes sit alone in target `<Module>PerformanceTests`, which a test plan selects whole, and no Swift Testing test shares their process
- Blocks are synchronous and non-escaping, so they hold a parse, fold, walk, or encode, and setup runs before `measure`

```swift
final class TailPerformanceTests: XCTestCase {
    func testTailReadsTheLastLinesOfALargeLog() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let log = folder.appending(component: "server.log")
        try Data((0..<1_000_000).map { index in "line \(index)\n" }.joined().utf8).write(to: log)
        let options = XCTMeasureOptions.default
        options.iterationCount = 10
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(limitingToCurrentThread: true), XCTMemoryMetric()], options: options) {
            _ = Tail.lines(of: log, limit: 10_000, where: { _ in true })
        }
    }
}
```

`Tail.lines` reads a log backward from its end, and the file is written once, outside every iteration.

## [02]-[METRICS]

Each metric reports values named as the test report shows them:

| [INDEX] | [METRIC]                                        | [REPORTS]                                      |
| :-----: | :---------------------------------------------- | :--------------------------------------------- |
|  [01]   | `XCTClockMetric()`                              | Clock Monotonic Time                           |
|  [02]   | `XCTCPUMetric(limitingToCurrentThread: true)`   | CPU Instructions Retired, CPU Cycles, CPU Time |
|  [03]   | `XCTCPUMetric()`                                | Same values over the whole process             |
|  [04]   | `XCTMemoryMetric()`                             | Memory Physical, Memory Peak Physical          |
|  [05]   | `XCTStorageMetric()`                            | Disk Logical Writes                            |
|  [06]   | `XCTOSSignpostMetric(subsystem:category:name:)` | Duration of one signpost interval              |

- Metric arrays are non-empty, and XCTest copies each metric for every iteration through `NSCopying`
- `limitingToCurrentThread: true` counts the thread running the block alone, with lower variance than the process form for single-threaded work
- Instructions retired vary least between runs of one Mac and differ between CPU designs, so reports compare on one Mac alone
- `XCTOSSignpostMetric` strings match the subsystem and category of the emitter's `OSSignposter` and the name of its interval
- `XCTApplicationLaunchMetric`, `XCTHitchMetric`, and each `init(application:)` form read an `XCUIApplication`, which only a UI testing bundle drives, and a Swift package declares none

## [03]-[OPTIONS]

`XCTMeasureOptions` sets how each block runs:
- `iterationCount` defaults to 5, and XCTest invokes the block once more and discards that first iteration as an outlier
- `invocationOptions` defaults to `[]`, measuring from the block's start to its end
- `[.manuallyStart, .manuallyStop]` measures from `startMeasuring()` to `stopMeasuring()`, so per-iteration setup and teardown run unmeasured
- Under manual start, each iteration calls `startMeasuring()` once and `stopMeasuring()` at most once, as a second call fails the test
- `XCTMeasureOptions.default` builds a new set of recommended options on each read, so a test sets fields on its own value

## [04]-[BASELINES]

Baselines record one Mac's accepted averages, and Xcode writes them from a test report's set-baseline action, as `xcodebuild` has no option that records one:
- Xcode project unit-test targets keep them under `<project>.xcodeproj/xcshareddata/xcbaselines/<target id>.xcbaseline/`, which a build copies into its test bundle
- Package test targets write them under `.swiftpm/xcode/xcshareddata/xcbaselines/<TestTarget>.xcbaseline/`, and no build copies them
- `Info.plist` maps each run destination UUID under `runDestinationsByUUID` to a `localComputer` record (model code, CPU kind, core counts, clock speeds, platform) and a `targetArchitecture`
- `<UUID>.plist` keys `classNames` by class, test method, and metric identifier to a `baselineAverage` with optional `maxPercentRegression`, `maxPercentRelativeStandardDeviation`, `maxRegression`, and `maxStandardDeviation`
- Test harnesses take the record matching the running Mac and architecture from `Contents/Resources/xcbaselines` of a test bundle, which package targets lack
- Runs matching no record measure, report, and pass under the default `TREAT_MISSING_BASELINES_AS_TEST_FAILURES = NO`
- Value `YES` fails every package performance case with "No baseline average for" its metric
- Package performance cases have no stored record, so a change compares by the report of an earlier run on the same Mac

## [05]-[HOSTED_RUNS]

Hosted runners measure other machines, so performance targets stay out of every hosted run and its cached result:
- Schemes reference a performance plan, holding each `<Module>PerformanceTests` target, beside the default plan
- CI runs the default plan alone, and `xcodebuild test -testPlan <plan>` measures the performance plan on the owner's Mac on every run, uncached
- Test targets join a plan by name, so a target absent from both plans never runs

Other forms of leaving cases out fail one of those conditions:

| [INDEX] | [FORM]                                        | [OUTCOME]                                                                        |
| :-----: | :-------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `-skip-testing:<target>` in the CI step       | Flag reaching every test run of that step                                        |
|  [02]   | Testable marked `skipped="YES"` in scheme     | Target unreachable by `-only-testing` on every machine                           |
|  [03]   | `XCTSkip` under a CI variable                 | Skip reported, a task cache storing the run as green                             |
|  [04]   | Performance class in a functional test target | Swift Testing tests in the measured process, plan split by a hand-kept test list |
|  [05]   | Performance target in the default plan        | Hosted run passing with no baseline                                              |

## [06]-[COUNTS]

Hosted runs check cost through a count that is the same on every machine, with a relation oracle over input size:
- Operation counts: a member taking a closure (`where:`, a comparator, a pricing function) has its calls counted by the closure the test passes
- Cost relations: the count at `n` and at `k·n` states the bound (equal for work bounded by a limit, `k` times for one pass, more for a repeated walk)
- Retained blocks: `blocks_in_use` of `malloc_zone_statistics(nil, &statistics)` before and after a warmed call counts blocks it leaves live
- Heap reads run in an `#expect(processExitsWith:)` body, as parallel tests share one heap, and return through `\.standardOutputContent`

```swift
@Test
func tailFiltersOnlyTheLinesItKeepsWhateverTheFileLength() throws {
    let calls: [Int] = try [100, 10_000].map { length in
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appending(component: "server.log")
        try Data((0..<length).map { index in "line \(index)\n" }.joined().utf8).write(to: log)
        var count = 0
        _ = Tail.lines(of: log, limit: 10) { _ in
            count += 1
            return true
        }
        return count
    }
    #expect(calls == [10, 10])
}
```

`Tail.lines` stops at its limit while reading backward, so a file a hundred times longer calls `where:` as often, and a rewrite reading every line first turns the second count red.

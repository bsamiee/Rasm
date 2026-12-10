---
name: testing
description: "Use when writing, running, or reviewing Swift tests, covering Swift Testing suites, TestScoping, clocks, exit tests, snapshots, macro tests, Metal oracles, and CI"
---

# [SWIFT_TESTING]

Swift 6.4 test suites under Swift Testing, `Clocks`, `CustomDump`, `PropertyBased`, `SnapshotTesting`, and `Benchmark`. Use `code:test` for oracle selection, test doubles, and test-first structure.

Select the owning module before hand-rolling assertions or doubles:

| [INDEX] | [CAPABILITY]                       | [MODULES]                                                            |
| :-----: | :--------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Suites, traits, exit tests, images | `Testing` (with `AppKit`, `CoreGraphics`, `CoreImage`, `Foundation`) |
|  [02]   | Structural equality diffs          | `CustomDump` (`expectNoDifference`)                                  |
|  [03]   | Shrinking property checks          | `PropertyBased`                                                      |
|  [04]   | Deterministic clocks               | `Clocks` (`ImmediateClock`, `TestClock`)                             |
|  [05]   | Library issue forwarding           | `IssueReportingTestSupport`                                          |
|  [06]   | Macro AST expansion checks         | `SwiftSyntaxMacrosTestSupport`                                       |
|  [07]   | Visual and text snapshot oracles   | `SnapshotTesting`                                                    |
|  [08]   | Throughput and hardware counters   | `Benchmark`, `XCTest` (`XCTMetric` in dedicated performance plans)   |

[REFERENCES]:
- [01]-[GENERATED](references/generated.md): `PropertyBased` generators, `.fixedSeed`, shrinking, `Xoshiro` random injection
- [02]-[PERFORMANCE](references/performance.md): `Benchmark` P90 gates, `MTL4CounterHeap`, deterministic cost counts, `XCTMetric` plans
- [03]-[CI](references/ci.md): `xcodebuild` test plans, `-enumerate-tests`, cached-skip hazards, `.xcresult` inspection, flake hunts
- [04]-[ENTITLEMENTS](references/entitlements.md): Unit vs E2E separation, TCC preflight, `audit_token_t`, `AppIntentsTesting`

## [01]-[SUITES_AND_TRAITS]

Swift Testing constructs one fresh suite instance per `@Test` and executes tests concurrently. Prefer `struct` suites; use `final class` or `actor` strictly when synchronous `deinit` or `isolated deinit` cleanup is needed, and extract shared per-test fixtures into `TestScoping` traits bound to `@TaskLocal` storage:

```swift
enum TestWorkspace {
    @TaskLocal static var root: URL = FileManager.default.temporaryDirectory
}

struct TemporaryWorkspaceTrait: TestTrait, SuiteTrait, TestScoping {
    @concurrent
    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @concurrent @Sendable () async throws -> Void,
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) } }
        try await TestWorkspace.$root.withValue(folder) { try await function() }
    }
}
```

| [INDEX] | [TRAIT]                               | [BEHAVIOR]                                                 |
| :-----: | :------------------------------------ | :--------------------------------------------------------- |
|  [01]   | `.timeLimit(.minutes(n))`             | Cancels hung tests and records `timeLimitExceeded`         |
|  [02]   | `.serialized`                         | Orders suite tests sharing process-wide state              |
|  [03]   | `.enabled(if:)` / `.disabled(if:)`    | Gates runs on missing capability outside test-code control |
|  [04]   | `.bug("...", id: "...")`              | Links known defects asserted under `withKnownIssue`        |
|  [05]   | `.tags(...)`                          | Filters groups via `@Tag static var` identifiers           |
|  [06]   | `.compactMapIssues` / `.filterIssues` | Enriches diagnostic context; never drops real failures     |

- Author unit tests with Swift Testing (`@Test`/`@Suite`), keeping `XCTestCase` in isolated `XCTMetric` plans (`references/performance.md`)
- Keep unit suites free of live app launches, window-server mutations, or shared paths (`homeDirectoryForCurrentUser`) outside UUID temp folders
- Add `@MainActor` strictly to UI/AppKit tests rather than entire suites so pure logic continues executing in parallel
- Report teardown cleanup errors through `Issue.record(error)` in place of `try?`

## [02]-[EXPECTATIONS_AND_ARGUMENTS]

Select the expectation primitive matching failure continuation, structural comparison, and typed error inspection:

| [INDEX] | [ASSERTION]                                     | [BEHAVIOR]                                              |
| :-----: | :---------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `try #require(expr)` / `try #require(optional)` | Halts current test case immediately when false or `nil` |
|  [02]   | `#expect(expr, comment)`                        | Records issue and evaluates remaining assertions        |
|  [03]   | `expectNoDifference(got, want)`                 | Emits structural line-diff via `CustomDump`             |
|  [04]   | `let err = #expect(throws: MyError.self) { }`   | Captures typed error value for `Reason` assertions      |
|  [05]   | `#expect(throws: exactError) { }`               | Checks `Equatable` equality against exact thrown value  |
|  [06]   | `withKnownIssue("...", isIntermittent: false)`  | Asserts known bug stays failing until resolved          |
|  [07]   | `try Test.cancel("...")`                        | Ends a running test as cancelled, without a failure     |

```swift
@Test(arguments: [-10, -1])
func rejectsNegativeOrderCounts(count: Int) {
    let note = Comment("order count=\(count)")
    let failure = #expect(throws: PricingError.self, note) {
        try validateMinimumOrder(count: count)
    }
    #expect(failure?.code == "negativeCount", note)
}
```

- Runners re-execute one case when each argument is `CustomTestArgumentEncodable`, `Encodable`, or `RawRepresentable` or `Identifiable` over one
- Capture returned errors from `let err = #expect(throws: E.self) { ... }` in place of deprecated `performing:throws:` overloads
- `#expect(a == b)` reports both operands, and a boolean bound first reports `same → false`, so its `Comment` carries the values
- Depend on `IssueReportingTestSupport` in test targets so library `reportIssue` calls record Swift Testing failures

## [03]-[ASYNC_AND_CLOCKS]

Async tests observe events directly through `confirmation`, `AsyncStream` spies, cancellation barriers, and injected `Clock<Duration>` values without arbitrary `Task.sleep` delays:

```swift
@Test func debouncedDispatchEmitsAfterClockAdvance() async throws {
    let clock = TestClock()
    let (stream, continuation) = AsyncStream<Int>.makeStream()

    await confirmation("emits debounced count", expectedCount: 1) { confirm in
        let worker = Task {
            for await _ in stream.prefix(1) {
                try await clock.sleep(for: .milliseconds(50))
                confirm()
            }
        }
        continuation.yield(1)
        await clock.advance(by: .milliseconds(50))
        _ = try? await worker.value
    }
}
```

- Pass `Date` and `some Clock<Duration>` over `Date.now` or `Task.sleep`, injecting `ImmediateClock` or `TestClock` (`advance(by:)`)
- `ImmediateClock.now` moves to each sleep's deadline, so a test asserts the waited time from it
- `confirmation` counts until its body returns, so the body awaits the work calling `confirm`
- Model "work stays pending until cancelled" via `withCheckedContinuation` or indefinite `clock.sleep` with cancellation checks
- Finish spy `AsyncStream` continuations after the act phase before reading collected counts so zero-event assertions stay exact

## [04]-[EXIT_TESTS_ATTACHMENTS_AND_SPECIALS]

Test crashing preconditions in isolated child processes with `#expect(processExitsWith:observing:)`, record artifacts into `.xcresult`, expand macros with `assertMacroExpansion`, snapshot views with `SnapshotTesting`, and verify Metal 4 kernels against CPU oracles under GPU validation flags:

```swift
@Test func capturesTrapDiagnosticAndBytesAttachment() async {
    let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
        preconditionFailure("negative capacity")
    }
    let stderr = result.map { String(decoding: $0.standardErrorContent, as: UTF8.self) } ?? ""
    #expect(stderr.contains("negative capacity"))
    Attachment.record(Data(stderr.utf8), named: "trap-stderr.txt")
}
```

- Capture only `Codable & Sendable` values inside `#expect(processExitsWith:)` closures; check `.exitCode(c)`, `.signal(s)`, `.failure`, or `.success`
- Record `CGImage`, `NSImage`, `CIImage`, `Data`, or JSON `Encodable` attachments via `Attachment.record(_:named:as:)`
- Verify custom `SwiftSyntaxMacros` expansions with `assertMacroExpansion` checking expanded AST text and `DiagnosticSpec` positions
- Pair `MTL_DEBUG_LAYER=1` and `MTL_SHADER_VALIDATION=1` in Metal tests, comparing GPU readbacks against CPU oracles within tight tolerances
- Separate host-permissioned UI/TCC suites into dedicated E2E targets (`references/entitlements.md`); keep unit packages fast under `swift test`

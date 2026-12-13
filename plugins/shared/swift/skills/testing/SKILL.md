---
name: testing
description: "Use when writing, running, or reviewing Swift tests, covering which tests to keep, Swift Testing suites, traits, expectations, arguments, controlled time and executors, streams, actors, cancellation, doubles, exit tests, attachments, tag selection, generated inputs, snapshots, hosted views and UI tests, macro tests, Metal shaders, benchmarks, and failure output of swift test and xcodebuild"
---

# [SWIFT_TESTING]

Tests under Swift Testing, run by `swift test` or `xcodebuild`. Stated behavior holds in Swift 6 language mode with every upcoming feature, strict memory safety, and warnings as errors. Swift Testing 6.5 members (`.taskLocal`, `#Testing::sourceLocation`, encoded attachments, tag filters) come with the Swift 6.5 toolchain, as Xcode 27.3 links Swift Testing 6.4. Use `code:test` for oracle choice and test-first order, `swift:coding` for code rules that tests keep, `swift:build` for manifests and test products, and `swift:debugging` for a failure with no cause in its output or a sanitizer run.

Tests use each module below before a hand-written equivalent:

| [INDEX] | [FIELD]                          | [MODULES]                                     | [PACKAGE]                            |
| :-----: | :------------------------------- | :-------------------------------------------- | :----------------------------------- |
|  [01]   | Suites, expectations, exit tests | `Testing`                                     | Toolchain                            |
|  [02]   | Differences in large values      | `CustomDump` (`expectNoDifference`)           | `pointfreeco/swift-custom-dump`      |
|  [03]   | Neighbors and running states     | `Algorithms` (`adjacentPairs`, `reductions`)  | `apple/swift-algorithms`             |
|  [04]   | Enum cases                       | `CasePaths`                                   | `pointfreeco/swift-case-paths`       |
|  [05]   | Controlled time                  | `Clocks` (`TestClock`)                        | `pointfreeco/swift-clocks`           |
|  [06]   | Floating-point closeness         | `Numerics` (`isApproximatelyEqual`)           | `apple/swift-numerics`               |
|  [07]   | Doubles and library issues       | `IssueReporting`, `IssueReportingTestSupport` | `pointfreeco/swift-issue-reporting`  |
|  [08]   | Generated inputs                 | `PropertyBased`                               | `x-sheep/swift-property-based`       |
|  [09]   | Snapshots                        | `SnapshotTesting`, `InlineSnapshotTesting`    | `pointfreeco/swift-snapshot-testing` |
|  [10]   | Macro expansions                 | `SwiftSyntaxMacrosTestSupport`                | `swiftlang/swift-syntax`             |
|  [11]   | App and its interface            | `XCUIAutomation` in a UI testing bundle       | Xcode                                |
|  [12]   | App Intents                      | `AppIntentsTesting` in a UI testing bundle    | Xcode                                |
|  [13]   | Benchmarks                       | `Benchmark`                                   | `ordo-one/benchmark`                 |

[REFERENCES]:
- [01]-[GENERATED](references/generated.md): Property checks, from generators and shrinking to models and seeded randomness
- [02]-[SNAPSHOTS](references/snapshots.md): Image, text, and inline references
- [03]-[MACROS](references/macros.md): Macro expansions, diagnostics, and refused programs
- [04]-[METAL](references/metal.md): Compute kernels and render passes against a CPU reference
- [05]-[PERFORMANCE](references/performance.md): Operation counts, benchmark modes and exports, and `XCTMetric`
- [06]-[XCODE](references/xcode.md): `xcodebuild` selection, test plans, repetition, and result bundles
- [07]-[HOSTS](references/hosts.md): Views under events, and tests needing an app, a signature, or a privacy grant

Snippets test example code: `Archive` adds files to a folder, `Ledger` parses text and throws `LedgerError` with a `line` and a `reason`, `port`, `reserve`, `retry`, and `latest(of:)` are functions, `Cache` is an actor joining fetches of one key, `Gateway` is a struct of closures `submit` sends orders through, `Hover` is an enum with a pure `next(on:)`, and `SearchModel` is a `@MainActor` observable class with a `type(_:)` that cancels its last search, sleeps on its clock, then shows what its closure finds.

## [01]-[WORTH]

Tests earn their place by turning red for a wrong decision. Checks of a fact that a declaration, its compiler, or the tested line already fixes stay green through every fault:

| [INDEX] | [CHECK]                                     | [GREEN_BECAUSE]                   | [WRITE]                                                |
| :-----: | :------------------------------------------ | :-------------------------------- | :----------------------------------------------------- |
|  [01]   | Round trip through synthesized `Codable`    | Both directions share a wrong key | Decode of bytes a peer or an older release wrote       |
|  [02]   | `allCases.count`, raw value per case        | List repeats its declaration      | Decode of stored text, unknown text among it           |
|  [03]   | Constant equal to its literal               | One edit changes both             | Case on each side of the limit it sets                 |
|  [04]   | Table restating a `switch`                  | Rows were copied from its arms    | Rows from a specification, or one rule over every case |
|  [05]   | Expected value from the production formula  | Both hold one mistake             | Hand-worked value, inverse, or relation between inputs |
|  [06]   | Pure function called again, value with self | Signature fixes it                | State after a sequence of events, refused ones too     |
|  [07]   | `MemoryLayout<T>.size` against a literal    | Compiler computes both            | Offsets a shader's reflection or a C type states       |
|  [08]   | Double's answer read back                   | No tested code ran between        | Request it received, or decision its answer led to     |
|  [09]   | Log line, call count of a helper            | No caller reads it                | Returned value or effect at its interface              |
|  [10]   | Not empty, above zero, no error thrown      | Many wrong outputs pass           | Exact value at an input each likely fault changes      |

- One rule has one suite, in the module owning it, and suites of its callers test what they decide from its result
- Refused inputs stand beside their nearest accepted neighbor, as code refusing everything passes a suite of refusals
- `allCases` as `arguments:` fits a rule every case keeps, and a case added later joins it with no edit
- Facts a type states (`Sendable`, an exhaustive `switch`, `throws(E)`, a consumed `~Copyable` value) fail to compile, so no test repeats them
- `package` access opens one member to a package's tests, where `@testable` opens the module and fails in release builds

## [02]-[SUITES]

Swift Testing builds a new suite value for each case and runs cases in parallel, so stored properties are fixtures and everything outside them is shared. Traits hold a fixture with async setup or a cleanup that can fail:

```swift
enum Workspace { @TaskLocal static var folder: URL? }

struct TemporaryFolder: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: .temporaryDirectory, create: true)
        defer { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) } }
        try await Workspace.$folder.withValue(folder) { try await body() }
    }
}

extension Trait where Self == TemporaryFolder { static var temporaryFolder: Self { Self() } }

@Suite(.temporaryFolder) struct ArchiveTests {
    @Test(arguments: ["first", "second"]) func addsOneEntry(name: String) throws {
        let folder = try #require(Workspace.folder)
        try Archive(folder: folder).add(name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path()) == [name])
    }
}
```

| [INDEX] | [NEED]                                 | [FORM]                                          | [RUNS]                              |
| :-----: | :------------------------------------- | :---------------------------------------------- | :---------------------------------- |
|  [01]   | Value built for each case              | `let` property, `init() async throws`           | Once per case                       |
|  [02]   | Cleanup with no `await` and no `throw` | `struct Suite: ~Copyable` with a `deinit`       | Once per case                       |
|  [03]   | Async setup, cleanup that can fail     | `TestScoping` trait, `isRecursive` `true`       | Once per case of every nested suite |
|  [04]   | One server or process for a suite      | `TestScoping` trait, `isRecursive` as defaulted | Once around it, `testCase` `nil`    |
|  [05]   | Costly value nothing mutates           | `static let`                                    | Once per process                    |
|  [06]   | Check before any test starts           | `Trait.prepare(for:)`                           | Once per item, a throw fails it     |
|  [07]   | Task-local value with no cleanup       | `.taskLocal(Owner.$value, withValue: <value>)`  | Once per case of every nested suite |

- `isRecursive` defaults to `false`, so a folder trait without it hands every parallel case of its suite one folder
- `.taskLocal` computes its value for each scope and runs no teardown, so a folder or server keeps a `TestScoping` trait
- Shared fixtures split into a framework-free target release benchmarks link, and one importing `Testing` for traits and snapshot strategies
- `performing` takes `@concurrent` under `NonisolatedNonsendingByDefault`, as a type without it satisfies no requirement
- Task locals reach `async let`, groups, and `Task { }`, while `Task.detached` and dispatch callbacks read their default, so that default is `nil`
- `.serialized` orders cases and suites inside its suite alone, and every other suite keeps running beside them
- Suites sharing a process value (environment, standard defaults, port) nest in one `@Suite(.serialized) enum`, each file by an `extension`
- Tests share a pool of one thread per core, so cases blocking on work a task finishes (`DispatchSemaphore.wait`) stop every test once they fill it
- `@MainActor` goes on tests that need it, as a suite under it runs its synchronous parts one after another
- `.timeLimit` counts whole minutes and cancels the test's task, and a body ignoring cancellation keeps the run alive past it
- `.enabled(if:)` fits a condition no test controls (GPU family, privacy grant), and a skip leaves the run green, so its job asserts a test count
- `.tags(.gpu)` on a suite reaches its tests, which `swift test --filter tag:gpu` and a plan's `selectedTags` both select

## [03]-[EXPECTATIONS]

`#expect` prints the operands of its outermost operator or call, so an expression's shape decides what a failure says:

| [INDEX] | [WRITE]                                              | [PRINTS]                    | [IN_PLACE_OF]                                  |
| :-----: | :--------------------------------------------------- | :-------------------------- | :--------------------------------------------- |
|  [01]   | `#expect(a == b)`                                    | Both values by field        | `Bool` bound first, printed as `same → false`  |
|  [02]   | `#expect(rows.filter { !$0.isValid } == [])`         | Every offending row         | `allSatisfy`, which prints `false`             |
|  [03]   | `#expect(a.isApproximatelyEqual(to: b, ...))`        | `a` and `b`                 | `abs(a - b) < t`, which prints a difference    |
|  [04]   | `let count = await store.add()`, then `#expect(...)` | `count → 1`                 | `await` or `try` inside, printing no value     |
|  [05]   | `let placed = try #require(order.phase.placed)`      | `order.phase → .draft`      | `order.phase.placed!`, which traps the run     |
|  [06]   | `#expect(phase.is(\.draft))`                         | Case found instead          | `#expect(phase.draft != nil)`, printing `nil`  |
|  [07]   | `#expect(throws: Refusal.empty) { ... }`             | Expected and thrown error   | `(try? body()) == nil`, dropping the error     |
|  [08]   | One `#expect` per condition                          | Operands of the failing one | `a && b`, which prints each side's truth       |
|  [09]   | `expectNoDifference(got, want)`                      | Changed elements and fields | `==` over long arrays, which prints both whole |

```swift
@Test func refusesTheFirstUnreadableLine() throws {
    let refusal = try #require(throws: LedgerError.self) { try Ledger(text: "3 tea\nx milk\n2") }
    #expect(refusal.line == 2)
    #expect(refusal.reason.is(\.count))
}

func expectOrdered(_ keys: [Int], _ location: SourceLocation = #Testing::sourceLocation) {
    let misplaced = keys.adjacentPairs().filter { $0 > $1 }.map(\.0)
    #expect(misplaced == [], sourceLocation: location)
}
```

- `#require` stands before a line that reads its value, and `#expect` elsewhere, so one run lists every wrong field
- Errors leaving a test body are recorded at its `@Test` line, so a step with an expected failure states it through `#expect(throws:)`
- Expectation helpers take `SourceLocation`, or their failures all name one line of the helper, and Swift Testing 6.4 spells `#_sourceLocation`
- Expectations in a function that `Task.detached` or a dispatch callback calls are recorded for `Test «unknown»`, and their own test reports a pass
- Tasks still running at the end of a run lose their expectations, so a test awaits every task and checks values it returned
- `isApproximatelyEqual(to: 0)` refuses `1e-30`, as its default tolerance is relative, so a zero takes `absoluteTolerance:`
- `expectNoDifference` prints a string whole with its changed lines marked, so long text splits into lines before it
- Key paths in a lone rethrowing call (`#expect(rows.allSatisfy(\.isValid))`) fail to compile as a call that can throw, and a closure compiles
- `#require` assigned to an optional property fails to compile as redundant, so it binds a `let` the next line assigns
- Lone method calls on a noncopyable receiver fail to expand, so a `Mutex<Bool>` reads as `#expect(closed.withLock(\.self) == true)`
- `withKnownIssue("<reason>") { }` fails once its defect is fixed, where `.disabled` stays silent and `isIntermittent: true` accepts each outcome
- `XCTAssertEqual` in a `@Test` loses its message and its line, while `#expect` in an `XCTestCase` method keeps both, so shared helpers use `#expect`
- `CustomTestStringConvertible` in a test target names a value whose description runs long in failures and argument lists

## [04]-[CASES]

Rows hold an input and its outcome as one value, refusals included, so one test covers each limit from both sides:

```swift
let portCases: [(String, Result<UInt16, PortRefusal>)] = [
    ("0", .success(0)), ("65535", .success(65_535)), ("65536", .failure(.outOfRange)), ("80 tcp", .failure(.unreadable)), ("", .failure(.unreadable))
]

@Test(arguments: portCases) func readsAPort(text: String, expected: Result<UInt16, PortRefusal>) {
    let read = Result { () throws(PortRefusal) in try port(text) }
    #expect(read == expected)
}
```

- Failures name each parameter and value of their row (`text → "65536"`), so rows need no label
- Arguments run each case in parallel and report it alone, where one body over many inputs stops at its first `#require`
- Separate collections run every combination, and `zip` drops the longer one's tail with no report, so paired values stand in one tuple
- Empty collections skip their test and leave the run green, so a list read from disk has a test of its own that it holds entries
- `try Test.cancel("<reason>")` ends one case without a failure, where a trait condition would end all of them
- Cases with a `Result` never rerun alone in Xcode, which takes `Encodable`, `RawRepresentable`, `Identifiable`, or `CustomTestArgumentEncodable`

State machines take a list of events and compare the state after each in one expectation, so a failure prints the whole path beside the expected one:

```swift
@Test func hoverOpensAfterItsDwell() {
    let events = [Hover.Event.enter, .leave, .enter, .dwellEnded, .leave, .enter]
    let states = events.reductions(Hover.idle) { $0.next(on: $1) }
    #expect(states == [.idle, .waiting, .idle, .waiting, .shown, .leaving, .shown])
}
```

- Expectations standing between events all fail after the first wrong state, and none shows which event led there
- Effects of each step compare as `zip(states, events).map { $0.next(on: $1).effects } == [[.schedule], [.cancel], []]`, an event with none included
- `arguments: State.allCases, Event.allCases` runs every pair, for a rule every pair keeps (a closed state accepts no event)

## [05]-[TIME]

Sleeps and `Task.yield()` guess at when other work has run. Task executors driven by a test run every job to its next suspension and return, so each line of a test knows what has happened:

```swift
final class ManualExecutor: TaskExecutor {
    private let held = Mutex<ArraySlice<UnownedJob>?>([])

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        held.withLock { $0?.append(job) } ?? globalConcurrentExecutor.enqueue(job)
    }

    func runUntilIdle() { AnyIterator { self.held.withLock { $0?.popFirst() } }.forEach { unsafe $0.runSynchronously(on: self.asUnownedTaskExecutor()) } }

    func release() { (held.withLock { $0.take() } ?? []).forEach { globalConcurrentExecutor.enqueue($0) } }
}

@Test func retriesOnceTheDelayPasses() async throws {
    let executor = ManualExecutor(), clock = TestClock(), attempts = Atomic(0)
    let work = Task(executorPreference: executor) {
        try await retry(after: .seconds(5), clock: clock) {
            switch attempts.wrappingAdd(1, ordering: .relaxed).newValue {
            case 1: throw Refusal.offline
            case let attempt: attempt
            }
        }
    }
    executor.runUntilIdle()
    await clock.advance(by: .seconds(4))
    executor.runUntilIdle()
    #expect(attempts.load(ordering: .relaxed) == 1)
    await clock.advance(by: .seconds(1))
    executor.runUntilIdle()
    try #require(attempts.load(ordering: .relaxed) == 2)
    #expect(try await work.value == 2)
}
```

- `TestClock.advance` wakes only sleeps already registered, so `runUntilIdle()` stands before it, and after it to run what woke
- Executor preference covers nonisolated async functions, default actors, `async let`, and group children, so absence is exact once it is idle
- `Task { }` inside tested code, `@MainActor` work, actors with their own executor, and callbacks run elsewhere and resume their caller later
- Callers they resume enter a queue nobody runs, which hangs a test past `.timeLimit`, so `release()` hands that queue to the pool before an `await`
- `#require` on a recorded effect stands before `await work.value`, as code waiting on a later deadline hangs its test there
- `Task.immediate { }` in a nonisolated test runs its body to the first suspension before returning, which registers one sleep or one `next()`
- `@MainActor` tests take an executor for that, as a sleep called from `Task.immediate` there leaves the main actor before it registers
- `TestClock.advance` awaits 40 background tasks in turn and 20 for each sleep it wakes, `checkSuspension()` and each `ImmediateClock` sleep 20
- `TASK_MEGA_YIELD_COUNT=0` in the environment of every run removes those tasks, minutes on a loaded machine, and registered sleeps still wake
- Sleeps that registered in time through those tasks alone then miss every `advance`, so a model starting its own `Task` takes a held clock instead
- Functions reading a date take it as a value (`at now: Date`), and one suite tests the deadline a second before and at its limit

## [06]-[CONCURRENCY]

Interleavings become cases once a test holds a dependency's reply and drives each caller to a known point:

```swift
@Test func secondReadJoinsTheFirst() async {
    let executor = ManualExecutor(), fetches = Mutex(0), (replies, reply) = AsyncStream<String>.makeStream()
    let cache = Cache { _ in
        fetches.withLock { $0 += 1 }
        return await replies.first { _ in true } ?? "ended"
    }
    let first = Task(executorPreference: executor) { await cache.value(7) }, second = Task(executorPreference: executor) { await cache.value(7) }
    executor.runUntilIdle()
    reply.yield("value")
    reply.finish()
    executor.release()
    let values = [await first.value, await second.value]
    #expect(values == ["value", "value"])
    #expect(fetches.withLock(\.self) == 1)
}

@Test func cancellationClosesTheSource() async {
    let closed = Mutex(false), (source, feed) = AsyncStream<Int>.makeStream()
    feed.onTermination = { _ in closed.withLock { $0 = true } }
    let reader = Task.immediate { await latest(of: source) }
    reader.cancel()
    #expect(await reader.value == nil)
    #expect(closed.withLock(\.self) == true)
}
```

- Actors admit a second caller at each `await`, so a test of an actor suspends its dependency and sends that caller in
- Finished replies answer a second fetch as well, so an actor missing its join fails on `fetches` in place of hanging
- `AsyncStream` buffers from its creation, so a test yields and finishes its source first, then compares the whole output, absent values included
- `AsyncStream<Never>.makeStream().stream` stands for a dependency that never answers, as reading it ends on cancellation alone
- Cancellation also arrives before a task starts, which `group.cancelAll()` ahead of `group.addTask` arranges, and after it finished
- `Observations { model.count }` joins writes made with no suspension between them, so a test asserts the value after them
- `withObservationTracking(_:onChange:)` calls `onChange` once and before the write, which proves what a read depends on and never its new value
- `confirmation(expectedCount: 3) { seen in visit(tree) { _ in seen() } }` counts callbacks made before its body returns
- Callbacks arriving later yield into an `AsyncStream` a test reads, as a continuation nobody resumes outlasts cancellation and `.timeLimit`
- `weak let reference = owner` beside a cleared `owner` proves no task or stream captured it, through `#expect(reference == nil)`
- Services stand in `async let` beside their client, which cancels and awaits them as a test returns, and drops an error no `await` reads
- `Task` cancelled in `defer` is not awaited, so it can still write to a folder its fixture removes

## [07]-[HELD_CALLS]

Code starting its own tasks (a `@MainActor` model, `Task { }` in an actor) runs where no test executor reaches, so its dependencies report how far it came. Each call arrives in a stream and stays suspended until a test answers it:

```swift
struct Call<Input: Sendable, Output: Sendable>: Sendable {
    let input: Input, reply: AsyncStream<Output>.Continuation

    static func held() -> (calls: AsyncStream<Self>, dependency: @Sendable (Input) async throws -> Output) {
        let (calls, call) = AsyncStream<Self>.makeStream()
        let dependency: @Sendable (Input) async throws -> Output = { input in
            let (replies, reply) = AsyncStream<Output>.makeStream()
            call.yield(Self(input: input, reply: reply))
            let output = await replies.first { _ in true }
            try Task.checkCancellation()
            return try #require(output)
        }
        return (calls, dependency)
    }
}

struct HeldClock: Clock {
    let pause: @Sendable (Duration) async throws -> Void, now = ContinuousClock.now, minimumResolution = Duration.zero

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws { try await pause(now.duration(to: deadline)) }
}

@MainActor @Test(.timeLimit(.minutes(1))) func searchesOnceTypingPauses() async {
    let (pauses, pause) = Call<Duration, Void>.held(), searched = Mutex<[String]>([])
    let model = SearchModel(clock: HeldClock(pause: pause)) { text in
        searched.withLock { $0.append(text) }
        return [text]
    }
    ["t", "te", "tea"].forEach(model.type)
    let calls = await pauses.prefix(3).reduce(into: []) { $0.append($1) }
    #expect(calls.map(\.input) == [.milliseconds(300), .milliseconds(300), .milliseconds(300)])
    calls.forEach { $0.reply.yield() }
    _ = await Observations { model.results }.contains(["tea"])
    #expect(model.results == ["tea"])
    #expect(searched.withLock(\.self) == ["tea"])
}
```

- Calls answered in another order than they came test a late reply, which must not replace a newer result
- Cancelled readers still receive an element their stream buffered, so a held call checks cancellation after its reply, as a real sleep does
- Cancelling one reader ends its stream for every later one, so each call waits on a stream of its own
- `Observations { }.contains(_:)` waits for a state or for cancellation, where `first(where:)` fails to compile on the main actor
- `.timeLimit` ends a wait for a call never made or a state never reached, and the expectation after it prints what stands there instead
- `now` stands still here, so code subtracting instants takes a `final class` clock with `now` in a `Mutex` a test moves before each answer
- Absence is read from the whole log after the last answer took effect, where a check between events passes before wrong work has run
- Methods starting work no dependency reports return its `Task`, and a test awaits `value`

## [08]-[DOUBLES]

Dependencies held as a struct of closures need no mock type: a test writes the closures its path calls, and every other closure fails that test:

```swift
extension Gateway { static let uncalled = Self(send: unimplemented("Gateway.send", throwing: Refusal.offline)) }

@Test func sendsNothingForNoOrders() async throws { #expect(try await submit([], through: .uncalled) == []) }

@Test func stopsAtTheFirstRefusal() async {
    let sent = Mutex<[Int]>([])
    let gateway = Gateway { order throws(Refusal) in
        sent.withLock { $0.append(order.id) }
        return switch order.count {
        case 0: throw .empty
        default: Receipt(id: order.id)
        }
    }
    await #expect(throws: Refusal.empty) { try await submit([Order(id: 1), Order(id: 2, count: 0), Order(id: 3)], through: gateway) }
    #expect(sent.withLock(\.self) == [1, 2])
}
```

- `unimplemented` records its name and arguments, then throws `throwing:` or returns `placeholder:`, so a typed closure keeps its failure type
- Release test runs print library issues and pass where a test target does not link `IssueReportingTestSupport`
- Doubles answer from their arguments, as a constant answer hides a swapped or repeated call
- HTTP code takes `@Sendable (URLRequest) async throws -> (Data, URLResponse)`, where a `URLProtocol` class holds static state every suite shares
- Real values stay real: pure types, a file in a temporary folder, `UserDefaults(suiteName:)`, an in-memory database, a loopback listener
- One suite of `arguments: [Gateway.live, .inMemory]` holds a stateful double to the system it stands for

## [09]-[EXITS]

Exit tests run their body in a child process and judge how it ends, so a precondition is tested at its limit:

```swift
@Test(arguments: [(-1, ExitTest.Condition.failure), (0, .success)]) func reservesFromZero(count: Int, exit: ExitTest.Condition) async {
    await #expect(processExitsWith: exit) { [count] in _ = reserve(count) }
}
```

- Errors thrown by the body end the child with `SIGTRAP` as a trap does, so the body holds no `try` and setup that can throw stays outside
- Child processes start empty, with no suite value, task local, or static state of the parent, and captured values are `Codable & Sendable`
- Returning from the body is success, so `.failure` turns red once an edit removes the precondition
- Release builds trap in `precondition` with no text and keep the text of `fatalError`, so a test compares the exit and leaves the message unread
- `observing: [\.standardErrorContent]` fills that field of its result, and an unlisted stream is empty
- `SWIFT_BACKTRACE=enable=yes` makes each exit test's child write a crash report before it ends, which adds seconds per test
- Throwing and optional initializers take ordinary tests, so exit tests cover a caller's broken promise alone

`Attachment.record(image, named: "actual.png")` keeps evidence an expectation cannot print (a rendered image, refused bytes), and an image compiles once its file imports `AppKit` or `CoreGraphics`. `xcodebuild` stores it in its result bundle, while `swift test` discards it without `--attachments-path` naming an existing folder:
- `Attachment.record(try Attachment(encoding: value, as: .json))` attaches an `Encodable` or `NSSecureCoding` value lacking `Attachable`
- `.propertyListFormat(.xml)` in place of `.json` writes a property list, and `using: <encoder>` takes a configured encoder

## [10]-[RUNS]

Packages an Xcode workspace builds run their tests through `xcodebuild test -workspace <workspace> -scheme <Package>-Package` and the scheme's default test plan. Packages with no workspace run `swift test`, which builds every test target and runs each in its own process, and a filter narrows the run alone:

```sh
export TASK_MEGA_YIELD_COUNT=0
swift test list
swift test --filter '^<Target>\.<Suite>/<test>'
swift test --filter 'tag:<regex>' --skip 'tag:<regex>'
swift test --skip-build --filter '<test>' --repeat-until fail --maximum-repetitions 500
swift test --enable-coverage --coverage-format json --coverage-format html
jq -r '.data[0].files[] | select(.filename | contains("/Sources/<Target>/")) | .filename as $file
  | .segments[] | select(.[2] == 0 and .[3] and .[4]) | "\($file):\(.[0]):\(.[1])"' "${ swift test --show-coverage-path json;}"
```

Output phrases name their cause:

| [INDEX] | [OUTPUT]                                  | [MEANING]                                  | [NEXT]                                     |
| :-----: | :---------------------------------------- | :----------------------------------------- | :----------------------------------------- |
|  [01]   | `No matching test cases were run`, exit 0 | Filter matches no id                       | `swift test list` prints ids with labels   |
|  [02]   | `exited with unexpected signal code 5`    | Trap ended its target, later results lost  | Trap's file and line among `started` lines |
|  [03]   | `Test «unknown» recorded an issue`        | Expectation ran in detached work           | Return that value to its test              |
|  [04]   | `Caught error` at a `@Test` line          | Body or `init` threw                       | `#require` at each step that can throw     |
|  [05]   | `started` with no result line             | Suspended forever, or pool threads blocked | Run it alone, then under a debugger        |
|  [06]   | `Time limit was exceeded`                 | Same, or a starved machine                 | Compare with `--filter` on that test       |
|  [07]   | `No test cases found.`                    | Arguments came back empty                  | Test the list                              |
|  [08]   | `Known issue was not recorded`            | Defect is fixed                            | Remove `withKnownIssue`                    |
|  [09]   | `An API was misused`                      | XCTest assertion in a `@Test`              | `#expect`                                  |
|  [10]   | Green alone, red in a whole run           | Shared state                               | `--no-parallel`                            |

- Green under `--no-parallel` means tests overlap on one value, and red means an earlier test left a value behind
- Filters OR together, so an AND of tags takes one run per tag, and `id:<regex>` matches a name holding `tag:` as text
- `--coverage-format html` writes a report a person reads, `json` and `lcov` feed scripts, and `-Xcov` passes a flag on to `llvm-cov`
- `--event-stream-output-path <file>` writes each event as JSON lines, issue metadata included, which a job reads in place of console text
- Coverage prints the start of each region no test reached, which is a branch missing its case, and a region reached is no proof of a check
- Summary lines name each target that failed, XCTest and Swift Testing apart
- `--xunit-output x.xml` writes Swift Testing results to `x-swift-testing.xml`, so a job reading `x.xml` alone counts none of them
- Retried tests hide races, so continuous runs take no retry flag, and a failing seed, row, or interleaving becomes a case

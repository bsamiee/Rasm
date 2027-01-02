---
name: swift-testing
description: "Use when writing, running, fixing, or reviewing Swift tests, covering suites, expectations, concurrency, doubles, generated inputs, snapshots, Metal, app hosts, and failure output"
---

# [SWIFT_TESTING]

Tests under Swift Testing, run by `swift test` or `xcodebuild`. Stated behavior holds in Swift 6 language mode with every upcoming feature, strict memory safety, and warnings as errors:
- Use `code:test` for test design
- Use `code:benchmark` for benchmarks
- Use `swift:swift-coding` for code rules tests keep
- Use `swift:swift-build` for manifests and test products
- Use `swift:swift-debugging` for a failure with no cause in its output, or a sanitizer run

`.taskLocal`, `#Testing::sourceLocation`, encoded attachments, and `tag:` filters come with the toolchain `TOOLCHAINS` selects. Xcode's own toolchain lacks all four and spells the second `#_sourceLocation`.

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

[REFERENCES]:
- [01]-[CONCURRENCY](references/concurrency.md): Time, interleavings, and code starting its own tasks
- [02]-[GENERATED](references/generated.md): Property checks, models, and seeded randomness
- [03]-[OUTPUTS](references/outputs.md): Image and text snapshots, and macro expansions
- [04]-[METAL](references/metal.md): Compute kernels and render passes against a CPU reference
- [05]-[HOSTS](references/hosts.md): Views under events, app and UI testing bundles, privacy grants, and `xcodebuild` plans and results

Snippets test example code:
- `Archive` adds files to a folder, and `Ledger` parses text, throwing `LedgerError` with a `line` and a `reason`
- `port` parses text, `reserve` traps on a negative count, and `firstIndex(below:where:)` is a binary search for where its predicate turns false
- `latest(of:)` answers a stream's last element, and `Hover` is an enum with a pure `next(on:)`
- `Gateway` is a struct of closures `submit` sends orders through, and `Refusal` is an error enum with cases `empty` and `offline`

## [01]-[WORTH]

Tests earn their place by turning red for a wrong decision. Checks of a fact that a declaration, its compiler, or the tested line already fixes stay green through every fault:

| [INDEX] | [CHECK]                                     | [GREEN_BECAUSE]                   | [WRITE]                                                |
| :-----: | :------------------------------------------ | :-------------------------------- | :----------------------------------------------------- |
|  [01]   | Round trip through synthesized `Codable`    | Both directions share a wrong key | Decode of bytes a peer or an older release wrote       |
|  [02]   | `allCases.count`, raw value per case        | List repeats its declaration      | Decode of stored text, unknown text among it           |
|  [03]   | Table restating a `switch`                  | Rows were copied from its arms    | Rows from a specification, or one rule over every case |
|  [04]   | Pure function called again, value with self | Signature fixes it                | State after a sequence of events, refused ones too     |
|  [05]   | `MemoryLayout<T>.size` against a literal    | Compiler computes both            | Offsets a shader's reflection or a C type states       |

- One rule has one suite, in the module owning it, and suites of its callers test what they decide from its result
- Refused inputs stand beside their nearest accepted neighbor, as code refusing everything passes a suite of refusals
- Handwritten decoders read back a value unlike every default, as a field missing from `init(from:)` compiles and decodes to its default
- `allCases` as `arguments:` fits a rule every case keeps, and a case added later joins it with no edit
- Facts a type states (`Sendable`, an exhaustive `switch`, `throws(E)`, a consumed `~Copyable` value) fail to compile, so no test repeats them
- `package` exposes a declaration within its package. `@testable import` requires compiling the imported module with testability enabled

## [02]-[SUITES]

Swift Testing constructs a suite instance for each invocation of an instance test method. Give parallel cases their own mutable fixtures. Use a scoping trait when setup or cleanup needs to suspend or report a failure.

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
- Fixtures a benchmark also reads stand in a target without `Testing`, apart from traits and snapshot strategies
- SwiftPM builds a `.testTarget` another suite depends on as a static library, so `swift build` compiles it and `swift test` runs none of its tests
- `performing` takes `@concurrent` under `NonisolatedNonsendingByDefault`, as a type without it satisfies no requirement
- Task locals reach `async let`, groups, and `Task { }`, while `Task.detached` and dispatch callbacks read their default, so that default is `nil`
- `.serialized` serializes a suite's descendants or a parameterized test's cases. Unrelated suites and runners can still overlap
- Pass environment values, defaults stores, and clocks as case inputs
- Set the fixture directory and `Process.environment` before launch. An unset environment inherits the runner's values
- Tests share a pool of one thread per core, so cases blocking on work a task finishes (`DispatchSemaphore.wait`) stop every test once they fill it
- `@MainActor` goes on tests that need it, as a suite under it runs its synchronous parts one after another
- `.timeLimit` counts whole minutes and cancels the test's task, and a body ignoring cancellation keeps the run alive past it
- Use `.enabled(if:)` for optional capabilities. Fail fixture setup if its required capability is absent
- `.tags(.<tag>)` on a suite reaches its tests, which `swift test --filter tag:<tag>` selects
- Socket paths hold 104 bytes, and a folder from `.itemReplacementDirectory` takes nearly all of them, so sockets stand in a short folder under `/tmp`
- Listeners bind port 0 and yield the port they received into a stream their client reads first, as another case can take a port probed free
- Children of a case end before their fixture's resources go, and each waits on a pipe the runner holds, as a killed runner cleans nothing up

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
- Expectation helpers take `SourceLocation`, or their failures all name one line of the helper
- Expectations in a function that `Task.detached` or a dispatch callback calls are recorded for `Test «unknown»`, and their own test reports a pass
- Tasks still running at the end of a run lose their expectations, so a test awaits every task and checks values it returned
- `isApproximatelyEqual(to: 0)` refuses `1e-30`, as its default tolerance is relative, so a zero takes `absoluteTolerance:`
- `expectNoDifference` prints a string whole with its changed lines marked, so long text splits into lines before it
- Key paths in a lone rethrowing call (`#expect(rows.allSatisfy(\.isValid))`) fail to compile as a call that can throw, and a closure compiles
- `#require` assigned to an optional property fails to compile as redundant, so it binds a `let` the next line assigns
- Lone method calls on a noncopyable receiver fail to expand, so a `Mutex<Bool>` reads as `#expect(closed.withLock(\.self) == true)`
- `withKnownIssue("<reason>") { }` fails once its defect is fixed, where `.disabled` stays silent and `isIntermittent: true` accepts each outcome
- Shared assertion helpers use `#expect`. In strict interoperability mode, calling an XCTest assertion from `@Test` stops the runner
- `CustomTestStringConvertible` in a test target names a value whose description runs long in failures and argument lists

`Attachment.record(image, named: "actual.png")` keeps evidence an expectation cannot print (a rendered image, refused bytes), and an image compiles once its file imports `AppKit` or `CoreGraphics`. `xcodebuild` stores it in its result bundle, while `swift test` discards it without `--attachments-path` naming an existing folder:
- `Attachment.record(try Attachment(encoding: value, as: .json))` attaches an `Encodable` or `NSSecureCoding` value lacking `Attachable`
- `.propertyListFormat(.xml)` in place of `.json` writes a property list, and `using: <encoder>` takes a configured encoder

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
- For `(state: Self, effects: [Effect])`, scan once. Compare all states and every step’s effects after the seed, including empty lists
- `arguments: State.allCases, Event.allCases` runs every pair, for a rule every pair keeps (a closed state accepts no event)

## [05]-[COUNTS]

Functions taking a closure let a test count its calls and hold an algorithm to its complexity:

```swift
@Test(arguments: [1, 1_000, 1_000_000]) func searchProbesOncePerHalving(count: Int) {
    let probes = Atomic(0)
    let index = firstIndex(below: count) {
        probes.wrappingAdd(1, ordering: .relaxed)
        return $0 < count / 3
    }
    #expect(index == count / 3)
    #expect(probes.load(ordering: .relaxed) <= Int.bitWidth - count.leadingZeroBitCount)
}
```

- Sizes lie far apart, as a linear search passes a bound tested at 10 elements alone
- Bounds come from the algorithm (one probe per halving), where a count copied from a run fails on each harmless change
- Count calls to a key’s `==` and `hash(into:)` to measure comparisons and hashes

## [06]-[ASYNC]

Streams a test fills and finishes fix what asynchronous code reads and in which order, where a sleep or `Task.yield()` guesses when it has run:

```swift
@Test func cancellationClosesTheSource() async {
    let closed = Mutex(false), (started, start) = AsyncStream<Void>.makeStream()
    let pending = AsyncStream<Int>.makeStream().stream
    let source = AsyncStream<Int>(unfolding: {
        start.yield()
        return await pending.first { _ in true }
    }, onCancel: { closed.withLock { $0 = true } })
    let reader = Task {
        defer { start.finish() }
        return await latest(of: source)
    }
    let registered = await started.contains { _ in true }
    reader.cancel()
    let result = await reader.value
    #expect(registered)
    #expect(result == nil)
    #expect(closed.withLock(\.self) == true)
}
```

- On a compatible executor, `Task.immediate` runs to the first actual suspension. An executor hop can precede registration
- When cancellation must follow registration, wait for the dependency to report that it registered the operation
- An unfolding stream installs its cancellation handler before invoking the producer, so the producer can report that ordering
- `AsyncStream` buffers from its creation, so a test yields and finishes its source first, then compares the whole output, absent values included
- `AsyncStream<Never>.makeStream().stream` stands for a dependency that never answers, as reading it ends on cancellation alone
- Cancellation also arrives before a task starts, which `group.cancelAll()` ahead of `group.addTask` arranges, and after it finished
- `Observations { model.count }` joins writes made with no suspension between them, so a test asserts the value after them
- `withObservationTracking(_:onChange:)` calls `onChange` once and before the write, which proves what a read depends on and never its new value
- `confirmation(expectedCount: 3) { seen in visit(tree) { _ in seen() } }` counts callbacks made before its body returns
- Callbacks arriving later yield into an `AsyncStream` a test reads, as a continuation nobody resumes outlasts cancellation and `.timeLimit`
- Keep a `weak var reference = owner`, drop the owner and use `#expect(reference == nil)` to observe release at that point
- Services stand in `async let` beside their client, which cancels and awaits them as a test returns, and drops an error no `await` reads
- Services that can fail run in one throwing group with their client, which takes the first end, as a client waits on a dead one to its time limit
- In async `defer`, cancel outstanding work and await its result before releasing the fixture
- Functions reading a date take it as a value (`at now: Date`), and one suite tests the deadline a second before and at its limit
- Locale, time zone, and calendar come from the machine, so functions take them and a test passes `en_US_POSIX` and a fixed zone

## [07]-[DOUBLES]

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
- Use the real resource with case-owned state, such as a temporary file, an in-memory database, or a loopback listener
- Give `UserDefaults(suiteName:)` a unique suite name and remove its persistent domain at teardown
- One suite of `arguments: [Gateway.live, .inMemory]` holds a stateful double to the system it stands for

## [08]-[EXITS]

Exit tests run their body in a child process and judge how it ends, so a precondition is tested at its limit:

```swift
@Test(arguments: [(-1, ExitTest.Condition.failure), (0, .success)]) func reservesFromZero(count: Int, exit: ExitTest.Condition) async {
    await #expect(processExitsWith: exit) { [count] in _ = reserve(count) }
}
```

- Errors thrown by the body end the child with `SIGTRAP` as a trap does, so the body holds no `try` and setup that can throw stays outside
- Exit tests start with fresh Swift state and inherit the runner's environment on macOS. Pass fixture data as `Codable & Sendable` captures
- Returning from the body is success, so `.failure` turns red once an edit removes the precondition
- Release builds trap in `precondition` with no text and keep the text of `fatalError`, so a test compares the exit and leaves the message unread
- `observing: [\.standardErrorContent]` fills that field of its result, and an unlisted stream is empty
- `SWIFT_BACKTRACE=enable=yes` makes each exit test's child write a crash report before it ends, which adds seconds per test
- Recursion over outside data takes an exit test at a depth past a task's 512 KB stack and one over a cycle, as an overflow ends every other test
- Exit tests wait for their child with no limit and past cancellation, so a body that can hang starts a dispatch timer calling `_exit`
- Throwing and optional initializers take ordinary tests, and exit tests cover a caller's broken promise or a process that must survive

## [09]-[RUNS]

Packages an Xcode workspace builds run under their scheme's default test plan:

```sh
xcodebuild test -workspace <workspace> -scheme <Package>-Package -destination 'platform=macOS' -only-testing:'<Target>/<Suite>/<test>()'
```

Packages with no workspace run `swift test`. SwiftPM can combine test targets in one product and executes its tests in the runner's environment. A filter selects which tests to run.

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
|  [10]   | Green alone, red in a whole run           | Possible order or overlap sensitivity      | `--no-parallel`, trace shared resources    |

- `-only-testing` takes Swift Testing identifiers with parentheses and labels (`readsAPort(text:expected:)`), and XCTest ones with neither
- `TASK_MEGA_YIELD_COUNT=0` skips the yields in `TestClock` and `ImmediateClock`. Wait for sleep registration before advancing time
- Include filters select their union. For a tag intersection, select the test identifiers common to all tags with `id:<regex>`
- `--coverage-format html` writes a report a person reads, `json` and `lcov` feed scripts, and `-Xcov` passes a flag on to `llvm-cov`
- `--event-stream-output-path <file>` writes each event as JSON lines, issue metadata included, which a job reads in place of console text
- Coverage prints the start of each region no test reached, which is a branch missing its case, and a region reached is no proof of a check
- Summary lines name each target that failed, XCTest and Swift Testing apart
- `--xunit-output x.xml` writes Swift Testing results to `x-swift-testing.xml`, so a job reading `x.xml` alone counts none of them
- Retried tests hide races, so continuous runs take no retry flag, and a failing seed, row, or interleaving becomes a case

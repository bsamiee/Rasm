---
name: coding
description: "Use when writing or reviewing Swift, covering pure expression-oriented functions, algebraic types, collections, typed errors, effects, library API, performance, concurrency, and streams"
---

# [SWIFT_CODING]

Expression-oriented Swift 6.4 with algebraic value types, typed failures, and effects behind one shell. Stated behavior holds in Swift 6 language mode with every upcoming feature, strict memory safety, and warnings as errors. Modules below supply domain primitives before custom code:

| [INDEX] | [DOMAIN]                  | [MODULES]                                                                                  |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------------- |
|  [01]   | Language                  | Standard library, Swift Concurrency, `Synchronization`, `Observation`                      |
|  [02]   | Collections               | `OrderedCollections`, `DequeModule`, `HeapModule`, `HashTreeCollections`, `BitCollections` |
|  [03]   | Identifiers               | `Tagged`, `IdentifiedCollections`                                                          |
|  [04]   | Algorithms                | `Algorithms`, `AsyncAlgorithms`                                                            |
|  [05]   | Enum cases                | `CasePaths` declaring `@CasePathable`, `CasePathsCore` for path readers                    |
|  [06]   | Files, processes, sockets | `System`, `Subprocess`, `Network`                                                          |
|  [07]   | Settings                  | `Configuration`, `ServiceLifecycle`, `UnixSignals`                                         |
|  [08]   | Observability             | `Logging`, `Metrics`, `Tracing`, `Instrumentation`, `OTel`, `OTelSemanticConventions`      |
|  [09]   | Macros                    | `SwiftSyntaxMacros`, `SwiftSyntaxBuilder`, `SwiftDiagnostics`                              |
|  [10]   | Programs                  | `ArgumentParser` for command lines, `Sparkle` for app updates                              |

[REFERENCES]:
- [01]-[OWNERSHIP](references/ownership.md): `~Copyable`/`~Escapable` lifetimes, `Span`/`OutputSpan`, `borrow`/`mutate`, `Mach.Port`, `@safe`
- [02]-[CONCURRENCY](references/concurrency.md): Custom executors, keyed task caches, replies by ID, races, shields, continuations, target settings
- [03]-[STREAMS](references/streams.md): `AsyncSequence` primitives, `Observations`, `AsyncChannel`, `AsyncAlgorithms`, replay to readers, fan-in
- [04]-[MACROS](references/macros.md): `SwiftSyntaxMacros` roles, `SwiftDiagnostics`, case switches, tagged enum encoding, stored field tables
- [05]-[SYSTEM](references/system.md): `FileDescriptor` locks, `Subprocess`, `kqueue` exits, `NetworkListener`, `Configuration`, `ServiceGroup`
- [06]-[MACOS](references/macos.md): XPC peers, Keychain, post-quantum `CryptoKit`, `SMAppService`, `AppIntents`, `Sparkle`, `MetricKit`
- [07]-[INTEROPERABILITY](references/interoperability.md): Swift C++26 bridging, `@objc @implementation`, `@c`, `CFGetTypeID`, `audit_token_t`

Use `swift:testing` for suites and benchmarks. Use `swift:debugging` for LLDB and Instruments.

## [01]-[FUNCTIONS]

Signatures state failure, isolation, and ownership, and a function taking a closure forwards its caller's failure type and actor:

```swift
func retried<Value, Failure: Error>(
    after delays: some Sequence<Duration>, on clock: some Clock<Duration>, if transient: (Failure) -> Bool,
    _ attempt: () async throws(Failure) -> Value
) async throws(Failure) -> Value {
    for delay in delays {
        do throws(Failure) { return try await attempt() } catch where transient(error) {
            if (try? await clock.sleep(for: delay)) == nil { throw error }
        }
    }
    return try await attempt()
}
```

| [INDEX] | [SIGNATURE]                  | [CONTRACT]                                                                                |
| :-----: | :--------------------------- | :---------------------------------------------------------------------------------------- |
|  [01]   | `throws(E)`                  | `E` names every failure, and `Never` removes `try` from call sites                        |
|  [02]   | `async`                      | Runs on its caller's actor, so arguments and result need no `Sendable`                    |
|  [03]   | `@concurrent ... async`      | Leaves its caller's actor, so arguments are `Sendable` or local values nothing else holds |
|  [04]   | `() async throws(E) -> T`    | Runs on its caller's actor, `sending` for one `Task`, `@Sendable` for a group child       |
|  [05]   | `sending T`                  | Moves a non-`Sendable` value to another isolation, and a later use by its caller fails    |
|  [06]   | `borrowing T`, `consuming T` | One reads and escapes only as `copy value`, one edits it and ends a `~Copyable` argument  |
|  [07]   | `some P`, `any P<Item>`      | One fixes a type per call and specializes, one stores mixed types behind dynamic dispatch |
|  [08]   | `inout T`                    | Edits uniquely held storage in place, and no `@escaping` closure captures it              |

- Values a body would read from its process (`Date`, `Locale`, `Calendar`, `UUID`, clock, random generator) are parameters a composition root fills
- Targets without `NonisolatedNonsendingByDefault` run nonisolated `async` functions off their caller's actor, as if marked `@concurrent`
- `Dictionary` and `Set` order and `hashValue` change per process, so output and effects sort their keys or read an `OrderedDictionary`
- Key path literals convert to `@Sendable` functions, and a stored path crossing isolation is `any KeyPath<Root, Value> & Sendable`
- Enum constructors are functions of their associated values, so `zip(ids, dates).map(Event.placed)` builds cases without a closure
- Function references keep every parameter, so `map(parse)` fails where `parse` defaults its second, and `mutating` methods have no reference
- Sleeps throw at once in a cancelled task, so `try?` alone in a retry or poll loop repeats its work with no delay
- `do throws(E)` with a `catch where` rethrows each unmatched failure as `E`, and no final `catch` follows

### [01.1]-[GENERICS_AND_PACKS]

Primary associated types constrain a protocol in place (`some Store<Item, Failure>`), and packs project one value into many:

```swift
protocol Store<Item, Failure>: Sendable {
    associatedtype Item: Sendable
    associatedtype Failure: Error
    func fetchAll() async throws(Failure) -> [Item]
}

func gather<Root, each Value>(_ roots: [Root], _ paths: repeat KeyPath<Root, [each Value]>) -> (repeat [each Value]) {
    (repeat roots.flatMap { $0[keyPath: each paths] })
}
```

- `any Store<Order, Never>` keeps both types, where `any Store` returns `[any Sendable]`, throws `any Error`, and refuses members taking an `Item`
- `any P` values open into `<S: P>(_ value: S)`, while `[any P]` never passes to `[S]` and `any Equatable` values have no shared `==`
- `for value in repeat each pack` allows `break`, `return`, and a typed `throw`, and packs sharing an expansion (`(each A, each B)`) take one length
- `async` closures taking a parameter pack crash the compiler under `NonisolatedNonsendingByDefault`; take the pack as one tuple parameter
- Closure literals over a generic pack tuple (`Job { values in body(values) }`) crash it or never finish; pass the function (`Job(run: body)`)
- Value generic parameters take `Int` alone, and a type position refuses arithmetic (`[rows * columns of T]` fails to parse)

## [02]-[EXPRESSIONS]

`if` and `switch` are expressions as a whole `return` value, assigned value, `throw` operand, or sole body expression, and a `switch` over a tuple decides from every value at once (`Port` refuses `0`):

```swift
func port(_ stated: String?, default fallback: Port) throws(Refused) -> Port {
    switch (stated, stated.flatMap { UInt16($0) }.flatMap(Port.init(rawValue:))) {
    case (nil, _): fallback
    case (_, let port?): port
    case (let text?, nil): throw Refused(text: text)
    }
}
```

- Operands and call arguments refuse both (`f(if a { 1 } else { 2 })`), so a ternary stands there, or a `let` ahead
- Arms hold one expression or `throw`, and an arm needing steps takes a deferred `let value: T` that a statement `switch` assigns on every path
- Arms check alone against the contextual type, so `nil`, `1` beside `2.0`, and `.member` need `let value: T`, where a ternary joins both sides
- `try` and `await` stand inside an arm, as `try if` covers nothing
- `some P` results need one concrete type across arms, so branches of different types return an enum conforming to `P`, or `any P`
- Tuple subjects evaluate every element and refuse a noncopyable one, so a costly read stays in the arm using it
- `case (.idle, _)` arms fail to compile on a new state and accept a new event silently, where full pairs catch both
- `guard` stays a statement where later steps read its binding, `for` and `while let` where a turn performs an effect or ends a typed search

### [02.1]-[FOLDS_AND_UNFOLDS]

One fold over a recursive enum takes a function per case and holds its only recursion, and an unfold yields a traversal lazily from an explicit stack:

```swift
indirect enum Query: Equatable, Sendable {
    case term(String), not(Self), all([Self])

    func folded<Output>(_ term: (String) -> Output, not: (Output) -> Output, all: ([Output]) -> Output) -> Output {
        switch self {
        case .term(let text): term(text)
        case .not(let inner): not(inner.folded(term, not: not, all: all))
        case .all(let parts): all(parts.map { $0.folded(term, not: not, all: all) })
        }
    }

    var depth: Int { folded({ _ in 1 }, not: { $0 + 1 }, all: { ($0.max() ?? 0) + 1 }) }
}

func walk<Node>(from root: Node, children: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(state: [root]) { stack in
        guard let node = stack.popLast() else { return nil }
        stack += children(node).reversed()
        return node
    }
}
```

- Task threads hold a 512 KB stack beside 8 MB on the main thread, and tail calls carry no guarantee, so input of unbounded depth takes `walk`
- Releasing a long `indirect` chain recurses too and overflows a task's stack, so deep trees store nodes in one array and link by index
- `reduce(into:)` appends in place, where `reduce([]) { $0 + [$1] }` copies its accumulator each step and turns quadratic
- `sequence(state:next:)` values hold their state, so each `for` or `prefix` over one restarts from that state
- `sequence(first:next:)` and `lazy` operators store closures, so a parameter passed to them is `@escaping`
- Fixed points read `sequence(first: start, next: step).adjacentPairs().first { $0 == $1 }`, with a `prefix` bound where `step` can cycle

### [02.2]-[ALGORITHMS]

`Algorithms` members differ in laziness, order, and cost, which their names leave out:

| [INDEX] | [MEMBER]                                       | [RETURNS]              | [LIMIT]                                                 |
| :-----: | :--------------------------------------------- | :--------------------- | :------------------------------------------------------ |
|  [01]   | `adjacentPairs()`, `windows(ofCount:)`         | Lazy view              | Walks its base again on each read                       |
|  [02]   | `chunks(ofCount:)`, `compacted()`, `uniqued()` | Lazy view              | `uniqued(on:)` returns an `Array`                       |
|  [03]   | `chunked(by:)`, `chunked(on:)`                 | `Array` of slices      | Joins neighbors alone, so equal runs apart stay apart   |
|  [04]   | `grouped(by:)`, `keyed(by:)`                   | `Dictionary`           | Loses order, `OrderedDictionary(grouping:by:)` keeps it |
|  [05]   | `partitioned(by:)`                             | `(false, true)` arrays | Nonmatching elements come first                         |
|  [06]   | `partitioningIndex(where:)`                    | Index in O(log n)      | Trusts a base with every `false` ahead of every `true`  |
|  [07]   | `min(count:sortedBy:)`, `max(count:sortedBy:)` | Sorted `Array`         | Sorts whole collection once `count` passes a tenth      |
|  [08]   | `reductions(_:_:)`, `reductions(_:)`           | Running values         | One includes its seed, one starts at the first element  |

- `lazy` chains run their closures again on every read, each only as far as it goes, so `Array` ends a chain with a second reader
- `lazy.filter(test)` with a nonescaping `test`, or a lazy chain assigned to `[T]`, selects the eager `Array` overload with no warning
- `filter` and `map` ahead of `reduce` allocate an array each, and one `reduce` with a ternary allocates none
- Slices keep base indices (`[1, 2, 3][1...].startIndex` is `1`) and hold all base storage, so a stored slice becomes an `Array`
- `indices(where:)` returns a `RangeSet` that `removeSubranges(_:)`, `moveSubranges(_:to:)`, and a subscript take whole
- `Dictionary(uniqueKeysWithValues:)` traps on a repeated key, `keyed(by:)` keeps its last element, and `resolvingConflictsWith:` picks one

### [02.3]-[TEXT_PATTERNS]

Regex literals check syntax and capture types at compile time, and one static holds each pattern, as a literal in a function body compiles again per call:

```swift
struct Version: Equatable, Sendable {
    let major: Int, minor: Int
    private nonisolated(unsafe) static let pattern = /v(\d+)\.(\d+)/

    init?(tag: String) {
        guard let match = unsafe tag.wholeMatch(of: Self.pattern), let major = Int(match.1), let minor = Int(match.2) else { return nil }
        (self.major, self.minor) = (major, minor)
    }
}
```

- `Regex` is not `Sendable`, as a `TryCapture` transform can capture mutable state, so a shared one over pure transforms is `nonisolated(unsafe)`
- `text.wholeMatch(of: pattern)` answers `nil` where a transform throws, and `pattern.wholeMatch(in: text)` throws its error
- `Predicate.evaluate(_:)` throws, so `filter(#Predicate { ... })` takes `try`, and its body is one expression a store translates to a query

## [03]-[TYPES]

### [03.1]-[STATES]

Enums hold alternatives with their own fields, and a `~Copyable` struct over a stage parameter refuses a call out of order or a second use at compile time:

```swift
enum Open {}
enum Sealed {}

struct Batch<Stage>: ~Copyable { private var rows: [String] }

extension Batch<Open> {
    init() { self.init(rows: []) }
    consuming func adding(_ row: String) -> Self {
        rows.append(row)
        return self
    }
    consuming func sealed() -> Batch<Sealed> { Batch<Sealed>(rows: rows) }
}

extension Batch<Sealed> { consuming func written<Failure: Error>(to sink: ([String]) throws(Failure) -> Void) throws(Failure) { try sink(rows) } }
```

| [INDEX] | [STATE]                                | [FORM]                                                         |
| :-----: | :------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Alternatives decided at run time       | Enum with associated values, read by one exhaustive `switch`   |
|  [02]   | Field every case holds                 | Struct of that field beside an enum of what differs            |
|  [03]   | Order of calls within one scope        | `~Copyable` struct over a stage parameter                      |
|  [04]   | Same raw type, distinct meaning        | `Tagged<Owner, Raw>`, or a marker parameter (`Vector<Screen>`) |
|  [05]   | Range or format of one value           | `RawRepresentable` struct with `init?(rawValue:)`              |
|  [06]   | Rule across fields                     | Struct with a throwing `init` that its decoder calls           |
|  [07]   | Fields set together or absent together | One optional struct in place of an optional per field          |

- Stage types need `~Copyable`, as a copyable value stays usable after its transition returns
- Dropping a stage value ahead of its last call compiles with no warning, so a stage proves order and never completion
- Stored properties fix one stage (`Batch<Open>`), so a stage changing in storage is a `~Copyable` enum in an `Optional`, replaced through `take()`
- `@CasePathable @dynamicMemberLookup` reads each case as an `Optional` (`load.running`, `load.loaded?.stale`)
- `value.is(\.idle)` and `value.case` build key paths per call, orders of magnitude above `if case`, so hot loops match patterns
- `value.modify(\.running) { $0.append(item) }` copies associated storage and reports an issue on another case; use `switch consume self`
- `[case:]` on a `Result` or `Optional` holding a tuple crashes the compiler in debug builds alone; hold a struct, or `switch`
- Synthesized `Comparable` orders by case position then associated value, so a reordered case changes every sort
- `Tagged` values over a number take arithmetic and literals (`id + 1`), so an ID that never adds tags a `UUID` or `String`

### [03.2]-[VALIDATION_AND_DECODING]

Synthesized `Decodable` assigns stored properties with no call to a declared `init`. Structs with a rule across fields (`Window`, refusing `lower > upper` in a throwing `init`) state `init(from:)` through that `init`, and enums another producer extends keep an unknown value:

```swift
extension Window: Codable {
    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(lower: fields.decode(Int.self, forKey: .lower), upper: fields.decode(Int.self, forKey: .upper))
    }
}

enum Wire<Known: RawRepresentable & Sendable>: Codable, Sendable where Known.RawValue: Codable & Sendable {
    case known(Known), unknown(Known.RawValue)

    init(from decoder: any Decoder) throws {
        let raw = try Known.RawValue(from: decoder)
        self = Known(rawValue: raw).map(Self.known) ?? .unknown(raw)
    }

    func encode(to encoder: any Encoder) throws {
        let raw =
            switch self {
            case .known(let value): value.rawValue
            case .unknown(let raw): raw
            }
        try raw.encode(to: encoder)
    }
}
```

- `RawRepresentable` structs decode through `init?(rawValue:)` for `String`, `Bool`, integer, `Float`, and `Double` raw values alone
- Other raw types (`UUID`, `Date`, `Decimal`) synthesize a `{"rawValue": ...}` object that skips `init?`, so each states both coder members
- Missing keys throw `keyNotFound` even where a property has a default value, and an `Optional` property reads a missing key and `null` as `nil`
- `container.contains(.field)` tells `null` from a missing key where both mean something
- Enums with associated values code as `{"placed": {"at": 1}}`, an unlabeled value under `_0`, and more than one case key throws
- Dictionaries keyed by anything but `String` or `Int` code as a flat `[key, value]` array unless the key type is `CodingKeyRepresentable`
- `JSONSerialization` numbers answer `as? Int` for `true` and `as? Bool` for `1`, where `JSONDecoder` refuses both
- `localizedDescription` of a `DecodingError` omits its path, and interpolating the error prints path and reason
- `Date` codes as seconds since 2001 until a strategy states `.iso8601`, which reads fractional seconds and writes none

### [03.3]-[COLLECTIONS]

Access pattern selects a collection beyond `Array`, `Dictionary`, and `Set`, and limits decide where more than one fits:

| [INDEX] | [ACCESS_PATTERN]              | [COLLECTION]                      | [LIMIT]                                                  |
| :-----: | :---------------------------- | :-------------------------------- | :------------------------------------------------------- |
|  [01]   | Uniquely owned, noncopyable   | `UniqueArray`                     | Refuses copies, no `Sequence` members beside `for`-`in`  |
|  [02]   | Size fixed at compile time    | `InlineArray<N, T>` (`[N of T]`)  | Copies whole, no `==`, no `Sequence` members             |
|  [03]   | Lookup in insertion order     | `OrderedDictionary`, `OrderedSet` | Removal is O(n), and `==` compares order                 |
|  [04]   | Elements holding their own ID | `IdentifiedArray`                 | Removal is O(n)                                          |
|  [05]   | Queue open at both ends       | `Deque`                           | Offers no contiguous storage to C calls                  |
|  [06]   | Smallest or largest next      | `Heap`                            | `unordered` is its only whole read                       |
|  [07]   | Old versions kept beside new  | `TreeDictionary`, `TreeSet`       | Lookup costs more than `Dictionary`, updates share nodes |
|  [08]   | Dense small integers          | `BitSet`                          | Size follows its largest member                          |

- `IdentifiedArray(uniqueElements:)` traps on a repeated ID, `init(_:uniquingIDsWith:)` merges it, and decoding one throws `DecodingError`
- `IdentifiedArray.append(_:)` ignores an element with a known ID, `updateOrAppend(_:)` replaces it, and changing an ID through `[id:]` traps
- `OrderedSet.unordered` compares membership where order is incidental
- `for`-`in` and `indices.map { array[$0] }` read an `InlineArray`, and a `borrowing` parameter passes it without its whole copy

## [04]-[ERRORS]

Absence with one reason is `T?`, a failure callers branch on `throws(E)`, an outcome stored or gathered `Result`, and a state only a defect reaches a `precondition`. Independent checks over a sequence report every failure at once:

```swift
struct Rejections<Failure: Error>: Error { let all: [Failure] }

extension Sequence {
    func validated<Value, Failure: Error>(_ check: (Element) throws(Failure) -> Value) throws(Rejections<Failure>) -> [Value] {
        let outcomes = map { element in Result { () throws(Failure) in try check(element) } }
        let failures = outcomes.compactMap { if case .failure(let error) = $0 { error } else { nil } }
        return if failures.isEmpty { outcomes.compactMap { try? $0.get() } } else { throw Rejections(all: failures) }
    }
}
```

- Results of different types gather by `for case .failure(let rejected) in repeat each results`, then return `(repeat try (each results).get())`
- `map`, `filter`, `count(where:)`, `mapValues`, `Dictionary(grouping:by:)`, and `map` and `flatMap` of `Optional` forward `E`
- Catches answering a fallback name their reason (`catch where error.isMissing`), as `try?` over an untyped body swallows `CancellationError` too

### [04.1]-[WIDENING]

Forms below turn `E` into `any Error`, which `throws(E)` then refuses:

| [INDEX] | [WIDENS]                                                             | [KEEPS]                                                     |
| :-----: | :------------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `map { try f($0) }`                                                  | `map(f)`, `map { x throws(E) in try f(x) }`                 |
|  [02]   | `Result { try f(x) }`                                                | `Result { () throws(E) in try f(x) }`                       |
|  [03]   | `try x ?? f()`                                                       | `if let x { x } else { try f() }`                           |
|  [04]   | `reduce`, `flatMap`, `compactMap`, `compactMapValues`, `sorted(by:)` | `map(f)` ahead of a closure that never throws               |
|  [05]   | `first(where:)`, `contains(where:)`, `allSatisfy`, `min(by:)`        | `for` statement with a typed `throw`                        |
|  [06]   | `removeAll(where:)`, `forEach`                                       | `filter`, `for` statement                                   |
|  [07]   | `do` over calls failing with different types                         | `mapError` on each `Result`, or one `do throws(E)` per call |
|  [08]   | `async let`, `Task { }`, `withThrowingTaskGroup`                     | Children returning `Result<T, E>` in `withTaskGroup`        |
|  [09]   | `Task.sleep(for:)`, `Task.checkCancellation()`                       | `catch` throwing a cancellation case of `E`                 |

- `Task` initializers fix `Failure` at `Never` or `any Error`, so a stored handle is `Task<Result<T, E>, Never>`
- `catch` after a body failing with `E` holds `error` as `E`, where `catch let error as E` warns and an arm per case never counts as exhaustive
- `catch let code as Errno` over an untyped body compiles under `throws(E)` only beside a final `catch` for every other error

### [04.2]-[ERROR_TYPES]

Host failures pass through as themselves where one states the whole failure (`throws(Errno)`), and a struct joins a subject to a reason where callers branch or need the subject. One function converts every host call of its kind, and exhaustive expressions write text and `NSError` bridging:

```swift
enum DocumentReason: Equatable, Sendable { case unreadable(Errno), truncated(expected: Int, actual: Int), invalidHeader }

struct DocumentError: LocalizedError, CustomNSError, Equatable, Sendable {
    static let errorDomain = "com.example.document"
    let subject: String, reason: DocumentReason

    static func reading<Value>(_ subject: String, _ body: () throws(Errno) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw Self(subject: subject, reason: .unreadable(error)) }
    }

    var errorDescription: String? {
        let detail =
            switch reason {
            case .unreadable(let code): "unreadable (\(code))"
            case .truncated(let expected, let actual): "truncated (expected \(expected), got \(actual))"
            case .invalidHeader: "invalid header"
            }
        return "\(subject) \(detail)"
    }
    var errorCode: Int {
        switch reason {
        case .unreadable: 1
        case .truncated: 2
        case .invalidHeader: 3
        }
    }
    var errorUserInfo: [String: Any] {
        switch reason {
        case .unreadable(let code): [NSUnderlyingErrorKey: code as NSError]
        case .truncated, .invalidHeader: [:]
        }
    }
}
```

- Errors without `LocalizedError` give `localizedDescription` a type name and number, the text an alert or host log prints
- Bridged errors take their type name as domain and number enum cases with associated values first, so `errorDomain` and `errorCode` fix both
- `String(describing:)` on a reason prints Swift syntax and changes with each rename, so text a person reads comes from a `switch`
- Modules sharing one error shape state it once as `Failed<Reason: FailureReason>`, each reason enum stating domain, code, and text
- Generic types refuse static stored properties, so that shared error computes `static var errorDomain: String { Reason.domain }`
- `@CasePathable` on a reason lets callers and tests read one case (`error.reason.truncated?.expected`)

## [05]-[EFFECTS]

Transitions are synchronous functions from a state and event to the next state and effects as data, and one shell performs effects and returns each result as an event:

```swift
enum Upload: Equatable, Sendable {
    case idle, sending(attempt: Int), waiting(attempt: Int), failed(Refused)

    enum Event: Equatable, Sendable { case requested, sent, refused(Refused), elapsed }
    enum Effect: Equatable, Sendable { case send, wait(Duration) }

    func next(on event: Event) -> (state: Self, effects: [Effect]) {
        switch (self, event) {
        case (.idle, .requested), (.failed, .requested): (.sending(attempt: 1), [.send])
        case (.sending, .sent): (.idle, [])
        case (.sending(let attempt), .refused) where attempt < 5: (.waiting(attempt: attempt + 1), [.wait(.seconds(1 << attempt))])
        case (.sending, .refused(let refused)): (.failed(refused), [])
        case (.waiting(let attempt), .elapsed): (.sending(attempt: attempt), [.send])
        case (.idle, .sent), (.idle, .refused), (.idle, .elapsed), (.sending, .requested), (.sending, .elapsed): (self, [])
        case (.waiting, .requested), (.waiting, .sent), (.waiting, .refused), (.failed, .sent), (.failed, .refused), (.failed, .elapsed): (self, [])
        }
    }
}

@MainActor @Observable final class Uploader {
    private(set) var state = Upload.idle
    private let inbox = AsyncStream.makeStream(of: Upload.Event.self)

    func send(_ event: Upload.Event) { inbox.continuation.yield(event) }

    func run(_ perform: @escaping @Sendable (Upload.Effect) async -> Upload.Event) async {
        await withDiscardingTaskGroup { group in
            for await event in inbox.stream {
                let (next, effects) = state.next(on: event)
                state = next
                for effect in effects { group.addTask { [inbox] in inbox.continuation.yield(await perform(effect)) } }
            }
        }
    }
}
```

- States holding collections take `mutating func apply(_ event: Event) -> [Effect]`, as `next` copies every buffer it edits
- Nested states own their transitions, and a parent maps their effects into its own cases (`lane.apply(event).map(Effect.lane)`)
- Effects following from state alone (a published view, the next timer) come once from comparing a projection taken before and after the edit
- Projections hold the few `Equatable` fields compared, as a kept copy of whole state makes each edit copy its buffers
- `run` iterates its stream once and owns every child task, so cancelling its task cancels each effect, where `Task { }` per event outlives its owner
- Events repeat and arrive late, so an effect needing one answer sends an attempt number or ID that its transition compares
- Effects are `Equatable` enums with values alone, so a test compares arrays and no closure hides in one

### [05.1]-[DEPENDENCIES]

Dependencies are values a composition root builds once and passes down, held by the form their callers need:
- Structs of `@Sendable` closures fit operations with no shared type, as a test replaces one field and keeps the rest, and calls lose argument labels
- Protocols with associated types fit conformers holding state, a generic method, or their own `Failure`, which closure fields cannot state
- Generic parameters (`struct Session<Link: Transport>`) specialize and keep `Link.Failure`, and `any Transport<E>` fits a choice made at run time
- `@Sendable () async -> T` fields run on their caller's actor, so a closure doing CPU work from the main actor opens `{ @concurrent in`
- Parameters defaulting to a live dependency let a caller reach the network without stating it, so each caller passes a live value by name
- `@TaskLocal` fits context every layer passes unread (trace, logger), as `Task.detached` drops it and no signature shows it

### [05.2]-[OBSERVED_STATE]

`@Observable` tracks one class property at a time, so state shape decides how often readers run:
- Reading `model.state.title` subscribes to `state` whole, so fields different views read are separate properties
- Setters skip notification for an equal `Equatable` value or the same object, and every other write notifies
- In-place mutation (`model.rows.append(row)`, `model.count += delta`) notifies always, equal result or not
- `let` properties are never tracked, and a `var` no view reads (a task handle, a cache) takes `@ObservationIgnored`

### [05.3]-[ISOLATION_AND_TASKS]

Shared state takes its owner from who reads it and whether an update suspends, and each task belongs to a scope that awaits it:

| [INDEX] | [STATE]                          | [OWNER]                                | [LIMIT]                                         |
| :-----: | :------------------------------- | :------------------------------------- | :---------------------------------------------- |
|  [01]   | Immutable, or held by one task   | `Sendable` value, nonisolated function | `@concurrent` alone moves its work off an actor |
|  [02]   | Read by views or main-thread API | `@MainActor` class                     | Blocking work inside it stops every view        |
|  [03]   | Shared, each update synchronous  | `Mutex` in a `final class: Sendable`   | Body takes no `await`                           |
|  [04]   | One shared counter or flag       | `Atomic`                               | Rule across values needs a `Mutex`              |
|  [05]   | Shared, updates suspend          | `actor`                                | Calls interleave at each `await`                |
|  [06]   | Shared through a copyable struct | `OSAllocatedUnfairLock`                | Copies share one lock and its state             |

- `Mutex` locked again on one thread kills the process, so `withLock { $0.apply(event) }` returns effects its caller performs unlocked
- Cancellation runs `onCancel` and `onTermination` under the task's own lock, which `yield` and `resume` take to wake that task
- Locks a cancellation handler takes are released ahead of every `yield` and `resume`, as holding one across them deadlocks under load
- Actor and main-actor state read ahead of an `await` is stale after it, so a decision and its write share one synchronous step
- Work excluding others across an `await` runs from one consumer of an inbox stream, or in a `Task` awaiting the task before it
- `Task { }` keeps a global actor, and an `actor` instance only where its closure uses `self`, while `Task.immediate` starts on either
- `addTask` and `async let` children leave their creator's actor for the global executor
- `async let` values a scope never reads are cancelled and awaited at its end, which suits a helper bound to a body and loses work meant to finish
- `withTaskGroup` keeps every finished result until a loop reads it, so children without a result take `withDiscardingTaskGroup`
- Synchronous helpers in async code still block on `DispatchSemaphore` or `flock`, and enough waits stop every task, so await a continuation

## [06]-[LIBRARIES]

### [06.1]-[ACCESS_AND_IMPORTS]

Declarations take the narrowest level that reaches their callers, as each level changes what compilers synthesize and optimize:

| [INDEX] | [LEVEL]             | [REACHES]                                   | [EFFECT]                                                 |
| :-----: | :------------------ | :------------------------------------------ | :------------------------------------------------------- |
|  [01]   | `private`           | Enclosing type and its extensions in a file | Makes memberwise `init` private where no default stands  |
|  [02]   | `internal`          | Module                                      | Memberwise `init` and `Sendable` synthesize              |
|  [03]   | `package`           | Modules built with one `-package-name`      | Needs a written `init`, infers `Sendable`, never inlines |
|  [04]   | `public`            | Every client                                | Needs a written `init`, infers no `Sendable`             |
|  [05]   | `@usableFromInline` | Client copies of `@inlinable` bodies        | Lets such a body call an internal symbol                 |

- SwiftPM passes its package identity as `-package-name`, and an Xcode target joins by setting `SWIFT_PACKAGE_NAME` to the same value
- `import` is `internal`, so a public signature naming another module's type takes `public import`, and an unused `public import` fails as a warning
- Files import each module with members they call, as a dependency's own imports add no members
- Clients load modules an import marks `internal` too, unless library evolution is on, so a C wrapper target gives clients its search paths
- `Geometry::Point` reads a type from a module holding a type of its own name, where `Geometry.Point` looks inside that type
- Targets split by dependency: values and transitions import no UI or C module, and each host adapter is a target of its own

### [06.2]-[ENTRY_POINTS]

Call sites read as one short expression with every variant behind implicit members of one generic `init`:

```swift
public protocol Transport<Failure>: Sendable {
    associatedtype Failure: Error
    func send(_ body: Data) async throws(Failure) -> Data
}

extension Transport where Self == Loopback { public static var loopback: Self { Self() } }
extension Transport where Self == HTTP { public static func http(_ host: String) -> Self { Self(host: host) } }

public struct Session<Link: Transport>: Sendable {
    private let link: Link
    public init(over link: Link) { self.link = link }
    public func echo(_ text: String) async throws(Link.Failure) -> String { String(decoding: try await link.send(Data(text.utf8)), as: UTF8.self) }
}
```

- `Session(over: .http(host))` infers `Link` from the constrained static, and a `Link` with `Failure == Never` calls `echo` without `try`
- Defaults replace overloads that add a parameter, and a public default expression names public symbols alone
- Overloads differing only in a defaulted label stay ambiguous at a call omitting both, and an overload with no default wins over one with it
- Defaults fix a generic parameter (`returning _: T.Type = JSON.self`, `(some Encodable)? = Never?.none`), where a `nil` default leaves it uninferred
- Options most callers leave alone form one struct of defaulted `var` fields that callers edit in `(inout Options) -> Void`, under an empty `init()`
- Resources closing through an `await` open around a body (`withSession(to:) { session in ... }`), as `deinit` cannot suspend
- Resources closing through a plain call are `~Copyable` values closing in `deinit`
- Long-running work is `func run() async throws(E)` in a task its caller owns, where a `start()` and `stop()` pair hides one
- Failures ending one item of a running call reach its caller as `Result` elements or a required closure, and `throws(E)` ends the whole call

### [06.3]-[RESULT_BUILDERS]

Builders fit nested declarations with conditions inside, and one generic over its element serves every type:

```swift
@resultBuilder public enum ListBuilder<Element>: Sendable {
    public static func buildExpression(_ element: Element) -> [Element] { [element] }
    public static func buildPartialBlock(first: [Element]) -> [Element] { first }
    public static func buildPartialBlock(accumulated: [Element], next: [Element]) -> [Element] { accumulated + next }
    public static func buildOptional(_ elements: [Element]?) -> [Element] { elements ?? [] }
    public static func buildEither(first: [Element]) -> [Element] { first }
    public static func buildEither(second: [Element]) -> [Element] { second }
    public static func buildArray(_ groups: [[Element]]) -> [Element] { groups.flatMap(\.self) }
}

extension Array { public init(@ListBuilder<Element> _ build: () -> Self) { self = build() } }
```

- `buildExpression` over the builder's own `Element` types implicit members (`.hide(id)`), which a generic `buildPartialBlock(first:)` alone refuses
- Empty braces need `buildBlock()`, and a list inside a block needs a second `buildExpression` over `[Element]`

### [06.4]-[PUBLIC_COMMITMENTS]

Clients compile against every public detail, so each choice fixes what a later release can change:
- Public enums are exhaustive for clients, so a new case breaks each `switch` unless `@nonexhaustive` had clients write `@unknown default`
- Protocol requirements bind every conformer, so a new one needs an extension default, and a protocol no client conforms to stays `package`
- `throws(E)` commits callers to `E` and its cases, so a library failure is a struct with a `@nonexhaustive` reason
- `some P<Item>` results hide a lazy chain or wrapper type, where a concrete return type commits to each layer
- New defaulted parameters keep calls compiling and break function references to that name
- `@inlinable` bodies compile into clients, so a fixed defect stays in each client until its rebuild
- Conforming another module's type to another module's protocol takes `@retroactive`, and collides once either owner adds it; wrap the type

## [07]-[PERFORMANCE]

### [07.1]-[DISPATCH]

Calls cost by what the optimizer sees at the call site, listed from cheapest:

| [INDEX] | [CALL]                                           | [COST]                                                       |
| :-----: | :----------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Concrete type, or generic in one module          | Specializes and inlines                                      |
|  [02]   | `@inlinable` generic, literal `\.field` in `map` | Same as concrete in release builds                           |
|  [03]   | Stored closure                                   | One indirect call, blocking loop vectorization               |
|  [04]   | `any P`                                          | Witness lookup, and a heap box per value over 3 words        |
|  [05]   | Stored `KeyPath`                                 | Interprets its components per read                           |
|  [06]   | Public generic too long to inline across modules | Witness call per iterator step and member                    |
|  [07]   | `is(_:)` and `.case` of `@CasePathable`          | Builds and compares key paths per value, costing most by far |

- Release builds hand importers short public bodies by size, loops and generics included, and `@inlinable` alone hands over a long one
- `package` functions never inline across modules on their own, and `@inlinable package` does
- `@specialized(where S == [Int])` prebuilds one version behind a type check at entry, for a body too large or private to publish
- Library evolution and builds without whole-module optimization inline nothing but `@inlinable` members
- `swiftc -O -wmo -emit-sil <files>` prints `witness_method` in unspecialized generics, `open_existential_addr` for `any`, `alloc_ref` for objects

### [07.2]-[COPIES_AND_ALLOCATION]

Mutation stays in place while one reference holds a buffer, and a pattern binding is a second reference, so an enum's storage moves out before it changes:

```swift
enum Buffer: Sendable {
    case empty, filling([UInt8]), full([UInt8])

    mutating func append(_ byte: UInt8) {
        switch consume self {
        case .empty: self = .filling([byte])
        case .filling(var bytes):
            bytes.append(byte)
            self = bytes.count < 4096 ? .filling(bytes) : .full(bytes)
        case .full(let bytes): self = .full(bytes)
        }
    }
}
```

| [INDEX] | [COPIES_STORAGE]                                        | [EDITS_IN_PLACE]                                                |
| :-----: | :------------------------------------------------------ | :-------------------------------------------------------------- |
|  [01]   | `switch self { case .filling(var bytes): ... }`         | `switch consume self`, each path assigning `self`               |
|  [02]   | `if var rows = table[key] { ...; table[key] = rows }`   | `table[key]?.append(row)`, `[key, default: []]`                 |
|  [03]   | `if var list = optional { ...; optional = list }`       | `optional?.append(item)`, `optional.take()`                     |
|  [04]   | `var next = self; next.rows.append(row); return next`   | `consuming func` editing `self` and returning it                |
|  [05]   | `self.state = state.adding(row)` on a stored property   | `mutating` method, `exchange(&state, with: .empty).adding(row)` |
|  [06]   | `for key in table.keys { table[key]?.append(row) }`     | `for key in Array(table.keys)`, as `keys` holds the table       |
|  [07]   | `reserveCapacity(count + n)` ahead of each small append | One `reserveCapacity` for a known total                         |

- `Array(capacity:initializingWith:)` writes an `OutputSpan` and skips the uniqueness check each `append` makes
- `String` stores up to 15 UTF-8 bytes inline, and one more byte allocates

### [07.3]-[TYPE_CHECKING]

Overload sets multiply along a chain, so one expression can cost more to compile than its file:
- `String.init` and other names with many overloads multiply a chain's cost, and a closure (`{ String($0.id) }`) cuts it
- Fused steps check faster than separate ones: `map { $0.value * 2 }` over `map(\.value).map { $0 * 2 }`, and one `reduce` over `map` then `reduce`
- Operators passed by name (`reduce(0, +)`, `sorted(by: >)`) try every overload, which a closure (`{ $0 + $1 }`) narrows
- `let` between steps splits a search with or without a stated type, and typed closure parameters change nothing
- `lazy` ahead of a chain adds an overload per step, and importing `Foundation` or `SwiftUI` adds operators to every search
- `-Xfrontend -warn-long-expression-type-checking=<ms>` names each slow expression, its milliseconds moving with machine load
- `-Xfrontend -warn-long-expression-type-checking-scopes -Xfrontend <count>` names them by a count equal on every machine

---
name: swift-coding
description: "Use when writing or reviewing Swift source, covering expression-oriented APIs, algebraic types, collections, typed errors, ownership, concurrency, effects, interoperability, and performance"
---

# [SWIFT_CODING]

Functional, expression-oriented Swift with algebraic value types, typed failures, and effects behind one shell. Use domain primitives from these modules before writing custom code.

| [INDEX] | [DOMAIN]                  | [MODULES]                                                                                  |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------------- |
|  [01]   | Language                  | Standard library, Swift Concurrency, `Synchronization`, `Observation`                      |
|  [02]   | Collections               | `OrderedCollections`, `DequeModule`, `HeapModule`, `HashTreeCollections`, `BitCollections` |
|  [03]   | Identifiers               | `Tagged`, `IdentifiedCollections`                                                          |
|  [04]   | Algorithms                | `Algorithms`, `AsyncAlgorithms`                                                            |
|  [05]   | Enum cases                | `CasePaths` for `@CasePathable`, reexporting `CasePathsCore` for path readers              |
|  [06]   | Files, processes, sockets | `System`, `Subprocess`, `Network`                                                          |
|  [07]   | Settings                  | `Configuration`, `ServiceLifecycle`, `UnixSignals`                                         |
|  [08]   | Observability             | `Logging`, `Metrics`, `Tracing`, `Instrumentation`, `OTel`, `OTelSemanticConventions`      |
|  [09]   | Macros                    | `SwiftSyntaxMacros`, `SwiftSyntaxBuilder`, `SwiftDiagnostics`                              |
|  [10]   | Programs                  | `ArgumentParser` for command lines, `Sparkle` for app updates                              |

[REFERENCES]:
- [01]-[OWNERSHIP](references/ownership.md): `~Copyable`/`~Escapable` lifetimes, `Span`/`OutputSpan`, `borrow`/`mutate`, `Mach.Port`, `@safe`
- [02]-[CONCURRENCY](references/concurrency.md): Custom executors, keyed task caches, replies by ID, races, shields, callback bridges, target settings
- [03]-[STREAMS](references/streams.md): `AsyncSequence` primitives, `Observations`, `AsyncChannel`, `AsyncAlgorithms`, replay to readers, fan-in
- [04]-[MACROS](references/macros.md): `SwiftSyntaxMacros` roles, `SwiftDiagnostics`, case switches, tagged enum encoding, stored field tables
- [05]-[SYSTEM](references/system.md): `FileDescriptor` locks, `Subprocess`, `kqueue` exits, `NetworkListener`, `Configuration`, `ServiceGroup`
- [06]-[MACOS](references/macos.md): XPC peers, Keychain, `SMAppService`, `AppIntents`, `Sparkle`, `MetricKit`, capture, event taps, crash-safe state
- [07]-[INTEROPERABILITY](references/interoperability.md): C++26, `@objc @implementation`, `@c`, `@section`, C arrays, `CFGetTypeID`, audit tokens
- [08]-[VIEWS](references/views.md): SwiftUI text fields, keys, identity, scrolling, reduced motion, and AppKit animations and alerts beside them

Use `swift:swift-build` for manifests, compiler features, and warning groups, `swift:swift-testing` for suites, `code:benchmark` for benchmarks, and `swift:swift-debugging` for runtime defects.

## [01]-[FUNCTIONS]

Signatures state failure, isolation, and ownership. A function taking a closure can forward its failure type and actor.

| [INDEX] | [SIGNATURE]                     | [CONTRACT]                                                                                |
| :-----: | :------------------------------ | :---------------------------------------------------------------------------------------- |
|  [01]   | `throws(E)`                     | `E` names every failure, and `Never` removes `try` from call sites                        |
|  [02]   | `nonisolated(nonsending) async` | Uses caller isolation without transferring arguments or results                           |
|  [03]   | `@concurrent ... async`         | Leaves its caller's actor, so arguments are `Sendable` or local values nothing else holds |
|  [04]   | `@isolated(any) () async -> T`  | Retains the closure's isolation when stored or passed                                     |
|  [05]   | `sending T`                     | Transfers a disconnected non-`Sendable` region, ending access from its previous actor     |
|  [06]   | `borrowing T`, `consuming T`    | One reads and escapes only as `copy value`, one edits it and ends a `~Copyable` argument  |
|  [07]   | `some P`, `any P<Item>`         | One fixes a type per call and specializes, one stores mixed types behind dynamic dispatch |

- Values a body would read from its process (`Date`, `Locale`, `Calendar`, `UUID`, clock, random generator) are parameters a composition root fills
- `NonisolatedNonsendingByDefault` makes caller isolation the default for nonisolated async functions
- `Dictionary` and `Set` order differs between equal values, `hashValue` between processes, so output sorts its keys or reads an `OrderedDictionary`
- Key path literals convert to `@Sendable` functions, and a stored path crossing isolation is `any KeyPath<Root, Value> & Sendable`
- Enum constructors are functions of their associated values, so `zip(ids, dates).map(Event.placed)` builds cases without a closure
- Function references keep every parameter, so `map(parse)` fails where `parse` defaults its second
- Sleeps throw at once in a cancelled task, so a retry wrapping its sleep in `try?` alone repeats its work with no delay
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
- Packs sharing an expansion (`(each A, each B)`) take one length
- Pass an already typed function over a pack tuple directly to preserve its generic shape, failure, and isolation
- Build a heterogeneous cache key from its pack before entering `Mutex.withLock`, keeping the pack's type identity when storing type-erased values
- Value generics accept only `Int`. In types, `LiteralExpressions` folds `[(2 * 3) of T]` to `[6 of T]` but rejects arithmetic on unknown extents

## [02]-[EXPRESSIONS]

Bodies are expressions, and a `switch` expression can be a complete `return` or `throw` operand, an assigned value, or the sole expression in a body.

```swift
func port(_ stated: String?, default standard: Port) throws(Refused) -> Port {
    switch (stated, stated.flatMap { UInt16($0) }.flatMap(Port.init(rawValue:))) {
    case (nil, _): standard
    case (_, let port?): port
    case (let text?, nil): throw Refused(text: text)
    }
}
```

- Bind a conditional expression to a `let` before passing it as an argument, typed where arms need context for `nil` or implicit members
- Put `try` and `await` inside the arm doing the work. An optional chain can call an async member, and a `nil` arm of an optional `switch` can await
- `some P` needs one concrete result type across arms. Use a conforming enum for closed alternatives or `any P` for an open set
- In an optional enum match, the case pattern can omit `?`. A binding such as `case let value?` uses `?` to unwrap the value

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
        stack.popLast().map { node in
            stack.append(contentsOf: children(node).reversed())
            return node
        }
    }
}
```

- Tail calls carry no guarantee, so traversal of unbounded depth uses an explicit stack
- Links from outside (symlinks, accessibility children, graphs) can form a cycle, so their walk keeps visited identities or a limit of elements
- Releasing a long `indirect` chain recurses too and overflows a task's stack, so deep trees store nodes in one array and link by index
- Use one owned stack for a depth-first sequence, and generate growing results with `map`, `flatMap`, or `joined()`
- `walk` calls `children` before yielding each node, even when `first(where:)` matches the root
- For a chain, `sequence(first: root, next: parent).prefix(limit).first(where: matches)` calls `parent` only when the search needs another node
- `sequence(first:next:)` and `lazy` operators store closures, so a parameter passed to them is `@escaping`

### [02.2]-[ALGORITHMS]

`Algorithms` members differ in laziness, order, and cost, which their names leave out:

| [INDEX] | [MEMBER]                                       | [RETURNS]              | [LIMIT]                                                      |
| :-----: | :--------------------------------------------- | :--------------------- | :----------------------------------------------------------- |
|  [01]   | `adjacentPairs()`, `windows(ofCount:)`         | Lazy view              | Windows require a positive count                             |
|  [02]   | `chunks(ofCount:)`, `compacted()`, `uniqued()` | Lazy view              | `lazy.uniqued(on:)` keeps first occurrences by projection    |
|  [03]   | `chunked(by:)`, `chunked(on:)`                 | Runs of slices         | Lazy collection overloads find the first run at construction |
|  [04]   | `grouped(by:)`, `keyed(by:)`                   | `Dictionary`           | `OrderedDictionary(grouping:by:)` keeps first key appearance |
|  [05]   | `partitioned(by:)`                             | `(false, true)` arrays | Nonmatching elements come first                              |
|  [06]   | `partitioningIndex(where:)`                    | First true or end      | False before true, O(log n) for random access                |
|  [07]   | `min(count:sortedBy:)`, `max(count:sortedBy:)` | Sorted `Array`         | Collection overload can sort the entire input                |
|  [08]   | `reductions(_:_:)`, `reductions(_:)`           | Running values         | Explicit seed appears first, `lazy` defers the fold          |

- Use `lazy` for pure transforms that can stop early. Store an `Array` when readers need stable random access or reuse derived values
- `lazy.filter(test)` with a nonescaping `test`, or a lazy chain assigned to `[T]`, selects the eager `Array` overload with no warning
- Eager filtering and mapping construct intermediate arrays. Use a lazy chain or one fold to skip those allocations
- Slices preserve base indices and can retain the full backing buffer. Copy small slices that outlive their base into `Array`
- `indices(where:)` returns a `RangeSet` that a subscript takes whole
- Choose duplicate handling at input construction. Use `uniqueKeysWithValues:` for proven uniqueness and `uniquingKeysWith:` to combine repeated keys
- `keyed(by:)` keeps the last element per key. Its `resolvingConflictsWith:` closure gets the key and both values

### [02.3]-[TEXT_PATTERNS]

Regex literals check syntax and capture types at compile time, and one static holds each pattern, as a literal in a function body compiles again per call:

```swift
struct Version: Equatable, Sendable {
    let major: Int, minor: Int
    private nonisolated(unsafe) static let pattern = /v(\d+)\.(\d+)/

    static func parsed(_ tag: String) -> Self? {
        switch unsafe tag.wholeMatch(of: pattern).map({ (Int($0.1), Int($0.2)) }) {
        case let (major?, minor?)?: Self(major: major, minor: minor)
        case (nil, _)?, (_, nil)?, nil: nil
        }
    }
}
```

- `Regex` is not `Sendable`, as a `TryCapture` transform can capture mutable state, so a shared one over pure transforms is `nonisolated(unsafe)`
- `text.wholeMatch(of: pattern)` answers `nil` where a transform throws, and `pattern.wholeMatch(in: text)` throws its error
- `Predicate.evaluate(_:)` throws, so `filter(#Predicate { ... })` takes `try`, and its body is one expression a store translates to a query

## [03]-[TYPES]

### [03.1]-[STATES]

Constrain operations by stage. Make the owner `~Copyable` so a consuming transition prevents reuse of the previous state.

```swift
enum Open {}
enum Sealed {}

struct Batch<Stage>: ~Copyable { private let rows: [String] }

extension Batch<Open> {
    init() { self.init(rows: []) }
    consuming func adding(_ row: String) -> Self { Self(rows: rows + [row]) }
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

- Stages enforce call order. A caller can still discard the owner before the last transition
- `@CasePathable @dynamicMemberLookup` reads each case as an `Optional` (`load.running`, `load.loaded?.stale`)
- `value.is(\.idle)` and `value.case` build key paths per call, costing orders of magnitude above a `switch` pattern
- Match `Result` with a `switch` when its success type is a tuple, including `Void`. Either case-path projection can fail during code generation
- Synthesized `Comparable` orders by case position then associated value, so a reordered case changes every sort
- `Tagged` values over a number take arithmetic and literals (`id + 1`), so an ID that never adds tags a `UUID` or `String`

### [03.2]-[VALIDATION_AND_DECODING]

Synthesized `Decodable` assigns stored properties with no call to a declared `init`. Structs with a rule across fields (`Window`, refusing `lower > upper` in a throwing `init`) state `init(from:)` through that `init`, and enums another producer extends keep an unknown value:

```swift
extension Window: Codable {
    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(lower: fields.decode(Int.self, forKey: .lower), upper: fields.decode(Int.self, forKey: .upper))
    }
}

enum Wire<Known: RawRepresentable & Sendable>: Codable, Sendable where Known.RawValue: Codable & Sendable {
    case known(Known), unknown(Known.RawValue)

    init(from decoder: any Decoder) throws(any Error) {
        let raw = try Known.RawValue(from: decoder)
        self = Known(rawValue: raw).map(Self.known) ?? .unknown(raw)
    }

    func encode(to encoder: any Encoder) throws(any Error) {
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
- Synthesized decoding requires keys for nonoptional fields it initializes, defaults included, and an optional reads a missing key or `null` as `nil`
- Equal sets encode to different JSON, so a coder writes their elements sorted, and a change is found by comparing decoded values
- Extensions of `KeyedEncodingContainer` with `encode` and `encodeIfPresent` over a `Set` sort it in every synthesized coder that sees them
- `allKeys` holds names a `keyDecodingStrategy` converted, so fields kept for writing back decode as `[String: Value]`, which keeps their spelling
- JSON holds no NaN or infinity, so a type refuses one where it is read, as a 0 written for it states a measurement nobody made
- `nestedContainer`, `nestedUnkeyedContainer`, and `superEncoder(forKey:)` cannot throw, and `JSONEncoder` traps on one over a key it already wrote
- Settings a person edits decode each field over `Self()` through `decodeIfPresent`, as a file naming one field otherwise fails whole
- `prefix(_:)`, `suffix(_:)`, `a..<b`, and `repeatElement(_:count:)` trap on negative or reversed numbers, so the type decoding them clamps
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
|  [01]   | Uniquely owned, noncopyable   | `UniqueArray`                     | Refuses copies, no `Sequence` members                    |
|  [02]   | Size fixed at compile time    | `InlineArray<N, T>` (`[N of T]`)  | Inline storage, borrowing iteration via `Iterable`        |
|  [03]   | Lookup in insertion order     | `OrderedDictionary`, `OrderedSet` | Removal is O(n), and `==` compares order                 |
|  [04]   | Elements holding their own ID | `IdentifiedArray`                 | Removal is O(n)                                          |
|  [05]   | Queue open at both ends       | `Deque`                           | Offers no contiguous storage to C calls                  |
|  [06]   | Smallest or largest next      | `Heap`                            | `unordered` is its only whole read                       |
|  [07]   | Old versions kept beside new  | `TreeDictionary`, `TreeSet`       | Lookup costs more than `Dictionary`, updates share nodes |
|  [08]   | Dense small integers          | `BitSet`                          | Size follows its largest member                          |

- `IdentifiedArray(uniqueElements:)` traps on a repeated ID, `init(_:uniquingIDsWith:)` merges it, and decoding one throws `DecodingError`
- `IdentifiedArray.append(_:)` ignores an element with a known ID, `updateOrAppend(_:)` replaces it, and changing an ID through `[id:]` traps
- `OrderedSet.unordered` compares membership where order is incidental
- `indices.map { array[$0] }` reads an `InlineArray`, and a `borrowing` parameter passes it without its whole copy
- With `Equatable` elements, `InlineArray` supports direct `==` before its `Equatable` conformance is available to generic code
- `mapKeyedValues` transforms values with their keys and retains the hash layout. `compactMapKeyedValues` can also discard entries

## [04]-[ERRORS]

Return a `Result` from a nonthrowing closure that needs to carry a typed failure. A lazy search can then stop at its first match or failure.

```swift
func firstMatch<Element, Match, E: Error>(
    in values: some Sequence<Element>, _ match: @escaping (Element) throws(E) -> Match?
) throws(E) -> Match? {
    let outcome = values.lazy
        .map { element in Result { () throws(E) in try match(element) } }
        .first {
            switch $0 {
            case .success(nil): false
            case .success(.some), .failure: true
            }
        }
    return try outcome?.get()
}
```

- Read typed values from a pack of results with `(repeat try (each results).get())`
- Loops of cleanup catch per item, as one `try` around them leaves every item after the first failure behind
- Catches recovering a value name their reason (`catch where error.isMissing`), as `try?` over an untyped body swallows `CancellationError` too

### [04.1]-[WIDENING]

Forms below turn `E` into `any Error`, which `throws(E)` then refuses:

| [INDEX] | [WIDENS]                                                                | [KEEPS]                                                      |
| :-----: | :---------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | `map { try f($0) }`                                                     | `map(f)`, `map { x throws(E) in try f(x) }`                  |
|  [02]   | `Result { try f(x) }`                                                   | `Result { () throws(E) in try f(x) }`                        |
|  [03]   | Throwing right operand of `??`, `&&`, or `\|\|`                         | Match the left operand and keep the throwing call in one arm |
|  [04]   | `reduce`, `flatMap`, `compactMap`, `compactMapValues`, `sorted(by:)`    | `map(f)` first when every element needs evaluation           |
|  [05]   | `first(where:)`, `contains(where:)`, `allSatisfy`, `firstIndex(where:)` | Lazy outcomes for a short-circuit search                     |
|  [06]   | `items.removeAll(where: remove)` when replacing the array                | `try items.filter { item throws(E) in try !remove(item) }`   |
|  [07]   | `do` over calls failing with different types                            | `mapError` on each `Result`, or one `do throws(E)` per call  |
|  [08]   | `async let`, `Task { }`, `withThrowingTaskGroup`                        | Children returning `Result<T, E>` in `withTaskGroup`         |
|  [09]   | `Task.sleep(for:)`, `Task.checkCancellation()`                          | `catch` throwing a cancellation case of `E`                  |
|  [10]   | `MainActor.run`, `TaskLocal.withValue`                                  | Direct typed actor call, or a `Result<T, E>` stored in scope |

- Read failure types on overloads. `Optional.flatMap` and `Dictionary.compactMapKeyedValues` preserve typed errors
- Errors of modules calling an SDK adopt a protocol whose `init(_ error: any Error)` returns an error already `Self` and classifies any other
- Libraries add a typed overload where a widening member recurs, never a cast at its call site
- Widening `throws(E)` to `any Error` keeps each `case let failure as E` compiling, and errors once wrapped as `E` fall to `default`
- `Task` initializers fix `Failure` at `Never` or `any Error`, so a stored handle is `Task<Result<T, E>, Never>`
- `catch` after a body failing with `E` holds `error` as `E`, where `catch let error as E` warns and an arm per case never counts as exhaustive
- `catch let code as Errno` over an untyped body compiles under `throws(E)` only beside a final `catch` for every other error

### [04.2]-[ERROR_TYPES]

Share a failure type across operations with the same recovery contract. Cases hold the source error or the affected domain value. Convert a host failure once at its boundary and derive display text and `NSError` bridging from the case.

```swift
@CasePathable @dynamicMemberLookup enum ArchiveError: Error {
    case unreadable(Errno, at: FilePath), undecodable(DecodingError), truncated(expected: Int, actual: Int)

    static func catching<Value, Failure>(as convert: (Failure) -> Self, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        try Result(catching: body).mapError(convert).get()
    }
}

extension ArchiveError: LocalizedError, CustomNSError {
    var errorDescription: String? {
        switch self {
        case .unreadable(let code, let path): "\(path) is unreadable (\(code))"
        case .undecodable(let error): "archive index does not decode: \(error)"
        case .truncated(let expected, let actual): "archive holds \(actual) of \(expected) bytes"
        }
    }
    var errorCode: Int {
        switch self {
        case .unreadable: 1
        case .undecodable: 2
        case .truncated: 3
        }
    }
    var errorUserInfo: [String: Any] {
        switch self {
        case .unreadable(let code, _): [NSUnderlyingErrorKey: code as NSError]
        case .undecodable(let error): [NSUnderlyingErrorKey: error as NSError]
        case .truncated: [:]
        }
    }
}
```

- `try ArchiveError.catching(as: { .unreadable($0, at: path) }) { () throws(Errno) in try Stat(path) }` keeps `Errno` in the case it builds
- Match a caught error by pattern (`catch .truncated`, `case .failure(.truncated)`), as `DecodingError` and framework payloads have no `==`
- `NSError` equality reads domain and case position, so `.missing(1)` equals `.missing(2)`, and errors synthesize `Equatable` from their payloads
- Cases witness static requirements (`static var cancelled: Self { get }`), so a generic operation throws its caller's error without an argument
- Conversion between own errors names its function (`as: AppError.init`), as an `init(_: any Error)` full of casts compiles without a type added later
- `Codable` permits arbitrary errors. Wrap a failure as `DecodingError` or `EncodingError` when it needs a coding path or an encoding context
- Spell `throws(any Error)` when a boundary intentionally forwards an open set of errors
- Errors without `LocalizedError` give `localizedDescription` a type name and number, the text an alert or host log prints
- Bridged errors take their type name as domain and number cases with associated values first, so `errorCode` fixes each number
- `String(describing:)` on a case prints Swift syntax and changes with each rename, so text a person reads comes from a `switch`
- Modules sharing domain, code, and text of errors state them once in a protocol over the enum, or in an attached macro reading its cases
- `@CasePathable` lets callers and tests read one case (`error.truncated?.expected`), never its message text

## [05]-[EFFECTS]

Transitions are synchronous functions from a state and event to the next state and effects as data, and one shell performs effects and returns each result as an event:

```swift
import Foundation

enum Upload<Failure: Error>: Sendable {
    case idle, sending(UUID), failed(Failure)

    enum Event: Sendable { case requested(UUID), completed(UUID, Result<Void, Failure>) }

    func next(on event: Event) -> (state: Self, upload: UUID?) {
        switch (self, event) {
        case (.idle, .requested(let id)), (.failed, .requested(let id)): (.sending(id), id)
        case (.sending(let active), .completed(let id, let result)) where active == id:
            switch result {
            case .success: (.idle, nil)
            case .failure(let refused): (.failed(refused), nil)
            }
        case (.sending, .requested), (_, .completed): (self, nil)
        }
    }
}
```

- Nested states own their transitions, and a parent maps their effects into its own cases (`lane.next(on: event).effects.map(Effect.lane)`)
- Effects following from state alone (a published view, the next timer) come once from comparing a projection taken before and after a transition
- Projections hold the few `Equatable` fields compared, as comparing whole states walks every buffer
- Give the inbox one consumer and scope concurrent effects to its child task group so cancellation reaches each effect
- Supply attempt identities at the effect boundary. Delayed results apply their transitions to matching reservations
- Return effect values without closures. Use an enum for effect kinds with distinct data

### [05.1]-[DEPENDENCIES]

Dependencies are values a composition root builds once and passes down, held by the form their callers need:
- Structs of `@Sendable` closures fit operations with no shared type, as a test replaces one field and keeps the rest, and calls lose argument labels
- Protocols with associated types fit conformers holding state, a generic method, or their own `Failure`, which closure fields cannot state
- Generic parameters (`struct Session<Link: Transport>`) specialize and keep `Link.Failure`, and `any Transport<E>` fits a choice made at run time
- Use `@concurrent` for a CPU-bound async dependency whose inputs and result can cross isolation
- Parameters defaulting to a live dependency let a caller reach the network without stating it, so each caller passes a live value by name
- `@TaskLocal` fits context every layer passes unread (trace, logger), as `Task.detached` drops it and no signature shows it

### [05.2]-[OBSERVED_STATE]

`@Observable` tracks one class property at a time, so state shape decides how often readers run:
- Put independently observed fields in separate properties when readers only need a part of a stored value
- Observable setters can suppress equal assignments. In-place modification notifies without comparing the entire value
- `let` properties are never tracked, and a `var` no view reads (a task handle, a cache) takes `@ObservationIgnored`
- Project every input to a derived result into its `.task(id:)` key so change and cancellation follow the same work
- Use `onGeometryChange` or `onScrollGeometryChange` with a small `Equatable` projection for the geometry a view actually uses

### [05.3]-[ISOLATION_AND_TASKS]

Shared state takes its owner from who reads it and whether an update suspends, and each task belongs to a scope that awaits it:

| [INDEX] | [STATE]                           | [OWNER]                                | [LIMIT]                                         |
| :-----: | :-------------------------------- | :------------------------------------- | :---------------------------------------------- |
|  [01]   | Immutable, or held by one task    | `Sendable` value, nonisolated function | `@concurrent` alone moves its work off an actor |
|  [02]   | Read by views or main-thread API  | `@MainActor` class                     | Blocking work inside it stops every view        |
|  [03]   | Shared, each update synchronous   | `Mutex` in a `final class: Sendable`   | Body takes no `await`                           |
|  [04]   | One shared counter or flag        | `Atomic`                               | Rule across values needs a `Mutex`              |
|  [05]   | Shared, updates suspend           | `actor`                                | Calls interleave at each `await`                |
|  [06]   | Shared through a copyable struct  | `OSAllocatedUnfairLock`                | Copies share one lock and its state             |
|  [07]   | Non-`Sendable` value held to send | `Disconnected` in a `Mutex` or actor   | `consume()` ends it, returning `sending Value`  |

- `Mutex` locked again on one thread kills the process, so `withLock` returns the effects of a transition for its caller to perform unlocked
- Status of blocking work takes a lock apart from the work, as one lock over both holds each reader, the main thread included, until the disk answers
- Cancellation runs `onCancel` and `onTermination` under the task's own lock, which `yield` and `resume` take to wake that task
- Locks a cancellation handler takes are released ahead of every `yield` and `resume`, as holding one across them deadlocks under load
- Actor state can change across an `await`. Re-read state after suspension or match the initiating revision before publishing
- Work excluding others across an `await` runs from one consumer of an inbox stream, or in a `Task` awaiting the task before it
- `Task { }` inherits a global actor or a captured isolated parameter (including `self`). `Task.immediate` inherits isolation even without a capture
- Task groups accept `@isolated(any)` operations and preserve their isolation. Use `@concurrent` work to leave an actor explicitly
- `async let` values a scope never reads are cancelled and awaited at its end, which suits a helper bound to a body and loses work meant to finish
- `withTaskGroup` keeps every finished result until read, so children without a result take `withDiscardingTaskGroup`
- Synchronous helpers in async code still block on `DispatchSemaphore` or `flock`, and enough waits stop every task, so await a continuation
- `Disconnected` replaces `nonisolated(unsafe)` storage and `@unchecked Sendable` boxes that queue a value before sending it

## [06]-[LIBRARIES]

### [06.1]-[ACCESS_AND_IMPORTS]

Declarations take the narrowest level that reaches their callers, as each level changes what compilers synthesize and optimize:

| [INDEX] | [LEVEL]             | [REACHES]                                   | [EFFECT]                                                           |
| :-----: | :------------------ | :------------------------------------------ | :----------------------------------------------------------------- |
|  [01]   | `private`           | Enclosing type and its extensions in a file | Private storage without an initial value narrows memberwise `init` |
|  [02]   | `internal`          | Module                                      | Highest synthesized memberwise `init` access                       |
|  [03]   | `package`           | Modules built with one `-package-name`      | Construction outside the module needs a declared `init`            |
|  [04]   | `public`            | Every client                                | Public construction needs a declared `init`                        |
|  [05]   | `@usableFromInline` | Client copies of `@inlinable` bodies        | Lets such a body call an internal symbol                           |

- Match import access to the widest signature that names the imported type. Use explicit access for external API imports
- Keep a distinctly labeled initializer in an extension when the struct also needs synthesized memberwise construction
- Files import the module defining a member they use or a module that reexports it
- Clients load modules an import marks `internal` too, unless library evolution is on, so a C wrapper target gives clients its search paths
- Module names stay distinct from every dependency target, dependency product, and SDK framework in one package graph
- `Geometry::Point` reads a type from a module holding a type of its own name, where `Geometry.Point` looks inside that type
- Targets split by dependency: values and transitions import no UI or C module, and each host adapter is a target of its own

### [06.2]-[ISOLATION]

Write `@MainActor` when a type needs main actor isolation and no default, superclass or protocol supplies it.

```swift
import Foundation
import Observation
import SwiftUI

struct Item: Identifiable, Sendable { let id: UUID }

@MainActor @Observable final class InspectorModel { var selection: Set<Item.ID> = [] }

struct Inspector: View {
    let model: InspectorModel
    var body: some View { Text(model.selection.count, format: .number) }
}
```

- Listing a `@MainActor` protocol on a type can isolate it. Adding the conformance in an extension leaves the type's isolation unchanged
- `NSApplicationDelegate` isolates individual methods. Conformance alone leaves the class's isolation unchanged
- `nonisolated` on a type keeps it off the main actor under a `MainActor` target default, where a split target stood
- `swift format` prints the file default `default nonisolated` as `defaultnonisolated`, which fails to compile, so attributes sit on declarations
- `default` opening a statement parses as a file default, so an expression statement naming a parameter `default` takes backticks

### [06.3]-[ENTRY_POINTS]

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
- Overloads differing only in `async` resolve to the `async` one inside every `async` function, so a synchronous call there needs `await`
- Put mode-specific inputs in the corresponding enum case and independent options in shared fields
- Concrete defaults infer types that appear in one parameter and share constraints only with types inferred from the same default
- Use a constrained initializer to select a default specialization when other arguments also infer its types
- Group options that share units, invariants, or reuse. Supply defaults where the operation owns the policy
- Derive values from the input that owns them. Parameters express caller choices, and `@Entry` supplies shared SwiftUI environment policy
- Resources closing through an `await` open around a body (`withSession(to:) { session in ... }`), as `deinit` cannot suspend
- Resources closing through a plain call are `~Copyable` values closing in `deinit`
- Long-running work is `func run() async throws(E)` in a task its caller owns, where a `start()` and `stop()` pair hides one
- Failures ending one item of a running call reach its caller as `Result` elements or a required closure, and `throws(E)` ends the whole call
- `subscript(dynamicMember name: String, line: Int = #line)` takes defaulted or variadic parameters after the member, where a wrapper type stood

### [06.4]-[RESULT_BUILDERS]

Builders fit nested declarations with conditions inside, and one generic over its element serves every type:

```swift
@resultBuilder public enum ListBuilder<Element>: Sendable {
    public static func buildExpression(_ element: Element) -> [Element] { [element] }
    public static func buildExpression(_ elements: [Element]) -> [Element] { elements }
    public static func buildBlock(_ groups: [Element]...) -> [Element] { groups.flatMap(\.self) }
    public static func buildOptional(_ elements: [Element]?) -> [Element] { elements ?? [] }
    public static func buildEither(first: [Element]) -> [Element] { first }
    public static func buildEither(second: [Element]) -> [Element] { second }
    public static func buildArray(_ groups: [[Element]]) -> [Element] { groups.flatMap(\.self) }
}

extension Array { public init(@ListBuilder<Element> _ build: () -> Self) { self = build() } }
```

- `buildExpression` gives implicit members an element type. A variadic `buildBlock` handles empty blocks and joins groups once
- SwiftUI's `ContentBuilder` infers content without a view constraint on each expression. Put the required conformance on the API's result

### [06.5]-[PUBLIC_COMMITMENTS]

Clients compile against every public detail, so each choice fixes what a later release can change:
- Use `@nonexhaustive` when a source API can gain cases. Switch exhaustively inside its package and use `@unknown default` from other packages
- Under library evolution, adding cases is ABI-compatible for nonfrozen enums
- Protocol requirements bind every conformer, so a new one needs an extension default, and a protocol no client conforms to stays `package`
- `throws(E)` commits to the failure type. Make the type's case contract match what clients can recover from
- `some P<Item>` results hide a lazy chain or wrapper type, where a concrete return type commits to each layer
- New defaulted parameters keep calls compiling and break function references to that name
- `@inlinable` bodies compile into clients, so a fixed defect stays in each client until its rebuild
- Keep a conformance in the package that owns the type or protocol. Clang imports lack Swift package identity, so `@retroactive` can be required on C records you own. Wrap a foreign type when neither side belongs to you

## [07]-[PERFORMANCE]

### [07.1]-[DISPATCH]

Specialization needs concrete types and a visible implementation. Once the optimizer loses either, a call can retain witnesses, closure dispatch, or stored key-path projection.

- Keep generic constraints where the caller knows the concrete type. Store an existential when heterogeneous storage is part of the API
- Cross-module optimization can expose bodies within a source build. `@inlinable` publishes a body even across a resilience boundary
- Use `@export(implementation)` when clients emit the body and `@export(interface)` when clients call a symbol without seeing its body
- `@specialized(where S == [Int])` supplies a prebuilt specialization for a common concrete type without publishing the body
- Use case patterns in hot enum traversal and case paths for reusable composition and selection

### [07.2]-[COPIES_AND_ALLOCATION]

Storage stays unique while one reference holds a buffer, and a pattern binding is a second reference, so an enum's storage moves out through `consume` into its next case:

```swift
enum Buffer: Sendable {
    case empty, filling([UInt8]), full([UInt8])

    consuming func sealed() -> Self {
        switch consume self {
        case .empty: .full([])
        case .filling(let bytes), .full(let bytes): .full(bytes)
        }
    }
}
```

| [INDEX] | [COPIES_STORAGE]                                               | [KEEPS_STORAGE]                                         |
| :-----: | :------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `switch self { case .filling(let bytes): ... }`                | `switch consume self`, each arm returning the next case |
|  [02]   | `reduce(into: [:]) { $0[$1.key] = ($0[$1.key] ?? []) + [$1] }` | `Dictionary(grouping: items, by: \.key)`                |
|  [03]   | `reserveCapacity` ahead of each small append                   | `map` over the source, which allocates its count once   |
|  [04]   | `flatMap { [$0.low, $0.high] }`                                | `[T](capacity: 2 * items.count) { output in ... }`      |

- `isTriviallyIdentical(to:)` compares the storage of `Array`, `Dictionary`, `Set`, and `String` in O(1), and `false` leaves equality open
- Caches keep the source value and compare by it, as a token changes at each construction and equal hashes prove no equal values
- Cache keys hold no SwiftUI `Font` or `Font.Context`, as equal ones can hash apart in a running app and `Dictionary` ends the process. Resolving a font and reading its metrics takes 1.1 µs
- `String` stores up to 15 UTF-8 bytes inline, and one more byte allocates

### [07.3]-[TYPE_CHECKING]

Overload sets multiply along a chain, so one expression can cost more to compile than its file:
- `String.init` and other names with many overloads multiply a chain's cost, and a closure (`{ String($0.id) }`) cuts it
- Overloaded operator references (`reduce(0, +)`) can expand the search, and a closure (`{ total, value in total + value }`) narrows it
- Bind a typed intermediate in overloaded collection chains or view builders, or give the closure an explicit parameter or result type
- `lazy` ahead of a chain adds an overload per step, and importing `Foundation` or `SwiftUI` adds operators to every search

## [08]-[AVAILABILITY]

Choose APIs from the active SDK interface and the executable's deployment target. A compiler feature, a client-emitted implementation, and a symbol supplied by the runtime have separate availability.

- `@available` states the required runtime. `@backDeploy` or a client-emitted body can supply members before a runtime symbol exists
- Read availability on conformances and overloads as well as their types. `anyAppleOS 9999` is a placeholder for a future runtime
- Keep types and operations on the supported runtime path until a usable runtime supplies the required member

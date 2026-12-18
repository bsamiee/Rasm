# [SWIFT]

Functional, expression-oriented Swift with strict memory safety, Algorithms, AsyncAlgorithms, CasePaths, Collections, IdentifiedCollections, and Tagged.

## [01]-[SHAPES]

Struct fields multiply states and enum cases add them, so one owner holds shared fields once beside an enum of what differs:

```swift
struct Order: Identifiable, Sendable {
    let id: Tagged<Self, UUID>
    let lines: IdentifiedArrayOf<Line>
    let phase: Phase
    var total: Decimal { lines.reduce(.zero) { total, line in total + line.amount } }
}
@CasePathable @dynamicMemberLookup
enum Phase: Equatable, Sendable {
    case draft, placed(at: Date), shipped(at: Date, carrier: Carrier), cancelled(Refusal)
}
```

- Declared types enforce an `init` invariant, name cases consumers match, own operations, or hold a group signatures repeat, other groups are tuples
- One type replaces N differing in tag, stage, or arity (a generic or pack), in size (`Vector<let n: Int>` over `[n of Double]`), or in kind (an enum)
- Synthesize `Codable` where storage matches the wire shape. Decode through the validating initializer when construction enforces an invariant
- `RawRepresentable` structs refuse a bad value in `init?(rawValue:)`, which decoding calls for `String`, `Bool`, integer, `Float`, or `Double` alone
- `place() -> Cart<Placed> where Stage == Draft` consumes a `Cart<Stage>: ~Copyable` draft
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from its raw value and never unifies with another owner's ID
- `IdentifiedArrayOf<Line>` holds order and lookup in one value: `lines[id: id]` reads and `ids` is an `OrderedSet`
- Both attributes make `phase.placed` a `Date?`, `.is(\.draft)` tests, and `case \.draft:` matches
- `Line` holds `id` and `amount`, `Event` is `place(Date)`, `ship(Carrier, at: Date)`, or `cancel(Refusal)`, and `Refused` holds `phase` and `event`

## [02]-[FUNCTIONS]

Methods take their subject first, key paths and case constructors serve as functions, and a predicate is a value with an algebra:

```swift
struct Rule<Subject>: Sendable {
    let test: @Sendable (Subject) -> Bool
    static func && (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) && rhs.test($0) } }
    static func || (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) || rhs.test($0) } }
    static prefix func ! (rule: Self) -> Self { Self { !rule.test($0) } }
    static func ~= (rule: Self, subject: Subject) -> Bool { rule.test(subject) }
    func pullback<Root>(_ project: @escaping @Sendable (Root) -> Subject) -> Rule<Root> { Rule<Root> { test(project($0)) } }
}
```

- `rules.reduce(Rule { _ in true }, &&)` folds rules, `large.pullback(\.total)` lifts one to `Order`, and `~=` matches `case express && !flagged:`
- Overloads collapse: arity into a pack (`where repeat each Value: P`), input into `some Sequence<Item>`, result into `as type: T.Type`
- Parameters every caller fills from one value take that value whole, and an `inout` out-parameter becomes a returned tuple
- `borrowing` reads a noncopyable argument, `consuming` ends it, `sending` moves a value across isolation, and `borrow { }` lends noncopyable storage
- One-use bodies stay at the call unless the operation belongs to the type or expresses a recursive or generic relation
- Declarations stay `internal`, `package` crosses modules, `public` states the library contract, and memberwise `init` is at most `internal`

## [03]-[BRANCHING]

Branches are expressions: `switch` matches the values that decide a branch, and `map` and `flatMap` compose synchronous optional work:

| [INDEX] | [STATEMENT]                                 | [EXPRESSION]                                                                     |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------------------- |
|  [01]   | `if let x { f(x) } else { b }`              | `x.map(f) ?? b`, or an optional `switch` when an arm suspends or throws          |
|  [02]   | `var v = a; if c { v = b }`, `switch c { }` | `let v = c ? b : a` for values, or a `switch` over a domain enum                 |
|  [03]   | `if n < 0 { } else if n < 10 { }`           | `switch n { case ..<0: .low; case 0..<10: .normal; default: .high }`             |
|  [04]   | `if case .x(let p) = v { p } else { nil }`  | `v.x` or `v[case: \.x]` on a case-pathable enum, `v.is(\.x)` for a `Bool`        |
|  [05]   | `do { return try f() } catch { return b }`  | `switch Result(catching: f)` to answer by reason, with `await` for an async call |

```swift
extension Phase {
    func next(on event: Event) throws(Refused) -> Self {
        switch (self, event) {
        case (.draft, .place(let at)): .placed(at: at)
        case (.placed(let placed), .ship(let carrier, let at)) where at >= placed: .shipped(at: at, carrier: carrier)
        case (.draft, .cancel(let refusal)), (.placed, .cancel(let refusal)): .cancelled(refusal)
        case (.draft, .ship), (.placed, .place), (.placed, .ship), (.shipped, _), (.cancelled, _): throw Refused(phase: self, event: event)
        }
    }
}
```

- List refused cases of closed enums, `default` for an open value domain, and `@unknown default` after known cases of nonfrozen imported enums
- `switch` expressions yield one value or throw per arm. Bind shared work first and keep a costly read in the arm that needs it
- Each `where` guards one pattern, and `case let (cart?, carrier?)` unwraps both optionals together
- Flags select a value or effect description, and owned modes become cases carrying their own data

## [04]-[ITERATION]

Iteration is the member naming its shape, an unfold, or a fold, and each step returns a new value:

| [INDEX] | [SHAPE]       | [MEMBER]                                                                                                                |
| :-----: | :------------ | :---------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state | `reductions(_:)`, `reductions(_:_:)`, `lazy.reductions` ending at `prefix(while:)`                                      |
|  [02]   | Runs, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(by:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`             |
|  [03]   | Split, search | `partitioned(by:)` (false first), `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group    | `keyed(by:)` (last wins, where `Dictionary(uniqueKeysWithValues:)` traps), `grouped(by:)`, `uniqued(on:)`               |
|  [05]   | Join, nest    | `chain(_:_:)`, `joined(by:)`, `compacted()`, `product(_:_:)`, `combinations(ofCount:)`, `indexed()`                     |

```swift
func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(first: (frontier: TreeSet([root]), seen: TreeSet([root]))) { level in
        let next = TreeSet(level.frontier.flatMap(successors)).subtracting(level.seen)
        return next.isEmpty ? nil : (next, level.seen.union(next))
    }.lazy.flatMap(\.frontier)
}
```

- `TreeSet` shares unchanged nodes where `Set` copies its table
- Without guaranteed tail calls, unfolds replace deep recursion and `adjacentPairs().first { prior, next in prior == next }` finds a fixed point
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Folds over `span.indices` borrow each element in place of copying it
- Split an overloaded chain at a typed `let` or narrow a step to a call (`{ String($0) }` over `String.init`)

## [05]-[FAILURE]

Absence is `T?`, an expected failure `throws(E)`, a stored outcome `Result`, a defect a trap, and independent checks accumulate:

```swift
struct Rejected<Reason: Error>: Error {
    let first: Reason, rest: ArraySlice<Reason>
}

func validated<Value, Reason: Error>(_ value: Value, by checks: [(Value) -> Reason?]) throws(Rejected<Reason>) -> Value {
    let reasons = checks.compactMap { $0(value) }
    return switch reasons.first {
    case let first?: throw .init(first: first, rest: reasons.dropFirst())
    case nil: value
    }
}
```

- `do throws(E)` binds `error` as `E` in `catch` with no cast, `catch where` answers one reason, and `throw .init(...)` infers `E`
- Host failures convert once through one generic `catching(as:_:)` per error type, its case holding the source error as its own type, never its text
- Closure literals throw `any Error` unless they state `throws(E) in`, function references keep `E`, and non-throwing closures bind `E` to `Never`
- `map`, `filter`, `count(where:)`, `mapValues`, `merge`, `Optional.map` and `flatMap`, `Result.get()`, `Result(catching:)`, `Mutex.withLock` keep `E`
- Throwing right operands of `??`, `&&`, or `||` widen `E`. Switch on presence to keep a default's typed failure
- `reduce`, `compactMap`, `Sequence.flatMap`, `first(where:)`, and `forEach` widen `E`. Use eager `map` to run every element before consumption
- Async folds widen a throwing stream's `Failure`, and nonthrowing stream transforms preserve it

## [06]-[EFFECTS]

Return decisions as values and execute their effects on the actor or in the task that owns them. Across suspension, retain the initiating identity for publication:

```swift
@MainActor
final class Preview<Input: Sendable, Image: Sendable> {
    private var revision = UUID()
    private(set) var image: Image?

    func display(_ input: Input, render: @Sendable (Input) async throws -> Image) async throws {
        let request = UUID()
        revision = request
        let result = try await render(input)
        try Task.checkCancellation()
        if revision == request { image = result }
    }
}
```

- Use `async let` for a fixed set of children and a task group for dynamic work. Return typed results when collecting each outcome
- Bound dynamic work by the resource bottleneck. Child completion frees capacity for the next item, and cancellation closes admission
- Fold a stream to exhaustion or stop at a terminal element with `first(where:)`, and across isolation await the actor owning the state
- `nonisolated(nonsending)` keeps caller isolation and is the default when `NonisolatedNonsendingByDefault` is enabled
- Use `@concurrent` for transferable work off the actor. Apply the same revision comparison to success and failure when either updates the view
- Release synchronous resources in `deinit`. Use async `defer` with `withTaskCancellationShield` for a cancellation-sensitive release
- `Mutex.withLock` returns the next action for its caller to perform unlocked
- Use `makeStream(of:)` for callbacks and end the subscription on stream termination. Buffer newest for replaceable state and preserve ordered edits
- Use `notifications(named:)` for notifications and `Observations` for changes to actor-owned observable state
- AsyncAlgorithms adds `merge`, `combineLatest`, `debounce(for:)`, `removeDuplicates()`, `chunks(ofCount:or:)`, and `share()`, which replays nothing
- `try await operation?()` runs a selected async operation, and `forEach` runs collection effects with no typed failure to forward

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one derivation, or one generic member the compiler checks:

```swift
enum Channel: UInt8, CaseIterable, Codable, Sendable {
    case email = 0x01, push = 0x02, sms = 0x03
    var traits: (limit: Int, retry: Duration) {
        switch self {
        case .email: (10_000, .seconds(30))
        case .push: (1_000, .seconds(5))
        case .sms: (160, .seconds(60))
        }
    }
}
```

- Raw values hold the column a decoder reads, one `traits` tuple every other, and synthesized `Comparable` ranks cases as declared without a raw value
- `phase.case` reads a hashable `PartialCaseKeyPath` that `grouped(by: \.phase.case)` buckets on, and `Phase.allCasePaths` lists every case
- One result builder on an `Array.init` builds `[Effect] { shown.map(Effect.hide) }`, its `buildPartialBlock` folding any part count
- Members repeated across types become one protocol extension over the shared requirement, or an attached macro where they read declaration syntax

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `guard test else { return a }`, `if test { return a }` chains   | One `switch` with an arm per exit, `flatMap` chain                     |
|  [02]   | Untyped `throws`, `any Error`, `.mapError { }.get()` chains     | `throws(E)`, one generic function converting host calls                |
|  [03]   | `try?` or `catch` answering `nil` or `false` for a typed reason | `catch where` per answered reason, `switch Result(catching: f)`        |
|  [04]   | `Task { }` per event                                            | One scoped consumer task with a buffer policy for the event stream     |
|  [05]   | `addObserver` or `DispatchQueue` callbacks, `sleep` in a loop   | `notifications(named:)`, `Observations`, `actor`, `AsyncTimerSequence` |
|  [06]   | `for`, `while`, `repeat`, `var` filled by a loop                | `map`, `first(where:)`, `group.allSatisfy(\.self)`, `forEach`          |
|  [07]   | `enumerated()` reaching a neighbor, `while` over a cursor       | `adjacentPairs()`, `windows(ofCount:)`, `sequence(first:next:)`        |
|  [08]   | ID wrapper, dictionary keyed by its value's ID, case reader     | `Tagged`, `IdentifiedArray`, `@CasePathable`                           |
|  [09]   | One-use private helper, one-call wrapper over a standard member | Body or member at its caller (`partitioned(by:)`)                      |
|  [10]   | `static` functions over one `inout` value, assign-only `init`   | Methods returning the next value, memberwise `init` when accessible    |
|  [11]   | Fields one event sets together, dictionaries sharing a key      | One optional struct or enum case, one dictionary of structs            |
|  [12]   | Entry copied out of a dictionary, edited, and stored back       | `merging(_:uniquingKeysWith:)`, `Dictionary(grouping:by:)`             |
|  [13]   | One case tested across many members (`kind == .archive`)        | `traits` column or closure field per case                              |
|  [14]   | Protocol per closure, wrapper restating a value's fields        | Struct of closures, `@dynamicMemberLookup` over a key path             |
|  [15]   | Error case holding a `String` message or subject                | Case holding the source error or domain value, text from a `switch`    |
|  [16]   | Unsafe borrow for a Swift consumer                              | Swift 6.5 `Span(ofOne:)`, `RawSpan(bytesOf:)` for `ConvertibleToBytes` |
|  [17]   | `Dictionary(uniqueKeysWithValues: dict.map { ... })`            | `mapKeyedValues`                                                       |
|  [18]   | One attribute repeated on each declaration of a file            | `default @MainActor`, `default @available(...)` at file scope          |

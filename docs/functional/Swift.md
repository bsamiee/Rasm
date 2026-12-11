# [SWIFT]

Swift 6.4 with all upcoming features, strict memory safety, Algorithms, AsyncAlgorithms, CasePaths, Collections, IdentifiedCollections, and Tagged.

## [01]-[SHAPES]

Struct fields multiply states and enum cases add them, so one owner holds shared fields once beside an enum of what differs:

```swift
struct Order: Identifiable, Sendable {
    let id: Tagged<Self, UUID>
    var lines: IdentifiedArrayOf<Line>
    var phase: Phase
    var total: Decimal { lines.reduce(.zero) { $0 + $1.amount } }
}
@CasePathable @dynamicMemberLookup
enum Phase: Equatable, Sendable {
    case draft, placed(at: Date), shipped(at: Date, carrier: Carrier), cancelled(Refusal)
}
```

- Declared types enforce an `init` invariant, name cases consumers match, own operations, or hold a group signatures repeat, other groups are tuples
- One type replaces N differing in tag, stage, or arity (a generic or pack), in size (`Vector<let n: Int>` over `[n of Double]`), or in kind (an enum)
- Synthesized `Codable` replaces DTO mirrors of one wire shape, an enum writing a key per case over a key per label, and other shapes keep a coder
- `RawRepresentable` structs refuse a bad value in `init?(rawValue:)`, which decoding calls for `String`, `Bool`, integer, `Float`, or `Double` alone
- `place() -> Cart<Placed> where Stage == Draft` consumes a `Cart<Stage>: ~Copyable` draft, `with(_: (inout Self) throws(E) -> Void)` patches one
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from its raw value and never unifies with another owner's ID
- `IdentifiedArrayOf<Line>` holds order and lookup in one value: `lines[id: id]` reads, assigning `nil` removes, and `ids` is an `OrderedSet`
- Both attributes make `phase.placed` a `Date?`, `.is(\.draft)` tests, `case \.draft:` matches, and `.modify(\.placed) { ... }` edits a case it holds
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
- Parameters every caller fills from one value take that value whole, a mode `Bool` becomes a two-case enum, an `inout` out-parameter a returned tuple
- `borrowing` reads a noncopyable argument, `consuming` ends it, `sending` moves a value across isolation, and `borrow { }` lends noncopyable storage
- Bodies one caller reads stay at that call, and a separate member holds a recursion, a generic relation, or a body callers share
- Declarations stay `internal`, where the memberwise `init` is synthesized, `package` crosses modules, and `public` states a library's contract alone

## [03]-[BRANCHING]

Statements choosing a value rebuild as expressions, and a decision reading more than one value is one `switch` over a tuple:

| [INDEX] | [STATEMENT]                                 | [EXPRESSION]                                                                    |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------------------ |
|  [01]   | `if let x { f(x) } else { fallback }`       | `x.map(f) ?? fallback`, `if let x { f(x) } else { throw .missing }` keeping `E` |
|  [02]   | `var v = a; if c { v = b }`, `switch c { }` | `let v = c ? b : a`, or a `switch` over the enum the `Bool` names               |
|  [03]   | `if n < 0 { } else if n < 10 { }`           | `switch n { case ..<0: ...; case 0..<10: ... }`                                 |
|  [04]   | `if case .x(let p) = v { p } else { nil }`  | `v.x`, `v[case: \.x]` on `Result` and `Optional`, `v.is(\.x)` for a `Bool`      |
|  [05]   | `do { return try f() } catch { return b }`  | `switch Result(catching: f)`, or `await Result(catching: f)`, an arm per reason |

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

- Refused pairs stand as arms in place of `default`, so a new case fails to compile until an arm decides it, and `where` holds a test one arm reads
- Expression `if` and `switch` stand in a `return`, assignment, or closure body, one expression or `throw` per arm, a `let` ahead binding shared work
- Arms running steps keep a statement `switch` returning from each, and a tuple subject evaluates every element, so one arm's costly read stays in it
- `guard` binding a value later steps read or throwing ahead of them stays, as does an `if` or `guard` gating an effect with no value to choose

## [04]-[ITERATION]

Loops become the member naming their shape, an unfold, or a fold, and each step returns a new value:

| [INDEX] | [LOOP]        | [MEMBER]                                                                                                                |
| :-----: | :------------ | :---------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state | `reductions(_:)`, `reductions(_:_:)`, `reductions(into:_:)`, `lazy.reductions` ending at `prefix(while:)`               |
|  [02]   | Runs, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`                             |
|  [03]   | Split, search | `partitioned(by:)` (false first), `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group    | `keyed(by:)` (last wins, where `Dictionary(uniqueKeysWithValues:)` traps), `grouped(by:)`, `uniqued(on:)`               |
|  [05]   | Join, nest    | `chain(_:_:)`, `joined(by:)`, `compacted()`, `product(_:_:)`, `combinations(ofCount:)`, `indexed()`                     |
|  [06]   | Edit in place | `removeAll(where:)`, `moveSubranges(_:to:)` over `indices(where:)`, `OrderedSet.move(indices:to:)`                      |

```swift
func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(first: (frontier: TreeSet([root]), seen: TreeSet([root]))) { level in
        let next = TreeSet(level.frontier.flatMap(successors)).subtracting(level.seen)
        return next.isEmpty ? nil : (next, level.seen.union(next))
    }.lazy.flatMap(\.frontier)
}
```

- `TreeSet` shares unchanged nodes where `Set` copies its table, and `reduce(into:_:)` and `sequence(state:next:)` write uniquely held state in place
- Without guaranteed tail calls, unfolds replace deep recursion, a `Deque` queues work, and `adjacentPairs().first { $0 == $1 }` finds a fixed point
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Kernels read `span` in `for x in span`, which borrows each element, and write `OutputSpan` through `Array(capacity:initializingWith:)`
- Chains past the type-check limit split at a `let` or fuse (`reduce(0) { $0 + $1.value }`), and `{ String($0) }` checks faster than `String.init`

## [05]-[FAILURE]

Absence is `T?`, an expected failure `throws(E)`, a stored outcome `Result`, a defect a trap, and independent checks accumulate:

```swift
struct Rejected<Failure: Error>: Error {
    let first: Failure, rest: ArraySlice<Failure>
    static func combine<each Value>(_ results: repeat Result<each Value, Self>) -> Result<(repeat each Value), Self> {
        var all: [Failure] = []
        for case .failure(let rejected) in repeat each results { all += [rejected.first] + rejected.rest }
        return all.first.map { .failure(Self(first: $0, rest: all.dropFirst())) } ?? Result { () throws(Self) in (repeat try (each results).get()) }
    }
}
```

- Pack expansions stand only in argument lists, tuple elements, and `for`-`in` subjects, so reading a pack into one array is a `for` statement
- `do throws(E)` binds `error` as `E` in `catch` with no cast, `catch where` answers one reason, and `throw .init(...)` infers `E`
- Host failures convert once: `catch` throws the domain case holding `error`, and one generic function over `() throws -> T` serves every such call
- Closure literals throw `any Error` unless they state `throws(E) in`, function references keep `E`, and non-throwing closures bind `E` to `Never`
- `map`, `filter`, `count(where:)`, `mapValues`, `merge`, `Optional.map` and `flatMap`, `Result.get()`, `Result(catching:)`, `Mutex.withLock` keep `E`
- `??`, `reduce`, `compactMap`, `Sequence.flatMap`, `first(where:)`, and `forEach` widen it, so `map` throws ahead of a fold and a `for` runs a search
- `for try await` in place of a fold keeps a stream's `Failure`, a throwing `map` or `filter` widens it, and `mapError(_:)` names `E` again

## [06]-[EFFECTS]

Swift has no effect system, so a pure core returns effects as data and a shell performs them through dependencies passed as values:

```swift
struct Gateway: Sendable { var charge: @Sendable (Order) async throws(Declined) -> Receipt }
func settle(_ orders: [Order], through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        for order in orders { group.addTask { (order.id, await Result { () async throws(Declined) in try await gateway.charge(order) }) } }
        return await Dictionary(uniqueKeysWithValues: group)
    }
}
```

- `async let` runs a fixed set of children, a task group any number by `mutating` `addTask` in a `for`, each a `Result`, as throwing groups widen `E`
- `await events.reduce(into: state) { state, event in await perform(state.apply(event)) }` over a `Sendable` stream is the whole shell
- Nonisolated `async` functions run on the caller's actor, `@concurrent` moves work off it, and `Task.immediate` runs to its first suspension
- `~Copyable` handle owners release in `deinit`, `consuming func close()` ends in `discard self`, `defer` awaits `withTaskCancellationShield` cleanup
- `Mutex.withLock` returns the next action for its caller to perform unlocked, and `exchange(&queue, with: [])` or `take()` reads state and clears it
- `makeStream(of:)` bridges a callback, `notifications(named:)` an observer, and `Observations { model.isReady }.contains(true)` awaits observed state
- AsyncAlgorithms adds `merge`, `combineLatest`, `debounce(for:)`, `removeDuplicates()`, `chunks(ofCount:or:)`, and `share()`, which replays nothing
- Statements stay in delegate and C callbacks, `unsafe` kernels, actor, `@Observable`, and `inout` writes, and `for` or `while let` loops over effects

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
- One result builder on an `Array.init` lets `[Effect] { if shown { .hide(id) } }` replace `append`, its `buildPartialBlock` folding any part count
- Members repeated across types become one protocol extension over the shared requirement, or an attached macro where they read declaration syntax

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `guard test else { return a }`, `if test { return a }` chains   | Ternary, `else if` expression, or one `switch` with an arm per exit    |
|  [02]   | Untyped `throws`, `any Error`, `.mapError { }.get()` chains     | `throws(E)`, one generic function converting host calls                |
|  [03]   | `try?` or `catch` answering `nil` or `false` for a typed reason | `catch where` per answered reason, `switch Result(catching: f)`        |
|  [04]   | `Task { }` per event, `AsyncStream { continuation in }`         | One consumer task over `makeStream(of:)`, `Task.immediate`             |
|  [05]   | `addObserver` or `DispatchQueue` callbacks, `sleep` in a loop   | `notifications(named:)`, `Observations`, `actor`, `AsyncTimerSequence` |
|  [06]   | `var` filled or `return` inside a `for`, effect in `forEach`    | `map`, `first(where:)`, `group.allSatisfy(\.self)`, `for` statement    |
|  [07]   | `enumerated()` reaching a neighbor, `while` over a cursor       | `adjacentPairs()`, `windows(ofCount:)`, `sequence(state:next:)`        |
|  [08]   | ID wrapper, dictionary keyed by its value's ID, case reader     | `Tagged`, `IdentifiedArray`, `@CasePathable`                           |
|  [09]   | One-use private helper, one-call wrapper over a standard member | Body or member at its caller (`removeAll(where:)`)                     |
|  [10]   | `static` functions over one `inout` value, assign-only `init`   | `mutating` methods on that value, synthesized `init` if `internal`     |
|  [11]   | Fields one event sets together, dictionaries sharing a key      | One optional struct or enum case, one dictionary of structs            |
|  [12]   | Entry copied out of a dictionary, edited, and stored back       | `table[id]?.field = next`, `table[key, default: []].append(item)`      |
|  [13]   | One case tested across many members (`kind == .archive`)        | `traits` column or closure field per case                              |
|  [14]   | Protocol per closure, wrapper restating a value's fields        | Struct of closures, `@dynamicMemberLookup` over a key path             |

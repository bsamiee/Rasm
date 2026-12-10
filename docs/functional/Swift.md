# [SWIFT]

Data shapes, signatures, decisions, traversals, failures, effects, and density of expression-oriented Swift.

## [01]-[SHAPES]

Struct fields multiply states and enum cases add them, so one owner holds shared fields once beside an enum of what differs:

```swift
struct Order: Identifiable, Sendable {
    let id: Tagged<Self, UUID>
    var lines: NonEmpty<[Line]>
    var phase: Phase
    var total: Decimal { lines.lazy.map(\.amount).reduce(.zero, +) }
}
@CasePathable @dynamicMemberLookup
enum Phase: Sendable {
    case draft, placed(at: Date), shipped(at: Date, carrier: Carrier), cancelled(Refusal)
}
```

- Types are declared only to hold an invariant an initializer enforces, name cases a consumer matches, or own operations, and other groups are tuples
- One type replaces N differing only in tag, stage, size, or arity (a generic, value generic, or pack) or in per-kind facts (an enum or table)
- DTO and Raw mirrors go, as synthesized `Codable` encodes the owner, and an enum as one key per case holding one key per label
- `Input` and draft mirrors become a stage: `struct Cart<Stage>: ~Copyable` with `consuming func place() -> Cart<Placed>` under `where Stage == Draft`
- `Patch` and `Options` mirrors become `(inout Self) throws(E) -> Void` edits a `consuming func with(_:)` applies to the value it owns
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from `UUID`, and never unifies with another owner's ID
- `NonEmpty<[Line]>` makes `first`, `last`, and `max(by:)` non-optional, and its decoder refuses an empty array
- `init?(rawValue:)` on a `RawRepresentable` struct is the smart constructor, and its standard `Codable` conformance refuses a rejected decoded value
- `@CasePathable` derives prisms: `phase.placed` reads a `Date?`, `.is(\.draft)` tests, `.modify(\.placed) { ... }` edits, `case \.draft:` matches
- `struct Matrix<let rows: Int, let columns: Int>` over `[rows of [columns of Double]]` types sizes, so `*` rejects mismatched operands
- `Line` holds `amount: Decimal`, `Event` is `place(Date)`, `ship(Carrier)`, or `cancel(Refusal)`, and `Declined: Error` and the rest are `Sendable`

## [02]-[FUNCTIONS]

Methods stay data-first, references and key paths pass as functions, and a predicate is a value with an algebra:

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

- `reduce(Rule { _ in true }, &&)` and `reduce(Rule { _ in false }, ||)` fold rules under each monoid of one type, which one conformance cannot state
- `large.pullback(\.total)` moves a `Rule<Decimal>` onto `Order`, as a predicate maps contravariantly through a key path literal
- `~=` makes a rule a pattern, so `case express && !flagged:` matches inside a `switch` beside enum patterns
- Overloads collapse: arity into a pack (`each Value`), input into `some Sequence<Item>`, result into `as type: Output.Type = Output.self`
- Parameters every caller fills from one value take that value whole, a `Bool` becomes a two-case enum, an `inout` out-parameter a returned tuple

## [03]-[BRANCHING]

Decisions reading more than one value are one `switch` expression on a tuple, each arm one transition:

```swift
extension Phase {
    func next(on event: Event) -> Self? {
        switch (self, event) {
            case (.draft, .place(let at)): .placed(at: at)
            case (.placed(let at), .ship(let carrier)): .shipped(at: at, carrier: carrier)
            case (.draft, .cancel(let refusal)), (.placed, .cancel(let refusal)): .cancelled(refusal)
            case (.draft, .ship), (.placed, .place), (.shipped, _), (.cancelled, _): nil
        }
    }
}
```

- Refused pairs stand as arms in place of `default`, so a new case or event fails to compile until one arm decides it
- Values every arm reads join the tuple subject, and a `where` clause holds a test one pattern alone reads
- Expression arms hold one expression or a `throw`, so an arm needing statements calls a function returning its value

Boolean forms rebuild as expressions:

| [INDEX] | [FORM]                                  | [EXPRESSION]                                                                |
| :-----: | :-------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `if let x { f(x) } else { fallback }`   | `x.map(f) ?? fallback`                                                      |
|  [02]   | `guard let x else { throw .missing }`   | `let value = switch x { case let value?: value; case nil: throw .missing }` |
|  [03]   | `if n < 0 { } else if n < 10 { }`       | `switch n { case ..<0: ...; case 0..<10: ... }`                             |
|  [04]   | `flag ? a : b`                          | `switch` over the enum the `Bool` stands for                                |
|  [05]   | `if test(x) { work(x) }` with no `else` | `filter`, `first(where:)`, `partitioned(by:)`, effects as data              |

## [04]-[ITERATION]

Loop state selects an unfold, a fold, or one member below, and an index, flag, or accumulator variable is the defect:

```swift
func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(first: (frontier: TreeSet([root]), seen: TreeSet([root]))) { level in
        NonEmpty(rawValue: TreeSet(level.frontier.flatMap(successors)).subtracting(level.seen))
            .map { next in (next.rawValue, level.seen.union(next.rawValue)) }
    }
    .lazy.flatMap(\.frontier)
}
```

| [INDEX] | [LOOP]             | [MEMBER]                                                                                                  |
| :-----: | :----------------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state      | `reductions(into:_:)`, `lazy.reductions` ending at `prefix(while:)`                                       |
|  [02]   | Neighbors, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`               |
|  [03]   | Split, search      | `partitioned(by:)`, `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group         | `keyed(by:resolvingConflictsWith:)`, `grouped(by:)`, `uniqued(on:)`, `OrderedDictionary(grouping:by:)`    |
|  [05]   | Join, flatten      | `chain(_:_:)`, `interspersed(with:)`, `joined(by:)`, `compacted()`                                        |
|  [06]   | Nested loops       | `product(_:_:)`, `combinations(ofCount:)`, `permutations(ofCount:)`                                       |

- Each level is a new value, and `TreeSet` links unchanged nodes into it, so `union` costs the change where `Set` copies its whole table
- `inout` on a value type is an update no other holder observes, so `sequence(state:next:)` and `reduce(into:_:)` write a uniquely held value in place
- Swift guarantees no tail calls, so `sequence(first:next:)` and `sequence(state:next:)` unfold recursion, and a `Heap` worklist walks best-first
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Fixed points read `sequence(first: seed, next: step).adjacentPairs().first { $0 == $1 }?.0`

## [05]-[FAILURE]

Absence is `T?`, an expected failure `throws(E)`, a stored outcome `Result`, a defect a trap, and independent checks accumulate:

```swift
struct AggregateError<Failure: Error>: Error {
    let all: NonEmpty<[Failure]>
    static func combine<each Value>(_ results: repeat Result<each Value, Self>) -> Result<(repeat each Value), Self> {
        var failures: [Failure] = []
        for case .failure(let error) in repeat each results { failures += error.all }
        return NonEmpty(rawValue: failures).map { .failure(Self(all: $0)) } ?? Result { () throws(Self) in (repeat try (each results).get()) }
    }
    static func combine<Value>(_ results: [Result<Value, Self>]) -> Result<[Value], Self> {
        NonEmpty(rawValue: results.compactMap { $0[case: \.failure] }.flatMap(\.all)).map { .failure(Self(all: $0)) }
            ?? .success(results.compactMap { $0[case: \.success] })
    }
}
```

- `NonEmpty<[Failure]>` holds the at-least-one invariant, and `NonEmpty(rawValue:)` answering `nil` for no failures is the one branch
- Pack expansions stand only in argument lists, tuple elements, and `for`-`in` loops, so reading a pack into one array is a `for` statement
- CasePaths makes `Result` case-pathable, so `[case: \.failure]` and `[case: \.success]` read one outcome with no `switch`
- Higher-order members take `(T) throws(E) -> U` and throw `E`, a non-throwing closure binds `E` to `Never`, a throwing one states `throws(E) in`
- `do`, `map`, `count(where:)`, `Optional.flatMap`, and `Mutex.withLock` keep `E`, and `reduce`, `compactMap`, and `flatMap` rethrow `any Error`

## [06]-[EFFECTS]

Swift has no effect system, so a pure core returns effects as data and a shell performs them through dependencies passed as values:

```swift
struct Gateway: Sendable {
    var charge: @Sendable (Order.ID, Decimal) async throws(Declined) -> Receipt
}
func settle(_ orders: [Order], through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        for order in orders {
            group.addTask { (order.id, await Result { () async throws(Declined) in try await gateway.charge(order.id, order.total) }) }
        }
        return await Dictionary(uniqueKeysWithValues: group)
    }
}
```

- Task groups take children only through `mutating` `addTask` members, so one `for` statement adds them, and the group reads as an async sequence
- Throwing groups fix their failure to `any Error`, so children return an async `Result(catching:)` that keeps `E`
- `await events.reduce(into: state) { state, event in await perform(state.apply(event)) }` is the whole shell over a pure `mutating func apply`
- Nonisolated `async` functions run on the caller's actor, `@concurrent` moves work off it, and `Task.immediate` runs until its first suspension
- `~Copyable` owners release in `deinit`, `consuming func close()` ends in `discard self`, and `withTaskCancellationShield` lets cleanup finish
- `AsyncStream.makeStream(of:)` and `Observations` open streams, `merge`, `combineLatest`, `debounce(for:)`, `mapError`, and `share()` compose them

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one derivation, or one generic member the compiler checks:

```swift
enum Channel: UInt8, CaseIterable, Sendable {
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

- Raw values hold the column a decoder reads, so `Channel(rawValue:)` is the reverse lookup, and one `traits` tuple holds every other column
- `phase.case` reads a hashable `PartialCaseKeyPath` that `grouped(by: \.phase.case)` buckets on, and `Phase.allCasePaths` lists every case
- Attached macros derive members from a declaration's syntax (`@CasePathable` writes `AllCasePaths`), and protocol extensions from its conformances
- `buildPartialBlock(first:)` and `buildPartialBlock(accumulated:next:)` fold any count of builder components, in place of a `buildBlock` per arity

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                | [REBUILD]                                                          |
| :-----: | :----------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `Bool`, `Task?`, and optional fields a mode sets       | One case per state, facts as associated values                     |
|  [02]   | `DTO`, `Raw`, `Input`, `Patch`, `Options` mirrors      | Synthesized `Codable`, a stage parameter, an `inout` edit          |
|  [03]   | One wrapper struct per ID, one type per size           | `Tagged<Owner, Raw>`, a `let` generic parameter                    |
|  [04]   | Kind enum mirroring other cases or keying a table      | `value.case`, `allCasePaths`, one `traits` switch                  |
|  [05]   | Protocols whose conformers each hold one closure       | Closure field, or one struct of closures                           |
|  [06]   | Wrapper restating each field of a wrapped value        | `subscript(dynamicMember:)` over a `KeyPath`                       |
|  [07]   | `do`/`catch` to `nil` or `Bool`, `.mapError { }.get()` | One `do` over the host call, `catch where` for one answered reason |

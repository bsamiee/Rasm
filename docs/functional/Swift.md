# [SWIFT]

Data shapes, signatures, decisions, traversals, failures, effects, and density of expression-oriented Swift.

## [01]-[SHAPES]

Struct fields multiply states and enum cases add them, so one owner holds shared fields once beside an enum of what differs:

```swift
struct Order: Identifiable, Sendable {
    let id: Tagged<Self, UUID>
    var lines: [Line]
    var phase: Phase
    var total: Decimal { lines.lazy.map(\.amount).reduce(.zero, +) }
}
@CasePathable @dynamicMemberLookup
enum Phase: Sendable {
    case draft, placed(at: Date), shipped(at: Date, carrier: Carrier), cancelled(Refusal)
}
```

- Types are declared only to hold an invariant, name cases a consumer matches, or own operations, and every other group is a labeled tuple
- One generic type over a tag or stage, one enum with associated values, or one pack-generic member replaces N types differing in tag, phase, or arity
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from `UUID`, and never unifies with another owner's ID
- `init?(rawValue:)` on a `RawRepresentable` struct is the smart constructor, and its standard `Codable` conformance refuses a rejected decoded value
- `@CasePathable` derives prisms: `phase.placed` reads a `Date?`, `.is(\.draft)` tests, `.modify(\.placed) { ... }` edits, `case \.draft:` matches
- Enums with associated values synthesize `Codable` as one key per case holding one key per label, so no discriminator field joins the record
- `struct Cart<Stage>: ~Copyable` with `consuming func place() -> Cart<Placed>` under `where Stage == Draft` types phases one owner drives
- `struct Matrix<let rows: Int, let columns: Int>` over `[rows of [columns of Double]]` types sizes, so `*` rejects mismatched operands
- `Line` holds `amount: Decimal`, and `Carrier`, `Refusal`, `Event`, `Receipt`, and `Declined` stand for any `Sendable` value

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
- Bound methods partially apply the receiver (`rates.map(order.discounted(by:))`), unbound ones curry it, and closures fix any other argument
- Key paths compose by appending (`\Order.phase.placed`), and case constructors pass by name (`refusals.map(Phase.cancelled)`)
- Overloads collapse: arity into a pack (`each Value`), input into `some Sequence<Item>`, result into `as type: Output.Type = Output.self`
- Parameters every caller fills from one value become one record, a `Bool` a two-case enum, an `inout` out-parameter a returned tuple
- Higher-order members take `(T) throws(E) -> U` and throw `E`, so a caller passing a closure that never throws binds `E` to `Never`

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

Boolean forms rebuild as expressions:

| [INDEX] | [FORM]                                | [EXPRESSION]                                                                |
| :-----: | :------------------------------------ | :-------------------------------------------------------------------------- |
|  [01]   | `if let x { f(x) } else { fallback }` | `x.map(f) ?? fallback`                                                      |
|  [02]   | `guard let x else { throw .missing }` | `let value = switch x { case let value?: value; case nil: throw .missing }` |
|  [03]   | `if case .placed = phase`             | `phase.is(\.placed)`, `phase.placed.map(f)`                                 |
|  [04]   | `if n < 0 { } else if n < 10 { }`     | `switch n { case ..<0: ...; case 0..<10: ... }`                             |
|  [05]   | `flag ? a : b`                        | `switch` over the enum the `Bool` stands for                                |
|  [06]   | `if rule.test(item)` inside a loop    | `filter`, `first(where:)`, `partitioned(by:)`, `case rule:`                 |

## [04]-[ITERATION]

Loop state selects an unfold, a fold, or one member below, and an index, flag, or accumulator variable is the defect:

```swift
func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(state: (pending: Deque([root]), seen: Set([root]))) { state in
        state.pending.popFirst().map { node in
            state.pending.append(contentsOf: successors(node).filter { state.seen.insert($0).inserted })
            return node
        }
    }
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
|  [07]   | Positions by test  | `indices(where:)` into `removeSubranges(_:)` or `moveSubranges(_:to:)`                                    |

- `inout` on a value type is an update no other holder observes, so `sequence(state:next:)` and `reduce(into:_:)` write a uniquely held value in place
- `sequence(state:next:)` unfolds and trampolines, as Swift has no tail calls, and `Heap.popMin()` in place of `popFirst()` walks best-first
- `lazy` fuses `map`, `filter`, and `prefix(while:)` into one pass that stops at the first element the consumer refuses
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Fixed points read `sequence(first: seed, next: step).adjacentPairs().first { $0 == $1 }?.0`

## [05]-[FAILURE]

Absence is `T?`, an expected failure `throws(E)`, a stored outcome `Result`, a defect a trap, and independent checks accumulate:

```swift
struct AggregateError<Failure: Error>: Error {
    let all: NonEmpty<[Failure]>
    static func traverse<Item, Value>(_ items: some Sequence<Item>, _ check: (Item) -> Result<Value, Self>) -> Result<[Value], Self> {
        let results = items.map(check)
        return NonEmpty(rawValue: results.flatMap { $0[case: \.failure]?.all.rawValue ?? [] }).map { .failure(Self(all: $0)) }
            ?? .success(results.compactMap { $0[case: \.success] })
    }
}
```

- `NonEmpty<[Failure]>` holds the at-least-one invariant, and `NonEmpty(rawValue:)` answering `nil` for no failures is the one branch
- CasePaths makes `Result` case-pathable, so `[case: \.failure]` and `[case: \.success]` read one outcome with no `switch`
- `do` infers `E` from throw sites, closures state `throws(E) in`, and `map`, `filter`, `count(where:)`, `Optional.flatMap`, `Mutex.withLock` keep it
- `reduce`, `compactMap`, `flatMap`, `first(where:)`, `allSatisfy`, and `sorted(by:)` rethrow `any Error`, so typed steps run inside `map`

## [06]-[EFFECTS]

Swift has no effect system, so a pure core returns effects as data and a shell performs them through dependencies passed as values:

```swift
struct Gateway: Sendable {
    var charge: @Sendable (Order.ID, Decimal) async throws(Declined) -> Receipt
}
func settle(_ orders: [Order], through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        orders.forEach { order in
            group.addTask { (order.id, await Result { () async throws(Declined) in try await gateway.charge(order.id, order.total) }) }
        }
        return await Dictionary(uniqueKeysWithValues: Array(group))
    }
}
```

- `await events.reduce(into: state) { state, event in await perform(state.apply(event)) }` is the whole shell over a pure `mutating func apply`
- `@DependencyClient` writes unimplemented endpoints for a closure struct, and `withDependencies` scopes a replacement per task tree
- Throwing groups fix their failure to `any Error`, so children return an async `Result(catching:)` keeping `E`, and `Array(group)` collects them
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
func gather<Root, each Value>(_ roots: [Root], _ paths: repeat KeyPath<Root, [each Value]>) -> (repeat [each Value]) {
    (repeat roots.flatMap { $0[keyPath: each paths] })
}
```

- Raw values hold the column a decoder reads, so `Channel(rawValue:)` is the reverse lookup, and one `traits` tuple holds every other column
- `phase.case` reads a hashable `PartialCaseKeyPath` that `grouped(by: \.phase.case)` buckets on, and `Phase.allCasePaths` lists every case
- `buildPartialBlock(first:)` and `buildPartialBlock(accumulated:next:)` fold any count of builder components, in place of a `buildBlock` per arity

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                | [REBUILD]                                                          |
| :-----: | :----------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `Bool`, `Task?`, and optional fields a mode sets       | One case per state, facts as associated values                     |
|  [02]   | One struct per state repeating shared fields           | One struct of shared fields beside an enum of what differs         |
|  [03]   | Protocols whose conformers each hold one closure       | Closure field, or one struct of closures                           |
|  [04]   | Kind enum mirroring another enum's cases               | `value.case`, `allCasePaths`                                       |
|  [05]   | Wrapper restating each field of a wrapped value        | `subscript(dynamicMember:)` over a `KeyPath`                       |
|  [06]   | Lines differing only by a key path                     | `gather(roots, \.a, \.b)` over a pack                              |
|  [07]   | `do`/`catch` to `nil` or `Bool`, `.mapError { }.get()` | One `do` over the host call, `catch where` for one answered reason |

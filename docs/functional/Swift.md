# [SWIFT]

Data shapes, signatures, decisions, traversals, failures, effects, and density of expression-oriented Swift.

## [01]-[SHAPES]

Fields multiply and cases add, so one owner holds shared fields once beside an enum of what differs, and types state each rule:

```swift
struct Order: Identifiable, Sendable {
    let id: Tagged<Self, UUID>
    var lines: [Line]
    var phase: Phase
    var total: Decimal { lines.fold(.sum(), \.amount) }
    @CasePathable @dynamicMemberLookup
    enum Phase: Sendable {
        case draft, placed(at: Date), shipped(at: Date, carrier: Carrier), cancelled(Refusal)
    }
}
struct Cart<Stage>: ~Copyable { let lines: [Line] }
extension Cart where Stage == Draft { consuming func place() -> Cart<Placed> { Cart<Placed>(lines: lines) } }
```

- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from `UUID`, and never unifies with another owner's ID
- `init?(rawValue:)` on a `RawRepresentable` struct is the smart constructor, and its standard `Codable` conformance refuses a rejected wire value
- `@CasePathable` derives prisms: `phase.placed` reads a `Date?`, `.is(\.draft)` tests, `.modify(\.placed) { ... }` edits, `case \.draft:` matches
- `~Copyable` typestate types phases one owner drives (`place()` consumes the draft), and value generics type sizes (`Matrix<r, k> * Matrix<k, c>`)
- `consuming func with<E>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self` in one protocol extension updates any conforming value

## [02]-[FUNCTIONS]

Methods stay data-first, references and key paths pass as functions, and witness values hold more than one typeclass instance per type:

```swift
precedencegroup Composition {
    associativity: left
}
infix operator >>> : Composition
func >>> <A, B, C, E>(f: @escaping (A) throws(E) -> B, g: @escaping (B) throws(E) -> C) -> (A) throws(E) -> C { { a throws(E) in try g(f(a)) } }
struct Monoid<Value> {
    let empty: Value
    let combine: (Value, Value) -> Value
    static func sum() -> Self where Value: AdditiveArithmetic { Self(empty: .zero, combine: +) }
    static func all<Subject>() -> Self where Value == Rule<Subject> { Self(empty: Rule { _ in true }, combine: &&) }
    static func any<Subject>() -> Self where Value == Rule<Subject> { Self(empty: Rule { _ in false }, combine: ||) }
}
extension Sequence { func fold<Value>(_ monoid: Monoid<Value>, _ project: (Element) -> Value) -> Value { reduce(monoid.empty) { monoid.combine($0, project($1)) } } }
```

- Bound methods partially apply the receiver (`rates.map(order.discounted(by:))`), unbound ones curry it, and closures fix any other argument
- `>>>` composes key paths, case constructors, initializers, and typed steps point-free (`\.total >>> validate`), keeping `E`
- Overloads collapse: arity into a pack (`each Value`), input into `some Sequence<Item>`, result into `as type: Output.Type = Output.self`
- Parameters every caller fills from one value become one record, a `Bool` a two-case enum, an `inout` out-parameter a returned tuple
- Higher-order members take `(T) throws(E) -> U` and throw `E`, so a caller passing a closure that never throws binds `E` to `Never`

## [03]-[BRANCHING]

Decisions reading more than one value are one `switch` on a tuple with expression arms, and predicates are values with an algebra:

```swift
extension Order.Phase {
    func next(on event: Event) -> Self? {
        switch (self, event) {
            case (.draft, .place(let at)): .placed(at: at)
            case (.placed(let at), .ship(let carrier)): .shipped(at: at, carrier: carrier)
            case (.draft, .cancel(let refusal)), (.placed, .cancel(let refusal)): .cancelled(refusal)
            case (.draft, .ship), (.placed, .place), (.shipped, _), (.cancelled, _): nil
        }
    }
}
struct Rule<Subject>: Sendable {
    let test: @Sendable (Subject) -> Bool
    static func && (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) && rhs.test($0) } }
    static func || (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) || rhs.test($0) } }
    static func ~= (rule: Self, subject: Subject) -> Bool { rule.test(subject) }
    func pullback<Root>(_ project: @escaping @Sendable (Root) -> Subject) -> Rule<Root> { Rule<Root> { test(project($0)) } }
}
```

- `filters.fold(.all(), \.rule)` replaces a `matched` flag loop, `large.pullback(\.total)` moves a rule onto `Order`, `case accepts:` matches
- Final forms: `guard let` binding input the body reads, `guard ... else { throw }` as `??` rethrows `any Error`, a two-value ternary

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

| [INDEX] | [LOOP]             | [MEMBER]                                                                                               |
| :-----: | :----------------- | :----------------------------------------------------------------------------------------------------- |
|  [01]   | Running state      | `reductions(into:_:)`, `lazy.reductions` ending at `prefix(while:)`                                    |
|  [02]   | Neighbors, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`            |
|  [03]   | Split, search      | `partitioned(by:)`, `partitioningIndex(where:)`, `firstNonNil(_:)`, `min(count:sortedBy:)`             |
|  [04]   | Key, group         | `keyed(by:resolvingConflictsWith:)`, `grouped(by:)`, `uniqued(on:)`, `OrderedDictionary(grouping:by:)` |
|  [05]   | Nested loops       | `product(_:_:)`, `combinations(ofCount:)`, `permutations(ofCount:)`                                    |
|  [06]   | Positions by test  | `indices(where:)` into `removeSubranges(_:)` or `moveSubranges(_:to:)`                                 |

- `sequence(state:next:)` unfolds and trampolines, as Swift has no tail calls, and `Heap.popMin()` in place of `popFirst()` walks best-first
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Fixed points read `sequence(first: seed, next: step).adjacentPairs().first { $0 == $1 }?.0`

## [05]-[FAILURE]

Absence is `T?`, an expected failure `throws(E)`, a stored outcome `Result`, a defect a trap, and independent checks accumulate:

```swift
struct Refusals<Reason: Sendable>: Error {
    let all: [Reason]
    init?(_ all: [Reason]) { if all.isEmpty { return nil } else { self.all = all } }
}
func combine<each Value, Reason>(_ checks: repeat Result<each Value, Refusals<Reason>>) -> Result<(repeat each Value), Refusals<Reason>> {
    var reasons: [Reason] = []
    for case .failure(let refusals) in repeat each checks { reasons += refusals.all }
    return Refusals(reasons).map(Result.failure) ?? Result { () throws(Refusals<Reason>) in (repeat try (each checks).get()) }
}
extension Sequence {
    func traverse<Value, Reason>(_ check: (Element) -> Result<Value, Refusals<Reason>>) -> Result<[Value], Refusals<Reason>> {
        let results: [Result<Value, Refusals<Reason>>] = map(check)
        return Refusals(results.flatMap { $0[case: \.failure]?.all ?? [] }).map(Result.failure) ?? .success(results.compactMap { $0[case: \.success] })
    }
}
```

- Pack expansions stand only in argument lists, tuples, and `for` loops, so `combine` gathers reasons through `for case ... in repeat each`
- `do` infers `E` from its throw sites, a closure states `throws(E) in`, and `map`, `count(where:)`, `Optional.flatMap`, `Mutex.withLock` keep it
- `reduce`, `compactMap`, `allSatisfy`, and `??` rethrow `any Error`, so typed steps run inside `map` and a fold takes the non-throwing rest

## [06]-[EFFECTS]

Swift has no effect system, so a pure core returns effects as data and a shell performs them through dependencies passed as values:

```swift
struct Gateway: Sendable {
    var charge: @Sendable (Order.ID, Decimal) async throws(Declined) -> Receipt
}
func settle(_ orders: [Order], through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        for order in orders { group.addTask { (order.id, await Result { () async throws(Declined) in try await gateway.charge(order.id, order.total) }) } }
        return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}
```

- `mutating func apply(_ event: Event) -> [Command]` is the pure `(State, Event) -> (State, [Command])`, and one `for await` loop is the shell
- `@DependencyClient` writes unimplemented endpoints for a closure struct, and `withDependencies` scopes a replacement per task tree
- Throwing groups erase `E`, so children return `Result` and the non-throwing group folds them with `reduce(into:)`
- Nonisolated `async` functions run on the caller's actor, `@concurrent` moves work off it, and `Task.immediate` runs until its first suspension
- `~Copyable` owners release in `deinit`, `consuming func close()` ends in `discard self`, and `withTaskCancellationShield` lets cleanup finish
- `AsyncStream.makeStream(of:)` and `Observations` open streams, `merge`, `combineLatest`, `debounce(for:)`, `mapError`, and `share()` compose them

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one derivation, or one generic member the compiler checks:

```swift
enum Channel: CaseIterable, Sendable {
    case email, push, sms
    var traits: (code: UInt8, limit: Int, batched: Bool) {
        switch self {
            case .email: (0x01, 10_000, true)
            case .push: (0x02, 1_000, false)
            case .sms: (0x03, 160, false)
        }
    }
    static let byCode: [UInt8: Self] = Dictionary(uniqueKeysWithValues: allCases.map { ($0.traits.code, $0) })
}
func gather<Root, each Value>(_ roots: [Root], _ paths: repeat KeyPath<Root, [each Value]>) -> (repeat [each Value]) { (repeat roots.flatMap { $0[keyPath: each paths] }) }
```

- Per-case properties merge into one `traits` tuple a new case fills whole, and `uniqueKeysWithValues` traps on a duplicate `keyed(by:)` keeps
- `gather(ancestors, \.properties, \.elements)` returns one typed array per key path, so N lines differing by a key path are one call
- `subscript<Value>(dynamicMember path: KeyPath<Item, Value>) -> Value` forwards every field of a wrapped value through one member
- Attached macros (`@CasePathable`, `@Observable`, `@DependencyClient`) write the members N types repeat, from SwiftSyntax at compile time

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                | [REBUILD]                                                           |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `Bool`, `Task?`, and optional fields a mode sets       | One case per state, facts as associated values                      |
|  [02]   | `isX` and `xValue` accessors through `if case`         | `@CasePathable`, `.is(\.x)`, `[case: \.x]`                          |
|  [03]   | Parallel `switch` properties over one enum             | One `traits` tuple per case                                         |
|  [04]   | `while` with a counter, `break`, or queue index        | `sequence(first:next:).prefix(limit)`, `reachable(from:_:)`         |
|  [05]   | Lines differing only by a key path                     | `gather(roots, \.a, \.b)` over a pack                               |
|  [06]   | `var matched` loop with early `return`                 | `filters.fold(.all(), \.rule)`                                      |
|  [07]   | Parallel `var` arrays filled in one loop               | `partitioned(by:)`, `OrderedDictionary(grouping:by:)`               |
|  [08]   | `do`/`catch` to `nil` or `Bool`, `.mapError { }.get()` | One `do` over the host block, `catch where` for one answered reason |
|  [09]   | `T.self == String.self`, `as? any FloatingPoint`       | Protocol requirement the generic constraint states                  |
|  [10]   | Tables chosen by a `Bool`, `stride(by: 2)` reads       | One table keyed by an enum, `chunks(ofCount: 2)`                    |

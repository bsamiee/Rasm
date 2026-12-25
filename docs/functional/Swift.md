# [SWIFT]

Functional, expression-oriented Swift with strict memory safety, Algorithms, AsyncAlgorithms, CasePaths, Collections, IdentifiedCollections, and Tagged.

## [01]-[SHAPES]

Use fields for independent values and enum cases for alternatives.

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

- Declare types for invariants, cases, and reusable operations. Return local groups as labeled tuples
- Use generics for element types or stages, packs for varying arity, and value generics for dimensions known at compile time
- Synthesize `Codable` where storage matches the wire shape. Decode through the validating initializer when construction enforces an invariant
- `RawRepresentable` structs refuse a bad value in `init?(rawValue:)`, which decoding calls for `String`, `Bool`, integer, `Float`, or `Double` alone
- `place() -> Cart<Placed> where Stage == Draft` consumes a `Cart<Stage>: ~Copyable` draft
- `@MemberwiseInit(.public)` generates the initializer clients call. Write one by hand where construction refuses or normalizes a value
- Limits of an initializer a generated one replaces move to each field's type or reader, as a stored 0 otherwise reaches the arithmetic
- Options are one `Sendable` struct of `var` fields with defaults, which callers copy and change
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from its raw value and never unifies with another owner's ID
- `IdentifiedArrayOf<Line>` preserves order and supports `lines[id: id]`. Its `ids` is an `OrderedSet`
- `@CasePathable` adds `.is(\.draft)` and `case \.draft:` matching. Dynamic member lookup adds `phase.placed` as a `Date?`
- `Line` holds `id` and `amount`, `Event` is `place(Date)`, `ship(Carrier, at: Date)`, or `cancel(Refusal)`, and `Refused` holds `phase` and `event`

## [02]-[FUNCTIONS]

Pass key paths, case constructors, and predicates as functions.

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
- Accept `some Sequence<Item>` for one pass and require `Collection` when the operation reuses indices
- Default expressions infer generics left open by other arguments. Use a constrained overload when another argument can determine the type
- Take a shared input once. Return related results as a tuple and use `inout` for exclusive updates to caller storage
- `borrowing` lends a value, `consuming` takes ownership, and `borrow { }` lends stored data
- Use `Span` for borrowed elements and `RawSpan` for borrowed bytes. Use `~Escapable` for a domain view that holds one or more spans
- Call borrowed methods inside nonescaping closures (`map { operation($0) }`). Bound method values can capture `self` beyond its borrow
- One-use bodies stay at the call unless the operation belongs to the type or expresses a recursive or generic relation

`@_lifetime(copy self)` gives a subview the dependencies of its source view. Use `@_lifetime(borrow owner)` when the result borrows an owning parameter.

```swift
struct TriangleMeshView: ~Escapable {
    let positions: Span<SIMD3<Float>>
    let indices: Span<UInt32>

    @_lifetime(copy self)
    func vertexIndices(for triangle: Int) -> Span<UInt32> {
        let start = 3 * triangle
        return indices.extracting(start..<(start + 3))
    }
}
```

## [03]-[BRANCHING]

Match inputs with `switch` and compose optionals with `map` and `flatMap`.

| [INDEX] | [STATEMENT]                                 | [EXPRESSION]                                                                        |
| :-----: | :------------------------------------------ | :---------------------------------------------------------------------------------- |
|  [01]   | `if let x { f(x) } else { b }`              | `x.map(f) ?? b`, or an optional `switch` for a suspending or typed throwing default |
|  [02]   | `var v = a; if c { v = b }`, `switch c { }` | `let v = c ? b : a` for values, or a `switch` over a domain enum                    |
|  [03]   | `if n < 0 { } else if n < 10 { }`           | `switch n { case ..<0: .low; case 0..<10: .normal; default: .high }`                |
|  [04]   | `if case .x(let p) = v { p } else { nil }`  | `v.x` or `v[case: \.x]` on a case-pathable enum, `v.is(\.x)` for a `Bool`           |
|  [05]   | `do { return try f() } catch { return b }`  | `switch Result(catching: f)` to answer by reason, with `await` for an async call    |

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
- Arms that do nothing mark a value to leave absent, or a case to keep from its reader. Return effects from a transition, `[]` for none
- Bind shared work before a `switch`. Each case yields a value or throws. Keep costly or failing reads in the case that needs them
- Each `where` guards one pattern, and `case let (cart?, carrier?)` unwraps both optionals together
- Keep one SwiftUI view for changes to modifier values. Use a builder `switch` for distinct views and stable IDs for repeated content

## [04]-[ITERATION]

Unfold successive states. Fold to accumulate a value.

| [INDEX] | [SHAPE]       | [MEMBER]                                                                                                                |
| :-----: | :------------ | :---------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state | `reductions(_:)`, `reductions(_:_:)`, `lazy.reductions` ending at `prefix(while:)`                                      |
|  [02]   | Runs, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(by:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`             |
|  [03]   | Split, search | `partitioned(by:)` (false first), `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group    | `keyed(by:)` (last wins), `grouped(by:)` (all), `uniqued(on:)` (first wins)                                             |
|  [05]   | Join, nest    | `chain(_:_:)`, `joined(by:)`, `compacted()`, `product(_:_:)`, `combinations(ofCount:)`, `indexed()`                     |

```swift
func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(first: (frontier: TreeSet([root]), seen: TreeSet([root]))) { level in
        let next = TreeSet(level.frontier.flatMap(successors)).subtracting(level.seen)
        return next.isEmpty ? nil : (next, level.seen.union(next))
    }.lazy.flatMap(\.frontier)
}
```

- Use `TreeSet` when retained versions can share unchanged nodes
- Use `indexed()` for indices and `enumerated()` for offsets. Keep indices with their collection
- `partitioningIndex(where:)` finds the first true element or `endIndex` in a false-then-true partition. Random access makes it logarithmic
- Choose a collision policy for external keys. Unique-key initializers require unique input
- Each retry changes what it asks for (a doubled capacity) or counts toward a limit, as the same input can bring the same answer for good
- Test a value itself before bisecting toward its limit, as bisection stops at the first gap, short of a value that already fits
- Hand elements to a search as its walk meets them, as a walk returning an array ends before the best match can narrow it
- Without guaranteed tail calls, unfolds replace deep recursion and `adjacentPairs().first { prior, next in prior == next }` finds a fixed point
- `indirect enum` folds take one closure per case (`fold<R>(_ value: (Decimal) -> R, _ sum: (R, R) -> R) -> R`), so `fold({ $0 }, +)` evaluates
- Fold over `span.indices` and pass elements to borrowing operations
- Split overloaded chains at typed bindings. Use `{ String($0) }` to narrow `String.init`

## [05]-[FAILURE]

Use `T?` for absence, `throws(E)` for expected failure, and `Result` for a stored outcome. Accumulate independent rejection reasons. Reserve traps for defects.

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

- `do throws(E)` binds `error` as `E`. A `catch where` recovers one reason and forwards unmatched failures
- Classify external errors once. Keep the source error or domain value in the case
- Pass a typed function or spell `throws(E) in`. Unconstrained throwing literals can infer `any Error`
- Generic `throws(E)` transforms like `Sequence.map` preserve `E`. A `rethrows` overload widens a throwing argument's error
- Throwing right operands of `??`, `&&`, or `||` widen `E`. Switch on presence to keep a default's typed failure
- Preserve `E` with eager typed `map` before a total fold or lazy `Result` values to stop at the first match or failure
- Nonthrowing async `map` preserves `Failure`. Terminal operations such as `first(where:)` can widen it

## [06]-[EFFECTS]

Return decisions and effect descriptions as values. Execute them through supplied dependencies.

```swift
struct Gateway: Sendable { let charge: @Sendable (Order) async throws(Declined) -> Receipt }
func chargeAll(_ orders: IdentifiedArrayOf<Order>, through gateway: Gateway) async -> [Order.ID: Result<Receipt, Declined>] {
    await withTaskGroup { group in
        orders.forEach { order in
            group.addTask {
                let outcome = await Result { () async throws(Declined) in try await gateway.charge(order) }
                return (order.id, outcome)
            }
        }
        return await Dictionary(uniqueKeysWithValues: group)
    }
}
```

- Use `async let` for fixed child tasks and task groups for variable counts. Return `Result` from children to preserve typed failures
- Task groups yield completion order. Include an index or ID for ordered or keyed results
- Async iterators return `nil` on subsequent reads after returning `nil` or throwing
- `nonisolated(nonsending)` inherits caller isolation. `NonisolatedNonsendingByDefault` infers it
- Use `@concurrent` to switch off the caller's actor. Reconcile actor state after an `await` before committing
- Transfer disconnected values with `sending`. Return an action from `Mutex.withLock` to perform it unlocked
- Release `~Copyable` handles in `deinit`. A consuming `close()` that already releases the handle uses `discard self`
- Use `withTaskCancellationShield` for awaited cleanup that must finish after cancellation
- `makeStream(of:)` bridges a callback, `notifications(named:)` an observer, and `Observations { model.isReady }.contains(true)` awaits observed state
- AsyncAlgorithms adds `merge`, `combineLatest`, `debounce(for:)`, `removeDuplicates()`, `chunks(ofCount:or:)`, and `share()`, which replays nothing
- `try await operation?()` runs a selected async operation. `forEach` runs synchronous effects without collecting their results

Build GPU passes from typed inputs and caller-owned destinations. Make each sampling domain hold its required inputs and let callers submit the work.

- Pack imported C records at encoding. Derive a variable tail's start from its alignment and advance its elements by stride
- Give deferred work owned bytes or buffers and keep referenced GPU allocations alive and resident through completion
- Preserve the declared slots of absent optional bindings and describe all accesses to indirectly referenced allocations

## [07]-[DENSITY]

Share repeated decisions through one table, derivation, or generic operation.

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

- Use raw values for storage and `traits` for derived behavior. Eligible enums without raw values synthesize declaration-order `Comparable`
- `phase.case` reads a hashable `PartialCaseKeyPath` that `grouped(by: \.phase.case)` buckets on, and `Phase.allCasePaths` lists every case
- Combine successive builder components with `buildPartialBlock`, as in `[Effect] { shown.map(Effect.hide) }`
- Members repeated across types become one protocol extension over the shared requirement, or an attached macro where they read declaration syntax

## [08]-[SMELLS]

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `guard test else { return a }`, `if test { return a }` chains   | One `switch` with an arm per exit, `flatMap` chain                     |
|  [02]   | Untyped domain failures, repeated host error conversion         | `throws(E)` and one conversion at the boundary                         |
|  [03]   | `try?` or `catch` answering `nil` or `false` for a typed reason | `catch where` per answered reason, `switch Result(catching: f)`        |
|  [04]   | `Task { }` per event, `AsyncStream { continuation in }`         | One consumer task over `makeStream(of:)`                               |
|  [05]   | `addObserver` or `DispatchQueue` callbacks, `sleep` in a loop   | `notifications(named:)`, `Observations`, `actor`, `AsyncTimerSequence` |
|  [06]   | `for`, `while`, `repeat`, `var` filled by a loop                | `map`, `first(where:)`, `group.allSatisfy(\.self)`, `forEach`          |
|  [07]   | Index arithmetic to read neighbors, `while` over a cursor       | `adjacentPairs()`, `windows(ofCount:)`, `sequence(first:next:)`        |
|  [08]   | ID wrapper, dictionary keyed by its value's ID, case reader     | `Tagged`, `IdentifiedArray`, `@CasePathable`                           |
|  [09]   | One-use private helper, one-call wrapper over a standard member | Body or member at its caller (`partitioned(by:)`)                      |
|  [10]   | `static` functions over one `inout` value, assign-only `init`   | Methods returning the next value, memberwise `init` when accessible    |
|  [11]   | Fields one event sets together, dictionaries sharing a key      | One optional struct or enum case, one dictionary of structs            |
|  [12]   | Dictionary edited by copying entries or building groups by hand | Subscript with default, `merging(_:uniquingKeysWith:)`, or `grouping`  |
|  [13]   | One case tested across many members (`kind == .archive`)        | `traits` column or closure field per case                              |
|  [14]   | Protocol per closure, wrapper restating a value's fields        | Struct of closures, `@dynamicMemberLookup` over a key path             |
|  [15]   | Error case holding a `String` message or subject                | Case holding the source error or domain value, text from a `switch`    |
|  [16]   | Unsafe borrow for a Swift consumer                              | `Span(ofOne:)`, `RawSpan(bytesOf:)` for `ConvertibleToBytes`           |
|  [17]   | `Dictionary(uniqueKeysWithValues: dict.map { ... })`            | `mapKeyedValues`                                                       |
|  [18]   | `@MainActor` on a `View` or an `NSView` subclass                | Isolation the protocol or superclass gives                             |
|  [19]   | `switch` over an optional or flag with an empty arm             | Field set at construction, effects from a transition, `compactMap`     |
|  [20]   | One value repeated in every case (`now:`)                       | Parameter of the reading function, or a struct beside the enum         |
|  [21]   | Arm listing cases its function refuses                          | Enum per domain nested in the parent, each function taking its own     |
|  [22]   | Initializer assigning each parameter to its field               | `@MemberwiseInit`, field defaults through `@Init(default:)`            |
|  [23]   | Optional task beside an optional continuation or handle         | One owner holding them, absent as a whole                              |
|  [24]   | `(test ? view : nil)?.close()`, `_ = value.map(act)`            | State without the decision, `switch` over an absence a host gives      |
|  [25]   | Failed conversion hidden by `FilePath(url) ?? FilePath(path)`   | `nil` refused at the boundary                                          |
|  [26]   | Predicate recording what it was asked                           | Stated set for the question, callback for the record                   |

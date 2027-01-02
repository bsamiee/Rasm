# [SWIFT]

Functional, expression-oriented Swift with strict memory safety, Algorithms, AsyncAlgorithms, CasePaths, Collections, IdentifiedCollections, and Tagged. Use [Swift](../swift/Swift.md) for language and runtime behavior and [API design](../API.md) for the operations a type offers.

## [01]-[SHAPES]

Use fields for independent values and enum cases for alternatives.

```swift
import CasePaths
import Foundation
import IdentifiedCollections
import Tagged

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
- `consuming func place() -> Cart<Placed> where Stage == Draft` consumes a noncopyable draft and exposes the operations of the placed stage
- `@MemberwiseInit(.public)` generates the initializer clients call. Write one by hand where construction refuses or normalizes a value
- Preserve construction constraints in the field type or its decoder when a macro supplies the initializer
- Options are one `Sendable` struct of `var` fields with defaults, which callers copy and change
- `Tagged<Self, UUID>` takes `Hashable`, `Comparable`, and `Codable` from its raw value. Tags never unify, so tag IDs by owner and texts by meaning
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

- `large.pullback(\.total)` lifts a rule to `Order`. `express && !flagged` constructs both rules and skips the second test when the first fails
- For a sequence of rules, `rules.allSatisfy { $0.test(order) }` stops at the first refusal. `contains(where:)` stops at the first acceptance
- `~=` lets a rule match a subject directly in `case express && !flagged:`
- Accept `some Sequence<Item>` for one pass and require `Collection` when the operation reuses indices
- Default expressions infer generics left open by other arguments. Use a constrained overload when another argument can determine the type
- Take a shared input once. Return related results as a tuple and use `inout` for exclusive updates to caller storage
- `borrowing` lends a value, `consuming` takes ownership, and `borrow { }` lends stored data
- Use `Span` for borrowed elements and `RawSpan` for borrowed bytes. Use `~Escapable` for a domain view that holds one or more spans
- Call borrowed methods inside nonescaping closures (`map { operation($0) }`). Bound method values can capture `self` beyond its borrow
- One-use bodies stay at the call unless the operation belongs to the type or expresses a recursive or generic relation

With the experimental `Lifetimes` feature, `@_lifetime(copy self)` gives a subview the dependencies of its source view. Use `@_lifetime(borrow owner)` when the result borrows an owning parameter.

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

Choose the expression from the information the caller needs. A predicate answers a question. A projection reads a value. Match alternatives once, exhaustively, when they carry different data or permit different work.

| [INDEX] | [RESULT]                        | [EXPRESSION]                                                                                       |
| :-----: | :------------------------------ | :------------------------------------------------------------------------------------------------- |
|  [01]   | Membership or eligibility       | `range.contains(amount)`, `eligible.test(order)`, `phase.is(\.draft)`                              |
|  [02]   | One associated value            | `phase.placed` or `phase[case: \.placed]`                                                          |
|  [03]   | A value from an optional input  | `order?.total` for a member, `order.map(price)` for a transform                                    |
|  [04]   | A shared meaning of absence     | `order.flatMap(findReceipt)` when either missing value means no receipt                            |
|  [05]   | A default only on a miss        | `cached ?? compute()` for a synchronous default, a `nil` arm for `try await load()`                |
|  [06]   | Several outputs chosen together | Match the mode once and return a labeled tuple, or carry the values in the case itself             |
|  [07]   | Independent requested fields    | `fields.filter { requested.contains($0.name) }.map(read)` in field order                           |
|  [08]   | Facts and functions per case    | `step.spec.title`, `step.spec.apply(length)` from one [case record](../swift/Swift.md#02-algebras) |
|  [09]   | Work on an optional value       | `streams.removeValue(forKey: id)?.cancel()`, `try await operation?()`                              |
|  [10]   | Work on matching elements       | `streams.filter(\.isPending).forEach { $0.flush() }`, `streams.first(where: \.isActive)?.cancel()` |

For `index: [Order.ID: Order]?`, `index.map { $0[id] }` yields `nil` for an unavailable index and `.some(nil)` for a missing order. Only the first triggers a fallback with `??`. Use `index?[id]` when both outcomes mean the same thing. [Layered lookup](../swift/Swift.md#01-expressions)

For an order transition, the phase and event jointly determine the next phase and the work it starts. A shipment dated before placement reaches the refusal case.

```swift
extension Phase {
    func next(on event: Event) throws(Refused) -> (phase: Self, effects: [Effect]) {
        switch (self, event) {
        case (.draft, .place(let at)): (.placed(at: at), [.charge])
        case (.placed(let placed), .ship(let carrier, let at)) where at >= placed: (.shipped(at: at, carrier: carrier), [.notify(carrier)])
        case (.draft, .cancel(let refusal)): (.cancelled(refusal), [])
        case (.placed, .cancel(let refusal)): (.cancelled(refusal), [.refund])
        case (.draft, .ship), (.placed, .place), (.placed, .ship), (.shipped, _), (.cancelled, _): throw Refused(phase: self, event: event)
        }
    }
}
```

- `Effect` is `charge`, `refund`, or `notify(Carrier)`. Callers run `effects.forEach(perform)` after every event, as `[]` states no work
- Pass an optional or a flag to the operation that owns the state, which answers for every value of it (`limit = next ?? limit`)
- Resolve a default, limit or missing callback in `init` (`onExpire: @escaping (Order.ID) -> Void = { _ in }`) and use the stored value
- List every case of a closed enum, so a new one fails to compile. Use `default` for open domains, `@unknown default` after nonfrozen imported cases
- Swift evaluates every member of a subject tuple before matching. Bind shared reads once and keep conditional work in the arm that needs it
- Each `where` guards one pattern, and `case let (cart?, carrier?)` unwraps both optionals together
- Bind a `switch` result before passing it to another call. Give it a type when arms need context for `nil` or implicit members
- Give each arm one expression or a throw. Multi-statement results require separate [Swift 6.5 experiments](../swift/Swift.md#14-toolchain_evolution)
- Keep one SwiftUI view for changes to modifier values. Use a builder `switch` for distinct views and stable IDs for repeated content

## [04]-[ITERATION]

Choose how much input the operation needs. `map` keeps one output per input, `compactMap` drops missing outputs and `flatMap` concatenates groups. `first(where:)` stops at a matching input. Swift Algorithms’ [firstNonNil](https://github.com/apple/swift-algorithms/blob/87e50f483c54e6efd60e885f7f5aa946cee68023/Sources/Algorithms/FirstNonNil.swift#L34-L43) stops at the first non-nil output. A `reduce` that keeps returning the same accumulator still consumes the remaining input.

| [INDEX] | [SHAPE]       | [MEMBER]                                                                                                                |
| :-----: | :------------ | :---------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state | `reductions(_:)`, `reductions(_:_:)` (seed first), `lazy.reductions` ending at `prefix(while:)`                         |
|  [02]   | Runs, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(by:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`             |
|  [03]   | Split, search | `partitioned(by:)` (false first), `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group    | `keyed(by:)` (last wins), `grouped(by:)` (all), `uniqued(on:)` (first wins)                                             |
|  [05]   | Join, nest    | `chain(_:_:)`, `joined(by:)`, `compacted()`, `product(_:_:)`, `combinations(ofCount:)`, `indexed()`                     |

```swift
import HashTreeCollections

func reachable<Node: Hashable>(from root: Node, _ successors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    let start = TreeSet([root])
    return sequence(first: (frontier: start, seen: start)) { level in
        let next = TreeSet(level.frontier.lazy.flatMap(successors)).subtracting(level.seen)
        return (next, level.seen.union(next))
    }.lazy.prefix(while: { !$0.frontier.isEmpty }).flatMap { $0.frontier }
}
```

The unfold computes a whole level only when the consumer asks for it. The [lazy prefix](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/PrefixWhile.swift#L73-L109) stops before the first empty frontier. A match at the root calls no successor function. `seen` prevents revisits, including cycles. Nodes within a level have no guaranteed order.

- Use `TreeSet` when retained versions can share unchanged nodes. Use an ordered frontier when ties depend on arrival order
- Use `indexed()` for indices and `enumerated()` for offsets. Keep indices with their collection
- `partitioningIndex(where:)` finds the first true element or `endIndex` in a false-then-true partition. Random access makes it logarithmic
- Choose a collision policy for external keys. Unique-key initializers require unique input
- Bound retries by attempts or a deadline. Reuse the original deadline when all attempts share one budget
- Binary search requires a monotone predicate. Try the requested value first when it may fit beyond an earlier gap
- For a single chain, `sequence(first: root, next: parent).prefix(limit).first(where: matches)` counts the root against the limit
- Without guaranteed tail calls, unfolds replace deep recursion and `adjacentPairs().first { prior, next in prior == next }` finds a fixed point
- Give an `indirect enum` one `fold` taking a closure per case. `fold({ $0 }, +)` evaluates it, and no other member matches `self`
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

- `do throws(E)` binds `error` as `E`. Recover only the cases the operation can answer. Let cancellation and other failures propagate
- Classify external errors and cancellation once, at the boundary reporting them. Keep the source error or domain value in the case
- Pass a typed function to `map` or `filter`, or spell `{ item throws(E) in try read(item) }`. An unconstrained closure can infer `any Error`
- `first(where:)`, `compactMap` and `reduce` use `rethrows` and can widen `E`. Map eagerly before a fold only when every input needs a read
- `??`, `&&` and `||` take synchronous `rethrows` autoclosures. Match the optional to keep an async or typed throwing fallback in the missing case
- A throwing `.lazy` transform can select eager `map`. Search [lazy results](../swift/Swift.md#08-failure_and_isolation) for a first value or failure
- Keep one `Result` per request of a batch and derive the strict read from [the same replies](../swift/Swift.md#04-parameter_packs)
- Nonthrowing async `map` preserves `Failure`. Terminal operations such as `first(where:)` can widen it

## [06]-[EFFECTS]

Return decisions and effect descriptions as values. Execute independent operations through a supplied dependency. The [Concurrency sequence extension](../../libs/swift/system/Concurrency/Sequence.swift) bounds concurrent work and returns results in input order.

```swift
import Concurrency
import IdentifiedCollections

func chargeAll(
    _ orders: IdentifiedArrayOf<Order>,
    using charge: @escaping @Sendable (Order) async throws(Declined) -> Receipt
) async -> [Order.ID: Result<Receipt, Declined>] {
    let outcomes = await orders.concurrentMap { order in
        (order.id, await Result { () async throws(Declined) in try await charge(order) })
    }
    return Dictionary(uniqueKeysWithValues: outcomes)
}
```

`IdentifiedArray` guarantees unique order IDs. A `Result` per order keeps all outcomes, including each `Declined` error. `Receipt` must be `Sendable`. When the transform throws, `concurrentMap` requests cancellation of the remaining tasks at the first observed failure and waits for them to finish.

- Use `async let` for fixed child tasks and task groups for dynamic work. Groups yield completion order, so carry an index or ID to restore identity
- Async iterators return `nil` on subsequent reads after returning `nil` or throwing
- `NonisolatedNonsendingByDefault` keeps async code on its caller's actor, and `@concurrent` leaves it. Reconcile actor state after each `await`
- Transfer disconnected values with `sending`. `state.withLock { $0.observer.take() }?.invalidate()` claims one observer and calls it after unlocking
- Release `~Copyable` handles in `deinit`. A consuming `close()` that already releases the handle uses `discard self`
- Register `defer { await session.finish() }` after acquisition. Keep both outcomes when the operation and its cleanup can fail
- `makeStream(of:)` bridges a callback, `notifications(named:)` an observer, and `Observations { model.isReady }.contains(true)` awaits observed state
- AsyncAlgorithms adds `merge`, `combineLatest`, `debounce(for:)`, `removeDuplicates()`, `chunks(ofCount:or:)`, and `share()`, which replays nothing

Build GPU passes from typed inputs and caller-owned destinations. Make each sampling domain hold its required inputs and let callers submit the work.

- Pack imported C records at encoding. Derive a variable tail's start from its alignment and advance its elements by stride
- Give deferred work owned bytes or buffers and keep referenced GPU allocations alive and resident through completion
- Preserve the declared slots of absent optional bindings and describe all accesses to indirectly referenced allocations

## [07]-[DENSITY]

Compute a classification once per input. Let the operation that combines equal keys express what the caller needs.

```swift
func totalsByPhase(_ orders: some Sequence<Order>) -> [PartialCaseKeyPath<Phase>: Decimal] {
    Dictionary(orders.lazy.map { ($0.phase.case, $0.total) }, uniquingKeysWith: +)
}
```

[CasePaths](https://github.com/pointfreeco/swift-case-paths/blob/62b28ae0c444549f8a9ea398fbe3d809937737e8/Sources/CasePathsCore/CasePathable.swift#L53-L69) exposes `phase.case` independently of the associated values. Two orders shipped on different dates contribute to the same total. The dictionary retains one subtotal per observed phase. Use `orders.grouped(by: \.phase.case)` when callers also need the orders. `Array(Phase.allCasePaths)` includes cases absent from the input.

- Use `mapValues` when only values change, `mapKeyedValues` when the transform also needs the key and `compactMapKeyedValues` to omit entries
- Project related properties with one match. Keep inputs specific to a mode in its case and independent settings in shared fields
- Use raw values for storage. Eligible enums without raw values synthesize declaration-order `Comparable`
- Combine builder components with [`buildPartialBlock`](../swift/Swift.md#05-builders_and_macros) when each stage consumes the previous result
- Members repeated across types become one protocol extension over the shared requirement, or an attached macro where they read declaration syntax

## [08]-[SMELLS]

| [INDEX] | [FOUND]                                                         | [REBUILD]                                                              |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `if`, `guard` or `switch` restating a Boolean predicate         | Return the predicate, `allSatisfy` or `contains(where:)`               |
|  [02]   | Untyped failures, host errors or cancellation caught per call   | `throws(E)` and one conversion at the boundary                         |
|  [03]   | `try?` merging absence, failure and cancellation                | Recover the named reason and propagate the remaining errors            |
|  [04]   | One unstructured task per event                                 | One consumer task over `makeStream(of:)`                               |
|  [05]   | `addObserver` or `DispatchQueue` callbacks, `sleep` in a loop   | `notifications(named:)`, `Observations`, `actor`, `AsyncTimerSequence` |
|  [06]   | Loop, `forEach` or `reduce(into:)` filling an output array      | `map`, `compactMap` or `flatMap` by output count per input             |
|  [07]   | Index arithmetic to read neighbors, `while` over a cursor       | `adjacentPairs()`, `windows(ofCount:)`, `sequence(first:next:)`        |
|  [08]   | ID wrapper, order plus ID lookup, case reader                   | `Tagged`, `IdentifiedArray`, `@CasePathable`                           |
|  [09]   | One-use private helper, one-call wrapper over a standard member | Body or member at its caller (`partitioned(by:)`)                      |
|  [10]   | `static` functions over one `inout` value, assign-only `init`   | Methods returning the next value, `@MemberwiseInit`, `@Init(default:)` |
|  [11]   | Fields or flags one event sets, dictionaries sharing a key      | One enum state or optional struct, one dictionary of structs           |
|  [12]   | Dictionary grouped, merged or remapped entry by entry           | `Dictionary(grouping:by:)`, `merging`, `mapValues`, `mapKeyedValues`   |
|  [13]   | Ternaries, `switch true` or Boolean switches repeating one mode | Match the mode once and return the related values together             |
|  [14]   | Protocol per closure, wrapper restating a value's fields        | Struct of closures, `@dynamicMemberLookup` over a key path             |
|  [15]   | Error case holding a `String` message or subject                | Case holding the source error or domain value, text from a `switch`    |
|  [16]   | Unsafe borrow for a Swift consumer                              | `Span(ofOne:)` for one element, `RawSpan(bytesOf:)` for its bytes      |
|  [17]   | Several members or files matching the cases of one enum         | One case record (`step.spec`) callers read by field                    |
|  [18]   | `@MainActor` on a `View` or an `NSView` subclass                | Isolation the protocol or superclass gives                             |
|  [19]   | `case nil: ()`, `map { run($0) } ?? ()`, `flag ? run() : ()`    | Optional member, `forEach` over a sequence, or returned effects        |
|  [20]   | One value repeated in every case (`now:`)                       | Parameter of the reading function, or a struct beside the enum         |
|  [21]   | Each caller rules out the same impossible inputs                | Narrow the input type or constrain the operation to its valid stage    |
|  [22]   | `if let` chain or builder arms probing one case at a time       | One exhaustive `switch`, or optional rows in a builder block           |
|  [23]   | Optional task beside an optional continuation or handle         | One owner holding them, absent as a whole                              |
|  [24]   | `(flag ? self : nil)?.run()`, `perform(flag ? [.run] : [])`     | Operation taking the flag, or a filter over a real collection          |
|  [25]   | Failed conversion hidden by `FilePath(url) ?? FilePath(path)`   | Return the conversion failure at the boundary                          |
|  [26]   | Predicate recording what it was asked                           | Select from a set and record events through a separate callback        |
|  [27]   | `switch` over `true` and `false`                                | Ternary for a value, member of the deciding state for an effect        |
|  [28]   | Caller computing a title, limit or fallback for a value         | Member of the value's type, or an option of its component              |

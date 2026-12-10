---
name: coding
description: "Use when writing or reviewing Swift, covering pure expression-oriented functions, algebraic types, collections, typed errors, concurrency, and streams"
---

# [SWIFT_CODING]

Swift 6.4 expression-oriented design with pure functions, algebraic value types, collections, and typed failures. Modules below supply domain primitives before custom code:

| [INDEX] | [DOMAIN]         | [MODULES]                                                                                  |
| :-----: | :--------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Language         | Standard library, Swift Concurrency, `Synchronization`, `Observation`                      |
|  [02]   | Collections      | `OrderedCollections`, `DequeModule`, `HeapModule`, `HashTreeCollections`, `BitCollections` |
|  [03]   | Algorithms       | `Algorithms`, `AsyncAlgorithms`                                                            |
|  [04]   | Enum cases       | `CasePaths` declaring `@CasePathable`, `CasePathsCore` for path readers                    |
|  [05]   | Files, processes | `System`, `Subprocess`, `Network`                                                          |
|  [06]   | Settings         | `Configuration`, `ServiceLifecycle`, `UnixSignals`                                         |
|  [07]   | Observability    | `Logging`, `Metrics`, `Tracing`, `Instrumentation`, `OTel`, `OTelSemanticConventions`      |
|  [08]   | Macros, CLI      | `SwiftSyntaxMacros`, `Sparkle`, `ArgumentParser`                                           |

[REFERENCES]:
- [01]-[OWNERSHIP](references/ownership.md): `~Copyable`/`~Escapable` lifetimes, `Span`/`OutputSpan`, `borrow`/`mutate`, `Mach.Port`, `@safe`
- [02]-[CONCURRENCY](references/concurrency.md): Isolation selection, `actor`, `Mutex`, `withTaskGroup`, custom executors, shields, continuations
- [03]-[STREAMS](references/streams.md): `AsyncSequence` primitives, `Observations`, `AsyncChannel`, `AsyncAlgorithms`, replay multicast, fan-in
- [04]-[MACROS](references/macros.md): `SwiftSyntaxMacros` roles, compile-time error formatters, flat-tagged coding macros, `SwiftDiagnostics`
- [05]-[BOUNDARIES](references/boundaries.md): Extensible coding, `FileDescriptor` locks, `Subprocess` and `kqueue`, `Configuration`, `OTel`
- [06]-[INTEROPERABILITY](references/interoperability.md): Swift C++26 bridging, `@objc @implementation`, `@c`, `CFGetTypeID`, `audit_token_t`

Use `swift:testing` for suites and benchmarks. Use `swift:debugging` for LLDB and Instruments.

## [01]-[FUNCTIONS]

Signatures declare every accepted input, isolation boundary, ownership rule, and typed failure mode upfront:

| [INDEX] | [ANNOTATION]             | [CONTRACT]                                                             |
| :-----: | :----------------------- | :--------------------------------------------------------------------- |
|  [01]   | `throws(E)`              | Fails with `E`; `throws(Never)` and unannotated signatures never throw |
|  [02]   | `async`                  | Suspends; nonisolated `async` executes on caller actor                 |
|  [03]   | `@concurrent`            | Moves nonisolated `async` work off caller actor                        |
|  [04]   | `@Sendable`              | Crosses isolation boundaries; captures `Sendable` values alone         |
|  [05]   | `sending`                | Transfers disconnected region across isolation; caller releases access |
|  [06]   | `borrowing`, `consuming` | Borrows argument without copy, or consumes ownership at call           |

### [01.1]-[PURITY_AND_HIGHER_ORDER]

Pure functions read only arguments and compile-time constants, receiving clocks, locales, and random generators from boundaries. Predicates compose as immutable value combinators with `~=` pattern matching and contravariant `pullback`:

```swift
struct Rule<Subject>: Sendable {
    let test: @Sendable (Subject) -> Bool

    static func && (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) && rhs.test($0) } }
    static func || (lhs: Self, rhs: Self) -> Self { Self { lhs.test($0) || rhs.test($0) } }
    static prefix func ! (rule: Self) -> Self { Self { !rule.test($0) } }
    static func ~= (rule: Self, subject: Subject) -> Bool { rule.test(subject) }

    func pullback<Root>(_ project: @escaping @Sendable (Root) -> Subject) -> Rule<Root> {
        Rule<Root> { test(project($0)) }
    }
}
```

- Order parameters from dependencies and configuration, to behavior policies, to runtime subjects; keep methods data-first
- Collapse members varying by flag, count, or strategy into one parameterized member; overloads serve distinct input types
- Replace `Bool` mode flags with two-case enums, `inout` out-parameters with returned tuples, and repeated slices of one value with that value whole
- Compose key paths (`\Root.field.sub`), partially apply bound methods (`rates.map(applyRate)`), and pass enum case constructors as functions
- Higher-order functions take `(T) throws(E) -> U` and rethrow `E` typed; non-throwing closures bind `E` to `Never`
- Fold predicates under either monoid (`reduce(Rule { _ in true }, &&)` or `reduce(Rule { _ in false }, ||)`) and match `case express && !flagged:`
- Inject `Date`, `Locale`, `some Clock<Duration>`, and `inout some RandomNumberGenerator` from composition boundaries

### [01.2]-[GENERICS_PACKS_AND_BUILDERS]

State minimum constraints with primary associated types (`some Store<Item>`), expand arity with `repeat each` packs, and fold variadic builders via `buildPartialBlock`:

```swift
protocol Store<Item> {
    associatedtype Item: Sendable
    func fetchAll() async throws -> [Item]
}

func gather<Root, each Value>(_ roots: [Root], _ paths: repeat KeyPath<Root, [each Value]>) -> (repeat [each Value]) {
    (repeat roots.flatMap { $0[keyPath: each paths] })
}

@resultBuilder
enum ComponentBuilder {
    static func buildPartialBlock<First>(first: First) -> [First] { [first] }
    static func buildPartialBlock<Element>(accumulated: [Element], next: Element) -> [Element] { accumulated + [next] }
}
```

- Use `some Protocol<Assoc>` for static dispatch and opaque returns; reserve `any Protocol<Assoc>` for heterogeneous storage
- Collapse arity overloads into `repeat each Value` packs, inputs into `some Sequence<Item>`, and outputs into `as type: Output.Type = Output.self`
- Implement `buildPartialBlock(first:)` and `buildPartialBlock(accumulated:next:)` in place of N fixed-arity `buildBlock` overloads
- Replace single-implementation `*Backend` mock protocols with closure fields or one `Sendable` value witness struct

### [01.3]-[VISIBILITY_AND_IMPORTS]

Swift 6 access control replaces barrel files and public re-export layers:
- Default declarations to `internal`, widen to `package` across modules of one package, and expose `public` strictly for library contracts
- Under `InternalImportsByDefault` and `MemberImportVisibility`, imports default to `internal`; mark `public import` only for public signatures
- Keep C, Objective-C++, and private SPI modules behind `internal import` with nominal Swift value wrappers

## [02]-[EXPRESSIONS]

Every `if` and `switch` evaluates directly to a value or tuple, keeping boundary side effects after the decision. Statement `if`/`else` assignment chains and `reduce(into:)` disguising `filter`, `compactMap`, `partitioned(by:)`, or `grouped(by:)` are defects.

### [02.1]-[BRANCHING_AND_TUPLE_SWITCHES]

Decisions reading more than one value evaluate one `switch` expression over their tuple, listing every refused pair explicitly so new cases fail to compile until handled:

```swift
@CasePathable @dynamicMemberLookup
enum OrderPhase: Sendable, Equatable {
    case draft
    case placed(at: Date)
    case shipped(at: Date, carrier: Carrier)
    case cancelled(Refusal)

    func next(on event: OrderEvent) -> Self? {
        switch (self, event) {
            case (.draft, .place(let at)): .placed(at: at)
            case (.placed(let at), .ship(let carrier)): .shipped(at: at, carrier: carrier)
            case (.draft, .cancel(let refusal)), (.placed, .cancel(let refusal)): .cancelled(refusal)
            case (.draft, .ship), (.placed, .place), (.shipped, _), (.cancelled, _): nil
        }
    }
}
```

Replace imperative boolean branches with value expressions:

| [INDEX] | [STATEMENT_FORM]                        | [EXPRESSION_FORM]                                                           |
| :-----: | :-------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `if let x { f(x) } else { fallback }`   | `x.map(f) ?? fallback`                                                      |
|  [02]   | `guard let x else { throw .missing }`   | `let value = switch x { case let value?: value; case nil: throw .missing }` |
|  [03]   | `if n < 0 { } else if n < 10 { }`       | `switch n { case ..<0: ...; case 0..<10: ... }`                             |
|  [04]   | `flag ? a : b`                          | `switch` over the enum the `Bool` stands for                                |
|  [05]   | `if test(x) { work(x) }` with no `else` | `filter`, `first(where:)`, `partitioned(by:)`, or effects as data           |

- Join every value all arms read into the tuple subject; place a condition one arm alone checks in a `where` clause
- Expression arms hold one expression or a `throw`; factor multi-step arm logic into a pure helper function

### [02.2]-[PIPELINES_UNFOLDS_AND_RANGESET]

Each traversal selects a named `Algorithms` stage, an unfold, or a `RangeSet` edit in place of mutable index, flag, or accumulator loops:

| [INDEX] | [TRAVERSAL]        | [MEMBER]                                                                                                  |
| :-----: | :----------------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | Running state      | `reductions(into:_:)`, `lazy.reductions` ending at `prefix(while:)`                                       |
|  [02]   | Neighbors, strides | `adjacentPairs()`, `windows(ofCount:)`, `chunked(on:)`, `chunks(ofCount:)`, `striding(by:)`               |
|  [03]   | Split, search      | `partitioned(by:)`, `partitioningIndex(where:)`, `firstNonNil(_:)`, `minAndMax()`, `min(count:sortedBy:)` |
|  [04]   | Key, group         | `keyed(by:resolvingConflictsWith:)`, `grouped(by:)`, `uniqued(on:)`, `OrderedDictionary(grouping:by:)`    |
|  [05]   | Join, flatten      | `chain(_:_:)`, `interspersed(with:)`, `joined(by:)`, `compacted()`                                        |
|  [06]   | Nested loops       | `product(_:_:)`, `combinations(ofCount:)`, `permutations(ofCount:)`                                       |

```swift
func summarizeSamples(_ samples: [MetricSample]) -> (deltas: [Double], groups: [[MetricSample]], invalidCount: Int) {
    let (invalid, valid) = samples.partitioned(by: \.valid)
    let deltas = valid.adjacentPairs().map { prior, current in current.value - prior.value }
    let groups = valid.chunked(on: \.category).map { _, slice in Array(slice) }
    return (deltas, groups, invalid.count)
}

func runningTotals(_ amounts: [Int]) -> [Int] {
    Array(amounts.reductions(0, +).dropFirst())
}
```

Swift guarantees no tail-call elimination, so `sequence(first:next:)` and `sequence(state:next:)` unfold lazy walks and fixed points, while `RangeSet` handles non-contiguous removals and moves:

```swift
func reachableNodes<Node: Hashable>(from start: Node, neighbors: @escaping (Node) -> [Node]) -> some Sequence<Node> {
    sequence(first: (frontier: TreeSet([start]), seen: TreeSet([start]))) { level in
        let next = TreeSet(level.frontier.flatMap(neighbors)).subtracting(level.seen)
        return switch next.isEmpty {
            case true: nil
            case false: (next, level.seen.union(next))
        }
    }.lazy.flatMap(\.frontier)
}

func pruneInvalid(_ samples: inout [MetricSample]) {
    samples.removeSubranges(samples.indices { !$0.valid })
}
```

- `sequence(state:next:)` mutates uniquely owned local state in place; `Heap` worklists drive best-first walks
- Fixed points read `sequence(first: seed, next: step).adjacentPairs().first { $0 == $1 }?.0`
- `indices(where:)` yields a `RangeSet` consumed directly by `removeSubranges(_:)` and `moveSubranges(_:to:)`
- Bind intermediate steps and annotate closure parameter and return types on long chains to stay under `-warn-long-expression-type-checking-scopes`

## [03]-[TYPES]

Count constructible states on every type: structs multiply fields, enums add cases, and `Optional` adds one state. Lift fields shared across variants into an enclosing struct beside one enum holding per-state data, banning parallel booleans, `Task?`/optional mode fields, opaque `[String: Any]`, and `JSONSerialization`.

### [03.1]-[ALGEBRAIC_VALUES_AND_STAGES]

Declare a nominal type only to enforce an invariant, name cases consumers match, or own operations; other groupings are tuples. Replace `DTO`, `Raw`, `Input`, `Patch`, and `Options` mirrors with synthesized `Codable`, phantom typestates, and `inout` edit closures:

```swift
struct TaggedID<Owner, RawValue: Hashable & Codable & Sendable>: Hashable, Codable, Sendable {
    let rawValue: RawValue
}

struct PositivePort: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt16
    init?(rawValue: UInt16) {
        guard rawValue > 0 else { return nil }
        self.rawValue = rawValue
    }
}

struct Cart<Stage>: ~Copyable {
    var items: [OrderLine]
    consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self { try edit(&self); return self }
    consuming func place() -> Cart<Placed> where Stage == Draft { Cart<Placed>(items: items) }
}
```

- `RawRepresentable` structs validate once in `init?(rawValue:)`, causing synthesized `Codable` to reject invalid wire values automatically
- `TaggedID<Owner, UUID>` inherits `Hashable`, `Comparable`, and `Codable` without unifying with another owner's identifier
- `@CasePathable` derives prisms (`.is(\.draft)`, `phase.placed`, `.modify(\.placed) { ... }`), hashable `value.case` keys, and `allCasePaths`
- `result[case: \.success]` crashes the Swift 6.4.4 compiler with signal 11 where `Success` is a tuple, and compiles over a struct
- Collapse parallel kind enums and lookup tables into one raw-value enum with a computed `traits` tuple `switch`
- Replace wrapper structs restating each inner field with `subscript(dynamicMember:)` forwarding a `KeyPath`
- Type fixed compile-time sizes with `InlineArray<N, T>` (`[N of T]`) and value generic parameters (`struct Matrix<let rows: Int, let columns: Int>`)

### [03.2]-[COLLECTIONS]

Select collections by access pattern, reserving `UniqueBox`, `UniqueArray`, `Span`, and `~Escapable` details for `references/ownership.md`:

| [INDEX] | [ACCESS_PATTERN]                        | [COLLECTION]                         |
| :-----: | :-------------------------------------- | :----------------------------------- |
|  [01]   | Ordered sequence, contiguous storage    | `Array`, `UniqueArray` (`~Copyable`) |
|  [02]   | Fixed compile-time size, zero heap      | `InlineArray<N, T>` (`[N of T]`)     |
|  [03]   | Keyed lookup preserving insertion order | `OrderedDictionary`, `OrderedSet`    |
|  [04]   | Fast hash lookup or membership          | `Dictionary`, `Set`                  |
|  [05]   | Double-ended queue                      | `Deque`                              |
|  [06]   | Min/max priority extraction             | `Heap`                               |
|  [07]   | Persistent structural sharing           | `TreeDictionary`, `TreeSet`          |
|  [08]   | Dense small non-negative integers       | `BitSet` (`BitCollections`)          |

### [03.3]-[QUERIES_AND_RECURSIVE_FOLDS]

Use typed `RegexBuilder` expressions for structured parsing, `#Predicate` for type-checked filtering, and per-case catamorphic folds on recursive `indirect enum` or `UniqueBox` trees:

```swift
enum RuleExpr: Sendable {
    case literal(Bool)
    indirect case not(RuleExpr)

    func fold<Output, E: Error>(onLiteral: (Bool) throws(E) -> Output, onNot: (Output) throws(E) -> Output) throws(E) -> Output {
        switch self {
            case .literal(let value): try onLiteral(value)
            case .not(let inner): try onNot(try inner.fold(onLiteral: onLiteral, onNot: onNot))
        }
    }
}

func parseVersionTag(_ input: String) -> (major: Int, minor: Int)? {
    let pattern = Regex { "v"; TryCapture { OneOrMore(.digit) } transform: { Int($0) }; "."; TryCapture { OneOrMore(.digit) } transform: { Int($0) } }
    return input.wholeMatch(of: pattern).map { ($0.output.1, $0.output.2) }
}
```

- `#Predicate<MetricSample> { $0.valid && $0.value > threshold }` keeps query filters compiler-checked across stores and collections
- `RegexBuilder` composes `Capture`, `TryCapture`, and `ChoiceOf` without brittle string escaping or runtime regex compilation traps

## [04]-[ERRORS]

Subtract error paths in strict four-tier order before declaring a domain error type:

| [INDEX] | [TIER]                    | [FORM]                                               | [USE_WHEN]                                      |
| :-----: | :------------------------ | :--------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Eliminate failure         | `RawRepresentable`, validated struct, `NonEmpty`     | Invariant holds at construction                 |
|  [02]   | Absence without reason    | `Optional<T>`                                        | Missing value carries no actionable fault       |
|  [03]   | Unenriched host failure   | `System.Errno`, `DecodingError`, `CancellationError` | Host error already states the whole failure     |
|  [04]   | Actionable domain failure | `*Error` struct holding `@CasePathable` `Reason`     | Callers branch on typed reasons or attach locus |

Format domain error descriptions through compile-time exhaustive `switch` or compile-time macro synthesis (`references/macros.md`), banning `Mirror(reflecting:)`:

```swift
@CasePathable enum DocumentReason: Equatable, Sendable {
    case unreadable(Errno), truncated(expected: Int, actual: Int), invalidHeader
}

struct DocumentError: Error, LocalizedError, CustomNSError, Equatable, Sendable {
    let subject: String, reason: DocumentReason
    var errorDescription: String? {
        let detail = switch reason {
            case .unreadable(let code): "unreadable (\(code.localizedDescription))"
            case .truncated(let expected, let actual): "truncated (expected \(expected), got \(actual))"
            case .invalidHeader: "invalid header"
        }
        return "\(subject) \(detail)"
    }
    var errorUserInfo: [String: Any] {
        switch reason { case .unreadable(let code): [NSUnderlyingErrorKey: code as NSError]; case .truncated, .invalidHeader: [:] }
    }
}
```

Independent validations accumulate every failure in one pass through `Result`:

```swift
struct ValidationBatchError<Failure: Error & Sendable>: Error, Sendable {
    let first: Failure
    let remaining: [Failure]
    var all: [Failure] { [first] + remaining }

    static func collect<Item, Value>(_ items: some Sequence<Item>, _ validate: (Item) -> Result<Value, Failure>) -> Result<[Value], Self> {
        let outcomes = items.map(validate)
        let failures: [Failure] = outcomes.compactMap { switch $0 { case .failure(let error): error; case .success: nil } }
        let values: [Value] = outcomes.compactMap { switch $0 { case .success(let value): value; case .failure: nil } }
        return switch failures.first {
            case let first?: .failure(Self(first: first, remaining: Array(failures.dropFirst())))
            case nil: .success(values)
        }
    }
}
```

- `do throws(DocumentError)` preserves `DocumentError` inside `catch` without casts (`catch let err where err.reason.is(\.invalidHeader)`)
- `do`, `map`, `filter`, `count(where:)`, `Optional.flatMap`, and `Mutex.withLock` keep `E`; `reduce`, `compactMap`, and `sorted` widen to `any Error`
- Convert host errors once at the boundary (`do { ... } catch let code as Errno { throw DocumentError(subject: path, reason: .unreadable(code)) }`)
- Avoid silent `try?`, empty `catch { return nil }` on I/O, and logging inside leaf library functions before throwing

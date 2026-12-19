# Swift

## Tagless final and fused consumers

A final encoding puts each operation in an algebra and makes a composed description polymorphic in the interpretation. It avoids allocating a syntax tree for the closure interpreter while permitting a plan interpreter to construct a representation deliberately. The expression below fixes the algebra's set of primitives after protocol publication, while new compositions and new interpreters remain independently extensible. The protocol parameter selects an entire interpretation once. `Criterion`'s generic requirement substitutes an `Algebra.Clause` at every intermediate node and keeps the same result type throughout.

```swift
struct Measurement {
    let temperature: Double
    let signal: Double
    let usable: Bool
}

struct Metric: Sendable {
    enum Column: Sendable { case temperature, signal }

    let column: Column
    let read: KeyPath<Measurement, Double> & Sendable

    static let temperature = Self(column: .temperature, read: \.temperature)
    static let signal = Self(column: .signal, read: \.signal)
}

protocol FilterAlgebra {
    associatedtype Clause

    func atLeast(_ metric: Metric, _ value: Double) -> Clause
    func usable() -> Clause
    func both(_ left: Clause, _ right: Clause) -> Clause
}

protocol Criterion {
    func interpreted<A: FilterAlgebra>(as algebra: A) -> A.Clause
}

struct Threshold: Criterion {
    let metric: Metric
    let lowerBound: Double

    func interpreted<A: FilterAlgebra>(as algebra: A) -> A.Clause {
        algebra.atLeast(metric, lowerBound)
    }
}

struct Usable: Criterion {
    func interpreted<A: FilterAlgebra>(as algebra: A) -> A.Clause {
        algebra.usable()
    }
}

struct Both<L: Criterion, R: Criterion>: Criterion {
    let left: L
    let right: R

    func interpreted<A: FilterAlgebra>(as algebra: A) -> A.Clause {
        algebra.both(left.interpreted(as: algebra), right.interpreted(as: algebra))
    }
}

struct Evaluator: FilterAlgebra {
    typealias Clause = (Measurement) -> Bool

    func atLeast(_ metric: Metric, _ value: Double) -> Clause {
        { $0[keyPath: metric.read] >= value }
    }

    func usable() -> Clause { { $0.usable } }

    func both(_ left: @escaping Clause, _ right: @escaping Clause) -> Clause {
        { left($0) && right($0) }
    }
}

indirect enum Plan {
    case atLeast(Metric.Column, bound: Double)
    case usable
    case both(Self, Self)
}

struct Planner: FilterAlgebra {
    func atLeast(_ metric: Metric, _ value: Double) -> Plan { .atLeast(metric.column, bound: value) }
    func usable() -> Plan { .usable }
    func both(_ left: Plan, _ right: Plan) -> Plan { .both(left, right) }
}

func admission(minimumSignal: Double) -> some Criterion {
    Both(left: Usable(), right: Threshold(metric: .signal, lowerBound: minimumSignal))
}

let policy = admission(minimumSignal: 0.8)
let accepts = policy.interpreted(as: Evaluator())
let remotePlan = policy.interpreted(as: Planner())
```

The evaluator accepts `(temperature: 19, signal: 0.81, usable: true)`, rejects any record with `usable = false` without reading its signal, and rejects `NaN` through the ordered comparison. The planner emits `.both(.usable, .atLeast(.signal, bound: 0.8))`, which can be normalized and rendered by a backend with bound parameters. Equality between interpretations is a domain law. A backend admitting nullable signals must give them the evaluator’s rejection behavior, and a backend applying a different `NaN` ordering must normalize them or reject that filter. `Metric` pairs the storage identifier and projection once. A production public API can make metric construction private and expose every legitimate metric through declarations, so a caller cannot accidentally pair the temperature column with the signal key path.

The final encoding has a fixed result family through `A.Clause`, effectively an associated result for one logical sort. A family of typed numeric, Boolean and optional clauses would need separate associated slots, constrained representations, or a generic syntax type Swift can name without general higher-kinded associated type constructors. A new primitive modifies the algebra and every interpreter, while a new composition merely conforms to `Criterion`. An initial encoding gives optimizers and serializers one concrete tree to transform. A final encoding specializes access through conformance and lets the optimized interpreter skip the tree. A hybrid keeps the final façade and uses a tree only in interpreters that need inspection. Swift compiler docs describe the underlying generic substitutions and witness use, rather than guaranteeing devirtualization or closure elimination at every call site. [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf), [Swift Foundation Predicate](https://github.com/swiftlang/swift-foundation/tree/main/Sources/FoundationEssentials/Predicate)

### Contravariant inputs and product accumulators

A transducer can be stated as a transformation on a step function, independent of the destination state. Swift can retain its state type as a generic parameter on each combinator. A product of consumers fans out one input into separate accumulators in one traversal. This bounded form omits completion and early-termination effects, which require an additional protocol if they are part of the contract.

```swift
struct Reduction<Input, State> {
    let start: () -> State
    let step: (inout State, Input) -> Void

    func contramap<Source>(_ project: @escaping (Source) -> Input) -> Reduction<Source, State> {
        Reduction<Source, State>(start: start, step: { step(&$0, project($1)) })
    }

    func accepting(_ predicate: @escaping (Input) -> Bool) -> Self {
        Self(start: start, step: { state, input in
            switch predicate(input) {
            case true: step(&state, input)
            case false: ()
            }
        })
    }

    func paired<Other>(with other: Reduction<Input, Other>) -> Reduction<Input, (State, Other)> {
        Reduction<Input, (State, Other)>(start: { (start(), other.start()) }, step: { pair, input in
            step(&pair.0, input)
            other.step(&pair.1, input)
        })
    }

    func consume(_ input: some Sequence<Input>) -> State {
        input.reduce(into: start(), step)
    }
}

let count = Reduction<Double, Int>(start: { 0 }, step: { count, _ in count += 1 })
let sum = Reduction<Double, Double>(start: { 0 }, step: { sum, value in sum += value })
let admittedSignals = count.paired(with: sum).contramap(\Measurement.signal).accepting(accepts)
```

For accepted signal values `0.90` and `0.80`, interspersed with an unusable `0.99`, `admittedSignals.consume` produces `(2, 1.7)` up to floating-point rounding. Placement of `accepting` determines the level of the predicate. Placing it before `contramap` would filter `Double`. After it, filtering still sees the full source measurement. The projection and predicate each run once per eligible record because composition wraps the paired consumer from outside. There is no projected array and no duplicate pass over a single-use sequence. `start` is a factory so different calls cannot mistakenly reuse a reference accumulator unless the supplied factory itself does so. A true short-circuiting reducer requires a `ControlFlow`-style sum for the step result and a driver that stops pulling, while a stateful stage such as stable deduplication needs its own state product. A parallel reduction additionally needs a valid combine operation. Ordinary floating-point addition is sensitive to grouping, so a design promising deterministic totals must specify order or use a different numerical strategy. [Swift Sequence implementation](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Sequence.swift), [Swift Algorithms](https://github.com/apple/swift-algorithms)

## Elaboration through builders and macros

A result builder belongs at the construction seam. A block can elaborate to a static product, a runtime heterogeneous plan, or a fused executable value. Those outputs have different costs. A builder returning `[Pass]` via repeated prefix concatenation may become quadratic. A variadic generic conjunction can preserve types and defer execution but may enlarge the specialization graph. A tree-building builder can make preflight inspectable and keep observable effects outside construction. Pass values in a `buildExpression` overload must already represent **descriptions** if deferred execution is a requirement, because an expression argument evaluates before `buildExpression` receives it. [SE-0289 result builders](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0289-result-builders.md), [SE-0348 `buildPartialBlock`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0348-buildpartialblock.md)

```swift
@resultBuilder
struct CriteriaBuilder {
    static func buildPartialBlock<First: Criterion>(first: First) -> First { first }

    static func buildPartialBlock<Accumulated: Criterion, Next: Criterion>(
        accumulated: Accumulated,
        next: Next
    ) -> Both<Accumulated, Next> {
        Both(left: accumulated, right: next)
    }
}

func criteria<Description: Criterion>(
    @CriteriaBuilder _ description: () -> Description
) -> Description {
    description()
}

func admission(minimumSignal: Double, minimumTemperature: Double) -> some Criterion {
    criteria {
        Usable()
        Threshold(metric: .signal, lowerBound: minimumSignal)
        Threshold(metric: .temperature, lowerBound: minimumTemperature)
    }
}
```

The block elaborates to `Both<Both<Usable, Threshold>, Threshold>`. The language does not implicitly supply dynamic loops or branch forms, which the builder can expose when they fit the intended representation. A dynamic loop combined with `buildArray` introduces a homogeneous array of partial components. `buildEither` can preserve alternative types in a sum `Choice<Left, Right>` while `buildOptional` can encode absence through an identity clause. `buildLimitedAvailability` is the seam for an availability-specific result that could otherwise escape through its concrete type. An existential can absorb that type difference at the cost of erasing concrete structure. Swift 6.5’s or future release branches can implement newer inference rules independently of builder hooks, so consult the exact proposal status for generic-placeholder changes. [SE-0566 result-builder generic inference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0566-infer-result-builder-generics.md)

| Term | Contract and sharp edge |
| --- | --- |
| `buildExpression` | Introduces context and lifts expression types into builder components. Overload shape controls inference at each statement. |
| `buildPartialBlock(first:)` | Initializes the accumulated typed product from the first component. |
| `buildPartialBlock(accumulated:next:)` | Folds left through statements. Choosing `Both` makes a nested left-associated static representation. |
| `buildEither(first:)` / `second:` | Introduce branch alternatives. One concrete enclosing type can describe both possible runtime branches. |
| `buildOptional` | Handles an absent branch. Its empty interpretation should match the algebra’s identity. |
| `buildArray` | Handles `for` in a builder and receives a homogeneous array of components. |
| `buildFinalResult` | Lowers the accumulated component to the declared output and can change representation. |
| `buildLimitedAvailability` | Transforms an availability-specific component before it leaves its guarded context. |
| Freestanding expression macro | `#name(...)` expands in an expression position under the macro’s declared result contract. |
| Freestanding declaration macro | `#name(...)` introduces declarations in its context. Introduced names form part of its API. |
| `@attached(peer)` | Produces companion declarations in the annotated declaration’s scope. |
| `@attached(member)` | Produces members of an annotated declaration, subject to the role’s context and named declarations. |
| `@attached(memberAttribute)` | Adds attributes to members, often used to compose with other accessor or member expansions. |
| `@attached(accessor)` | Produces accessors for an annotated declaration. Storage and initialization behavior can change with the accessors. |
| `@attached(extension)` | Produces extensions, often adding a conformance and its witnesses. Its declared conformance capabilities matter for type checking. |
| `names: named(...)`, `prefixed(...)`, `suffixed(...)`, `arbitrary` | Describe generated declaration names, affecting member lookup and tooling. Broad arbitrary lookup can cost more than a bounded declaration list. |
| `MacroExpansionContext.makeUniqueName` | Provides a generated name suitable for a private expansion helper. Generated names should not masquerade as stable public API. |
| `#externalMacro(module:type:)` | Binds a declaration to its compiler plug-in implementation. The implementation works on syntax and expansion context. |
| `DeclSyntax` / `ExprSyntax` | SwiftSyntax nodes preserve syntactic structure. SwiftSyntax does not provide arbitrary semantic type queries over the client program. |
| `SwiftDiagnostics` | Expansion-time diagnostics and fix-its tied to source syntax. The expanded program still undergoes normal type checking. |
| `@propertyWrapper` | Value-level storage/access transformation instantiated as part of the property’s owner. |
| `wrappedValue` / `projectedValue` | Ordinary surface and alternate `$property` access path. They may have different type, mutability, and lifetime. |
| `@Observable` | Observation macro synthesizes access tracking and mutation instrumentation around members. It does not by itself choose an actor or make every access concurrently safe. |
| `@ObservationIgnored` | Excludes a property from generated observation tracking. Use for storage that does not independently determine observed state. |

An attached macro that synthesizes tag-based `Codable` has a better division of labor when the enum declaration is the schema, the attribute supplies only deviations, and expansion emits ordinary `switch` witnesses and key definitions. SwiftSyntax can reject an ambiguous tag declaration based on syntax and point at both source alternatives. Type constraints on payload `Codable` conformance should appear in the emitted declaration so the compiler proves them. Macro expansion and runtime data migration are separate stages. A generated key change can alter a persistent wire format just as easily as a handwritten key change. [SE-0382 expression macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0382-expression-macros.md), [SE-0389 attached macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0389-attached-macros.md), [SE-0402 extension macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0402-extension-macros.md), [SwiftSyntax](https://github.com/swiftlang/swift-syntax), [SE-0395 Observation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0395-observability.md)

## Polymorphism and type identity

Swift has no general higher-kinded associated type constructors. Primary associated type syntax instead binds ordinary witnesses in use-site constraints, allowing a structural relation to survive either opaque abstraction or existential erasure.

```swift
protocol Reader<Value> {
    associatedtype Value

    func read() -> Value
}

struct Fixed<Value>: Reader {
    let value: Value

    func read() -> Value { value }
}

struct MappedReader<Base: Reader, Value>: Reader {
    let base: Base
    let transform: (Base.Value) -> Value

    func read() -> Value { transform(base.read()) }
}

extension Reader {
    func mapped<Output>(_ transform: @escaping (Value) -> Output) -> some Reader<Output> {
        MappedReader(base: self, transform: transform)
    }
}
```

`Fixed(value: "moss").mapped(\.count)` returns a reader whose value is `Int`. Reading it returns `4`. The associated type of `Fixed` and the input of `MappedReader.transform` are equal by construction. `MappedReader` holds its source as its concrete generic type. The `some` result hides representation from the caller, who still has its stable identity and the `Output` witness. A second `mapped` builds another composition. If transformations must be sendable or must preserve isolation, add their appropriate constraints at the API you need. A stored `@escaping` transformation can capture mutable state and run each time `read()` is called. The abstraction promises deferred evaluation. Caching would be an additional policy with its own identity and synchronization. [SE-0244 opaque result types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0244-opaque-result-types.md), [SE-0346 primary associated types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0346-light-weight-same-type-syntax.md)

### Four ways to choose a concrete implementation

| Kind | Who picks | What stays available |
| --- | --- | --- |
| `func f<R: Reader>(_ r: R)` | Caller, by argument, for each invocation | Concrete identity and relationships among all appearances of `R` |
| `func f(_ r: some Reader<Int>)` | Caller, for that argument | The compiler has identity and knows `Value == Int`. A second independent `some` parameter can differ |
| `func make() -> some Reader<Int>` | Implementation of `make` | One underlying type for the declaration and generic substitutions, hidden behind the stated constraints |
| `let r: any Reader<Int>` | Whichever implementation is stored at runtime | `Value == Int` and any callable requirements the existential exposes |

For a dynamic list such as `[any Reader<Int>]`, store a `Fixed<Int>` and any mapped reader producing `Int`. Reading either returns an `Int` through its conformance. Appending a `Reader<String>` fails. Passing one existential to a generic function may **implicitly open** it for that call. The compiler treats the contained value as some particular conformer and carries that identity as far as it can. Unrelated containers do not automatically open to the same type. An invariant generic result containing the opened type also may be unable to escape, because a bare existential cannot represent every such generic relationship. A single opened `any Equatable` is not permission to compare it to another dynamically chosen `any Equatable` of unknown concrete type. [SE-0335 existential `any`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0335-existential-any.md), [SE-0352 implicitly opened existentials](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0352-implicit-open-existentials.md), [SE-0353 constrained existentials](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0353-constrained-existential-types.md)

When a constructor chooses between different concrete types in two ordinary branches, decide whether the domain is closed. A `ReaderMode` enum can conform to `Reader` once, store distinct payloads, and switch in its witness. Both branches then construct the same concrete enum type, so an opaque result fits. A plug-in registry whose implementations grow independently usually needs an existential. Use manual erasure when you have an extra behavior to provide, such as a normalization rule, an adapted associated type relationship, or a specific stable interface for storage. A wrapper whose only role is to delegate every requirement may duplicate what `any` already supplies.

A protocol **requirement** gets a witness in the conformance. Methods declared only in an extension are statically selected from the available type information. Consider a default method `summary()` in `extension Reader`, and a concrete `Fixed.summary()` with the same signature. A caller through a generic `R: Reader` sees the extension operation unless `summary()` is a requirement of `Reader`. Then the conformance can witness it with an implementation and dispatch through the witness. This is where claims of “extensible” should turn into an explicit list of override points. Keep default implementations on genuinely derived behavior and put each required variation in the protocol. [Swift protocols](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/protocols/)

### Conditional conformance and protocol refinement

`extension CacheKey: Hashable where Value: Hashable` makes `Hashable` available when the stored value can support it. Conditional conformance is a promise about a type family. Overloading a concrete member for `where Value: Hashable` adds an operation for a subset of that family. It does not make the whole type conform. Protocol refinement such as `RandomAccessCollection: BidirectionalCollection` strengthens both contract and algorithmic opportunities. Asking for `RandomAccessCollection` buys constant-time index displacement, which APIs such as binary partition search can use. Asking for `Collection` alone buys repeatable traversal and reusable indices. A `Sequence` can consume an input and need no repeatable traversal. [SE-0143 conditional conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0143-conditional-conformances.md), [Swift Collection source](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Collection.swift)

| Term | Consequence |
| --- | --- |
| `T.Type` and `T.self` | Metatype type and concrete metatype expression respectively. |
| `(any P).Type` | Metatype of the existential container. Its value is `(any P).self`. |
| `any P.Type` | Existential for metatypes of concrete conforming types. Each instance can identify a different conformer. |

## Packs and value generics

An ordinary generic `T` varies a type. `[T]` varies the runtime count of elements with the same static type. A parameter pack `each T` varies the number and types of generic inputs while preserving the identity of each position. An integer generic varies a compile-time value. Reach for each only when that axis matters.

```swift
struct Field<Root, Value> {
    let path: KeyPath<Root, Value>

    func read(_ root: Root) -> Value { root[keyPath: path] }
}

func readFields<Root, each Value>(
    _ root: Root,
    _ fields: repeat Field<Root, each Value>
) -> (repeat each Value) {
    (repeat (each fields).read(root))
}

struct Tile {
    let name: String
    let samples: Int
    let opaque: Bool
}

let tile = Tile(name: "north", samples: 64, opaque: true)
let fields = readFields(tile, Field(path: \.name), Field(path: \.samples), Field(path: \.opaque))
```

The result is `(String, Int, Bool)`, with values `("north", 64, true)`. A second call can ask for two fields. Each expansion substitutes one element type in its matching expression. The expansion evaluates its operand for every pack position. It may call a generated specialization or a generic implementation, as decided by the compiler. A `repeat` expansion involving two packs in the same pattern implies a common shape. Pair fields with transforms of matching input type under one expansion when the relation belongs in the signature. A tuple with an expansion can carry a pack-shaped result, while `[Any]` loses the positional relationships and relies on casts at recovery. [SE-0393 value and type parameter packs](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0393-parameter-packs.md), [SE-0398 variadic types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0398-variadic-types.md)

Pack iteration means applying a common operation to each position where the local is generic over that position. A loop can return when it encounters a failure, or append every error and continue. A tuple expansion is a natural way to **produce** a tuple. Pack iteration is a natural way to execute a common check, short-circuit, or accumulate a homogeneous summary from heterogeneous inputs. A pack-shaped `combine<each Value, E: Error>(_ results: repeat Result<each Value, E>)` can use `for result in repeat each results` to gather failures in argument order. If no failures exist, `(repeat try (each results).get())` reconstructs the success tuple. The sweep is what makes accumulation possible. A single expansion of `try .get()` would fail at the first throwing position. The second sweep visits already materialized results and does not rerun the work that produced them. [SE-0408 pack iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0408-pack-iteration.md)

A **value generic** relates dimensions when the caller knows them statically. `InlineArray<4, Float>` carries its count as part of its type. The spelling `[4 of Float]` names the same kind of fixed-size storage. `InlineArray` places element storage inline in its own representation. It can live in a heap-allocated object, so inline means relative to its enclosing value. A generic `let count: Int` allows you to repeat the same dimension in the input and output type. The supported integer-generic grammar is smaller than general dependent types. Avoid assuming a type can spell an arbitrary product of two size parameters. If an extent arrives from a file at runtime, carry it in a value and use an appropriate dynamic buffer or a separate conversion at a known size boundary. [SE-0452 integer generic parameters](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md), [SE-0453 InlineArray](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md)

The experimental `LiteralExpressions` flag extends selected compiler-evaluated integer contexts, including raw enum values and section initializers, to a restricted grammar of integer literals, integer operators and references to other eligible constants. [SE-0531 Literal Expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0531-literal-expressions.md)

## State and capability algebra

A runtime transition relation over `(Phase, Event)` can encode dependent payloads, a legal-domain projection, and a typed refusal in one exhaustive expression. An effects interpreter can execute the result without a second copy of the transition table.

```swift
struct Report: Sendable {
    enum Phase: Equatable, Sendable {
        case draft
        case published(revision: Int)
        case withdrawn(previousRevision: Int, reason: String)
    }

    enum Event: Equatable, Sendable {
        case publish(revision: Int)
        case withdraw(reason: String)
    }

    struct Refusal: Error {
        let phase: Phase
        let event: Event
    }

    let title: String
    let phase: Phase

    func applying(_ event: Event) throws(Refusal) -> Self {
        let next: Phase = switch (phase, event) {
        case let (.draft, .publish(revision)) where revision > 0:
            .published(revision: revision)
        case let (.published(revision), .withdraw(reason)):
            .withdrawn(previousRevision: revision, reason: reason)
        default:
            throw Refusal(phase: phase, event: event)
        }
        return Self(title: title, phase: next)
    }
}
```

A withdrawal from revision `12` carries that revision into its destination state. A draft withdrawal returns typed refusal containing the rejected edge. To return a plan, give each successful transition a product of destination and effects. Its interpreter owns commit, retries, and reconciliation.

The `default` arm encodes a uniform policy for all other combinations. If adding a new phase should force every transition to be reconsidered at compile time, enumerate the rejected rows as explicit patterns. In a cross-product of states and events, grouped patterns can express the uniform rows while retaining exhaustiveness. `@unknown default` serves a separate purpose with imported resilient enums. It handles future cases while preserving diagnostics for known unhandled ones. [SE-0380 if and switch expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0380-if-switch-expressions.md), [SE-0192 non-exhaustive enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0192-non-exhaustive-enums.md)

### Put the phase in the type when the caller already knows it

A dynamic sum works for a report loaded from disk in any phase. A phantom stage works for a caller building a batch in a known order. Here the stage is a type parameter without a corresponding stored field.

```swift
enum Collecting {}
enum Finished {}

struct Batch<Stage>: ~Copyable {
    private var rows: [String]

    private init(rows: [String]) { self.rows = rows }
}

extension Batch where Stage == Collecting {
    init() { self.init(rows: []) }

    mutating func append(_ row: String) { rows.append(row) }

    consuming func finish() -> Batch<Finished> {
        Batch<Finished>(rows: rows)
    }
}

extension Batch where Stage == Finished {
    consuming func intoRows() -> [String] { rows }
}
```

`finish()` changes the stage in its result, and `consuming` ends use of this noncopyable instance. The caller can create a second collecting batch intentionally. It cannot take the old instance back after finishing it or append to the finished one. A hypothetical `struct Batch<Stage>` with default copyability would still restrict methods by stage, while leaving a copied collecting value usable. Value copyability is a separate design decision from state modeling. Use the noncopyable variant when duplicate authority over a resource or transition would be a bug. Keep the enum when runtime case inspection, snapshotting, or editing many records is the point.

### Name the invariant and its scope

A `PageNumber` says every instance satisfies its numeric range. A `Tagged<Report, UUID>` says a report ID cannot accidentally be supplied where a user ID goes. It does not establish that a given report ID exists in a database. A generation-tagged handle can detect slot reuse in an arena at runtime. If a handle also needs identity for a particular arena instance, store that arena identity or use a scoped view. A phantom type such as `Handle<Kind>` distinguishes kinds at compile time while two separate arenas of the same kind still share their static type. [Swift Tagged](https://github.com/pointfreeco/swift-tagged)

The same distinction applies to a key path. `WritableKeyPath<Document, Value>` proves the types at either end of the path. It says nothing about whether a document is editable under a given business policy. Encode stable structural facts in types. Supply current, reversible, or external facts to the operation that owns the decision. A typed primitive with a private initializer is only as strong as all entry points, including decoding. When a raw value must be nonzero, a decoding path must create it through the same construction policy. An autogenerated decoder stores decoded fields directly unless the type or its representation changes that behavior. [Swift encoding custom types](https://developer.apple.com/documentation/foundation/encoding-and-decoding-custom-types)

## Traversal and expression costs

Lazy operators defer per-element work and can repeat it on subsequent traversal. A fused reduction pays one traversal and its accumulator’s storage. A stable top `k` needs a tie-breaker plus a bounded selection structure or a full sort when `k` approaches input size. Grouping materializes key-indexed storage when it must support later random access. [Swift Algorithms](https://github.com/apple/swift-algorithms), [Swift Collections Heap](https://github.com/apple/swift-collections/tree/main/Sources/HeapModule)

### Recursion schemes

```swift
indirect enum Query {
    case text(String)
    case negated(Query)
    case all([Query])

    func folded<Output>(
        text: (String) -> Output,
        negated: (Output) -> Output,
        all: ([Output]) -> Output
    ) -> Output {
        switch self {
        case let .text(term): text(term)
        case let .negated(child): negated(child.folded(text: text, negated: negated, all: all))
        case let .all(children): all(children.map { $0.folded(text: text, negated: negated, all: all) })
        }
    }
}
```

A **fold** interprets the recursion in the input, one case at a time. With `text` returning `1`, `negated` adding `1`, and `all` adding one to the maximum depth of its children, `.all([.text("moss"), .negated(.text("fern"))])` returns `3`. A renderer over the same tree instead returns text for the two terms, brackets the negation as needed, and joins the children. An **unfold** generates a sequence or tree from state and a next-step operation, such as pulling pages until a cursor becomes `nil`. A **scan** returns the intermediate accumulations. A **traverse** applies a fallible, asynchronous, or other effectful function across a structure and returns the resulting shape or effect failure policy. A **zip** aligns positions and commonly stops at the shorter input. Say if a length mismatch is a domain failure.

The fold above eagerly calls all child interpretations before passing their outputs to `all`. A Boolean interpreter that should stop on the first false child needs a short-circuiting visitor or a different fold algebra. Replacing `all` with an arbitrary closure does not undo the work already done by `map`. For large depth, use an explicit stack and a documented traversal order. A custom array-backed tree with parent or child indices may also avoid a recursively retained object chain. Choose recursion when the domain bounds depth. Choose an explicit worklist when input controls depth or resumable traversal matters.

| What the caller needs | Shape to request | Cost or invariant to name |
| --- | --- | --- |
| Samples in timed windows | Lazy count windows, or a stateful time-window operator | Index category, tail behavior, and whether overlap duplicates work |
| Runs with the same adjacent key | Adjacent chunking | Equal keys separated by another key form distinct runs |
| One group per key globally | Grouping into a dictionary or ordered dictionary | Distinct-key memory, output order, and failure on invalid keys |
| First location in sorted data | Partition point or binary search | Monotonic predicate and indexed random access for logarithmic steps |
| Several top candidates | Bounded heap, or full sort when many items are returned | `O(n log k)` selection, then ordering selected results, with tie policy |
| Content backed by another owner | `Substring`, `ArraySlice`, or `Span` | Retained backing storage for ordinary slices, scoped lifetime for a span |
| Text highlighting after normalization | Source-range mapping with an explicit index space | Original `String.Index` positions and the unit used by the matching engine |

Case folding and normalization can expand or merge text. Store a provenance mapping from normalized ranges back to original indices, then compose it with the match ranges. Swift `String.Index`, Unicode scalar offsets, UTF-8 offsets, UTF-16 offsets, and grapheme clusters inhabit different coordinate systems. Pick a representation once at the boundary, then preserve it through the algorithm. [Swift Strings and Characters](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/stringsandcharacters/)

## Typed effects and failure

Typed throws is strong when caller and callee share a recovery vocabulary. A small parser can throw `.missingVersion`, `.invalidVersion`, or `.unsupportedVersion`. The caller can switch on the concrete error type and decide which case is repairable. A general host integration may need to propagate errors from frameworks or new plug-ins as `any Error`. A library that promises one domain error can wrap a foreign error with enough context to preserve its cause. Converting every error to a string deletes structure. Turning every error into a public variant can couple the caller to private implementation details. Draw the boundary where recovery behavior changes. [SE-0413 typed throws](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md)

```swift
enum NumberError: Error, Equatable {
    case badNumber(String)
    case outOfRange(Int)
}

func level(_ text: String) throws(NumberError) -> Int {
    switch Int(text) {
    case let value? where (0...100).contains(value): value
    case let value?: throw .outOfRange(value)
    case nil: throw .badNumber(text)
    }
}

```

`level("120")` throws `.outOfRange(120)` and `level("?")` throws `.badNumber("?")`. An erased error can preserve the underlying value for a dynamic cast but loses static exhaustiveness. A generic effect parameter can preserve the original effect through one layer. `Failure == Never` is the nonthrowing specialization. Widening from one concrete cause to several sources requires a deliberate sum type or an erased open set.

| Term | Contract and sharp edge |
| --- | --- |
| `throws(E)` | Function effect whose error type is statically part of the contract. Changes to a public error type can affect caller exhaustiveness. |
| `throws(any Error)` | Open error effect. Interoperation with unknown implementation errors and common middleware. |
| `throws(Never)` | Empty error effect. A call requires no error handler or `try`. |
| `rethrows` | Conditional effect tied to invoking throwing parameters under language restrictions. A generic `throws(E)` additionally names the type and can preserve it through data. |
| `do throws(E)` | Gives an explicit thrown error type to statements in a `do` block, useful for closure inference and error patterns. |
| `catch let failure as E` | Dynamic discrimination of an erased failure. An unmatched error needs a propagation or handling path. |
| `catch .variant(let payload)` | Pattern dispatch when the concrete error type and case are known. Catch guards can leave values unhandled. |
| `Result<Success, Failure>` | Reifies one outcome as ordinary data for deferred observation, storage, parallel collection, or aggregation. |
| `Result(catching:)` | Captures a throwing function while preserving its failure parameter. Async overloads arrived in Swift 6.4. |
| `Result.get()` | Moves the stored failure back into `throws(Failure)` when consumed according to the applicable overload. |
| Applicative accumulation | Independent fields each produce an outcome. Collect all failures before constructing the aggregate product. |
| Error precedence | Ordering rule for concurrent or layered errors. Completion order, input order, and domain priority give different output. |
| Error reconciliation | Combine primary and cleanup outcomes. Four input pairs exist even when the success of cleanup is `Void`. |
| `CancellationError` | Conventional thrown cancellation signal. `Task.cancel()` sets cooperative state. The API determines its failure channel. |

A four-case reconciliation closes a subtle resource bug. If both the main operation and cleanup fail, throwing from cleanup alone replaces the primary cause. If cleanup failure is discarded, a successful operation can be reported while its user-visible commit failed. A tuple switch over `(Result<Value, E>, Result<Void, E>)` models all four outcomes and can call an injected `(E, E) -> E` only on dual failure. `withTaskCancellationShield` keeps an already-cancelled task from short-circuiting the async cleanup region. [SE-0504 cancellation shields](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md), [SE-0530 async Result](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0530-async-result-support.md)

### Preserve failures at a concurrent join

```swift
protocol Loader<Value, Failure>: Sendable {
    associatedtype Value: Sendable
    associatedtype Failure: Error

    func load() async throws(Failure) -> Value
}

func loadBothCaptured<L: Loader, R: Loader>(
    _ left: L,
    _ right: R
) async throws(L.Failure) -> (left: L.Value, right: R.Value)
where L.Failure == R.Failure {
    async let first = Result(catching: left.load)
    async let second = Result(catching: right.load)
    let (a, b) = await (first, second)
    return (try a.get(), try b.get())
}
```

The two `Loader` witnesses can differ in success type and share `Failure`. The throwing operations become `Result` inside their respective children, so the join preserves each concrete failure channel without relying on throw-type inference at the `async let` read. Both children are observed before the left-first error policy runs. A first-failure policy requires different control flow. [SE-0317 async let](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0317-async-let.md), [SE-0530 async Result](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0530-async-result-support.md)

## Ownership and lifetime dependencies

Identity, uniqueness, mutability, lifetime, and isolation are independent. A `Span<Int>` can be copied as a view while it remains dependent on its storage. A unique owning box can outlive the binding that created it if its ownership moves. A borrowed class instance may still denote shared mutable state. Noncopyability prevents the duplication of that Swift value, and a separately exposed native handle may still alias the resource. Swift’s access checker governs exclusivity to locations. Its ownership system governs uses of values. Nonescapability preserves dependencies on an origin. [SE-0390 noncopyable structs and enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md), [SE-0446 nonescapable types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md), [SE-0447 spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0447-span-access-shared-contiguous-storage.md)

| Term | Contract and sharp edge |
| --- | --- |
| `~Copyable` | Suppression of implicit `Copyable`. A struct or enum can model a uniquely owned capability. A generic declaration can accept both families. |
| Conditional `Copyable` | Makes a generic wrapper copyable only for the payload types satisfying the conformance requirements. |
| `borrowing` | Callee gains a nonconsuming parameter use. Explicit duplication may still be possible when the type is `Copyable`. |
| `consuming` | Callee takes ownership. A copyable argument can be implicitly copied when the caller still uses it. |
| `consume` | Ends use of that binding by moving its current value. Consuming one field can partially initialize a containing value until the field is replaced. |
| `copy` | Explicitly requests a copy of a copyable value. A byte-for-byte duplication is a separate representation property. |
| `inout` | Exclusive mutable access plus writeback semantics. A computed property can use a temporary when the accessor supplies no direct mutable projection. |
| `borrowing func` | Receiver is used without being consumed, subject to what its members and storage allow. |
| `consuming func` | Receiver ownership becomes the method’s responsibility, enabling a terminal operation or a phase transformation. |
| `~Escapable` | Suppresses the default. A dependent value may be returned only under an allowed dependence. An unconstrained `Any` box loses the guarantee. |
| Lifetime dependence | Associates a result with one or more sources. The call site checks whether the result outlives them. |
| `@lifetime(borrow source)` / `@_lifetime(borrow source)` | Borrow dependence preserves the result’s single origin. Swift library interfaces can serialize different spellings behind `LifetimeDependence`, `Lifetimes` and related feature guards. Custom source authoring remains toolchain-dependent. |
| `@_lifetime(copy source)` | Experimental propagation of source dependencies when a view is derived from another view. Avoids claiming a borrow of an intermediate binding when ownership depends on its origin. |
| Scoped callback | Temporarily lends a projection through a nonescaping closure. Its result can remain generic even while access to the lent storage is bounded. |
| `Span<Element>` | Bounded, non-owning view of initialized contiguous elements. The underlying owner remains alive for the view. |
| `MutableSpan<Element>` | Exclusive mutable view over initialized elements. Conversions and storage accesses remain specific to its owner and lifetime. |
| `OutputSpan<Element>` | Tracks initialization of output storage so initialization and destruction know which elements are live. |
| `RawSpan` | Byte-oriented view for parsing and contiguous raw data. Endianness and document encoding still belong to the protocol. |
| `MutableRawSpan` | Modifies bytes under a bounded exclusive access. Raw storage can have stronger invariants when it backs an already typed value. |
| `UTF8Span` | A UTF-8-specific view with validity-related APIs. Byte offsets still differ from grapheme positions. |
| `Ref<Value>` | Swift 6.4 first-class borrowed projection to a value. It carries lifetime constraints when stored or passed. |
| `MutableRef<Value>` | First-class mutable projection with exclusivity. Treat its scope as part of the API. |
| `Optional.take()` | Extracts the stored value and leaves `nil`. Handy for ownership transfer from a container or exchange slot. |
| `Optional` borrowing access | Swift 6.4 allows inspecting or updating a noncopyable payload without consuming the entire optional through the newly introduced forms. |
| `BitwiseCopyable` | Storage can be copied bitwise under the language’s contract. Valid bit patterns, endianness and stable wire layout remain separate. |
| `ConvertibleFromBytes` | Opts into safe interpretation by the 6.4 raw-span loading family. Each load still has a bounds contract. |

A four-byte fixed header illustrates the split between malformed input and a memory bug. The caller supplies an initialized slice. The decoder defines wire order, requires the four bytes, and produces an owned scalar that can escape the input.

```swift
enum FrameError: Error {
    case missingHeader(actualBytes: Int)
    case unsupportedVersion(UInt8)
}

struct FrameHeader: Equatable {
    let version: UInt8
    let flags: UInt8
    let payloadCount: UInt16
}

func decodeHeader(_ bytes: Span<UInt8>) throws(FrameError) -> FrameHeader {
    switch bytes.count {
    case ..<4: throw .missingHeader(actualBytes: bytes.count)
    default:
        switch bytes[0] {
        case 1: FrameHeader(version: 1, flags: bytes[1], payloadCount: UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
        case let version: throw .unsupportedVersion(version)
        }
    }
}
```

Input `01 80 01 02` yields `version = 1`, `flags = 128`, and `payloadCount = 258`. A buffer of length three yields the specified domain error before a subscript. This function validates the header width and version, while a full frame decoder must compare payload length to the remaining bytes before creating a payload view. If decoding returned a borrowed payload span, its result would need the source lifetime through a suitable span operation, dependent result, or scoped callback. A parser over memory-mapped data must ensure the mapped owner remains live even when parsing is conceptually pure. [SE-0507 borrow/mutate accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md), [SE-0519 Ref and MutableRef](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md), [SE-0525 safe raw span loading](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md), [SE-0532 noncopyable Optional improvements](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0532-optional-noncopyable-improvements.md)

## Accessors and storage projection

Copy-in/copy-out access can be correct yet expensive. A getter that returns an array followed by a setter may make uniqueness fail while the temporary and backing storage are both references to the same buffer, forcing a copy. A mutable projection can hand the caller a directly exclusive view of the element and perform writeback at the right level. Separately, a borrowing projection can expose a noncopyable field for reading. New accessor spellings make these implementations part of source semantics, where older code often used underscore-prefixed forms. [Accessors vision](https://forums.swift.org/t/prospective-vision-accessors/76707), [SE-0474 yielding accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0474-yielding-accessors.md), [SE-0507 borrow and mutate](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md)

| Term | Contract and sharp edge |
| --- | --- |
| `get async throws(E)` | Effectful read. Available for appropriate read-only members rather than a general async mutable accessor. |
| `mutating get` | A value read mutates its receiver, usually affecting access on a `let` binding. |
| `nonmutating set` | Writes without mutating the enclosing value binding, often via an interior reference or an external storage mechanism. |
| `yielding borrow` | Coroutine accessor yields a borrowed value. Implementation can do pre- and post-yield work under the borrow. |
| `yielding mutate` | Coroutine accessor yields unique mutable access. Useful for scoped writeback or cleanup. |
| `_read` | Older underscored borrowing-coroutine spelling, found in library source. It is a distinct maturity tier from the standardized spelling. |
| `_modify` | Older underscored yielding mutable accessor used in standard collections and wrappers. |
| `borrow` | Introduced in Swift 6.4 for direct borrowing access. It suits projections whose storage dependency can be delivered without a post-yield continuation. |
| `mutate` | Introduced in Swift 6.4 for direct mutable access to backing storage. Use yielding access when the provider has deferred work. |
| `init` accessor | Initializes backing storage for a property that participates in definite initialization. It can translate between a public façade and private stored fields. |
| `@storageRestrictions` | Declares which stored variables an `init` accessor initializes or accesses. Initialization order remains observable to the definite-initialization analysis. |
| Writeback | Reconciliation after mutable access ends, for example storing a modified computed field into another representation. |
| Access path | Chain of projections from root to field. Every step can strengthen, materialize, or cut off the next access. |
| Overlapping `inout` | Two simultaneous exclusive accesses alias storage. Swift diagnoses or dynamically traps depending on proof available. |
| `swap(&a[i], &a[j])` | May overlap one array variable even at distinct indices. `swapAt` is the array’s operation expressing both indices under one access. |
| Static exclusivity | Compile-time proof or diagnostic for access that the compiler can see. |
| Dynamic exclusivity | Runtime tracking for access whose aliasing cannot be established statically. |
| Interior mutability | Mutation behind a reference or synchronization boundary. A `let` binding to the wrapper alone does not freeze referents. |

A noncopyable handle arena can expose `read<Output: ~Copyable>(_ key: Handle, _ use: (borrowing Value) -> Output) throws(LookupError) -> Output`. A mutating counterpart can temporarily take the payload, give exclusive mutable access and write it back. Extending the mutating body to `throws(E)` requires writeback on failure. Slot generation rejects keys after reuse, while arena identity rejects a key from another arena even if its slot and generation coincide. [SE-0176 exclusive access](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0176-enforce-exclusive-access-to-memory.md), [SE-0400 init accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0400-init-accessors.md)

## Allocation and collection architecture

Choose a representation by the actual topology of ownership and traversal. Multiple retained snapshots favor COW or persistent storage. Growable exclusive storage fits `UniqueArray`. Statically known extent fits `InlineArray`. The fixed runtime-extent `RigidArray` of SE-0527 is a distinct design with more limited public exposure. Each API has different constraints on index, element transport, contiguity and lifetime. A small view can retain a large base. A lazily traversed sequence can still allocate in its transforms. The cost model belongs to the whole path from owner to consumer. [Swift 6.4 memory and collection additions](https://www.swift.org/blog/swift-6.4-released/), [SE-0527 RigidArray and UniqueArray](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0527-rigidarray-uniquearray.md)

| Term | Contract and sharp edge |
| --- | --- |
| `Iterable` | Swift 6.4 borrowing iteration surface for modern owners and views. On Apple platforms its public interface is available in the OS 27 generation, with reparenting and lifetime support. A conformer can preserve both element ownership and typed `Failure`. |
| `BorrowingIteratorProtocol<Element, Failure>` | Supplies borrowed element projections. A consumer must account for validity across advancement or iterator destruction. |
| `ContiguousArray` | Contiguous native storage representation and predictable native element path, with a different bridging contract from `Array`. |
| `InlineArray` | Inline fixed-size storage whose extent is an integer generic argument. Copies can move the element payload itself. |
| `RigidArray` / `_RigidArray` | SE-0527 fixed runtime-extent owner for noncopyable elements. Xcode 27.3 exposes `_RigidArray` as internal in the standard-library interface. Public proposal syntax alone does not make it a supported public type on that SDK. |
| `UniqueArray` | Exclusive growable allocation for copyable or noncopyable elements. A growth can still reallocate and move elements. |
| `UniqueBox` | Unique heap object holding a value, including a move-only value, without shared-reference ARC semantics for the box. |
| `isKnownUniquelyReferenced` | Conditional query of strong uniqueness for COW implementation. A true result under aliased concurrent access does not license unsynchronized mutation. |
| `reserveCapacity` | Changes growth behavior without changing logical count. Cost can include allocation and movement before any append. |
| Geometric growth | Amortizes repeated append. A growth step can remain linear in current element count. |
| `withContiguousStorageIfAvailable` | Conditional contiguous storage access, scoped through a callback. The result indicates capability of the actual representation. |
| `UnsafeBufferPointer` | Borrowed pointer and count with externally upheld lifetime and initialization. Respect its scoped construction and optimization-dependent checking. |
| `withTemporaryAllocation` | Swift 6.4 scoped initialized scratch storage with automatic cleanup and safe access APIs. Storage strategy is implementation-dependent. |
| `ManagedBuffer` | Header plus tail-allocated elements in a custom ARC-managed class. The type owns initialization, deinitialization, and COW policy. |
| `Deque` | Swift Collections double-ended queue, with ring-buffer behavior suited to pushes and pops at both ends. |
| `Heap` | Swift Collections min-max heap for extremal access. Iteration through underlying storage does not imply sorted order. |
| `OrderedDictionary` | Hash-based lookup with stable insertion order and indexed positional access. |
| `TreeDictionary` | Persistent hash-tree value semantics from Swift Collections. Mutations can retain shared unchanged branches. |
| `RangeSet` | A union of disjoint ranges, preserving index-space semantics without enumerating covered elements. |

`Array` of a noncopyable resource used to drive custom ownership containers. `UniqueArray` and borrowing iteration can now represent that storage without making a class per resource or copying resources out of an array. The source-level shape still matters. A projection held across append can conflict with reallocation. A read-only span into a buffer across the code that consumes the owning buffer ties those paths together. Expose independent owned results to code that must outlive reallocation. [SE-0516 Iterable](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md), [SE-0517 UniqueBox](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0517-uniquebox.md), [SE-0524 temporary spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md), [Swift Collections](https://github.com/apple/swift-collections)

## Isolation and region transfer

Isolation belongs to callable types and conformances as well as values. An actor-isolated method can satisfy a protocol whose conformance is isolated to that actor. A nonisolated generic algorithm can use such a witness only when the constraints and isolation context permit it. A `Sendable` payload, a `SendableMetatype`, and the isolation of a witness table express separate obligations. The runtime can instantiate a generic specialization or an existential container whose members are still subject to their conformance’s actor. [SE-0470 isolated conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0470-isolated-conformances.md)

| Term | Contract and sharp edge |
| --- | --- |
| `nonisolated` | Callable independently of the enclosing actor. It cannot freely use mutable state owned by that actor. |
| `nonisolated(nonsending)` | An async operation stays on the caller’s isolation. Available where supported by the Swift 6.2 changes. |
| `NonisolatedNonsendingByDefault` | Upcoming feature changes the implied executor semantics of plain nonisolated async functions in the module. |
| `@concurrent` | Explicitly runs an async function away from an actor on the generic executor. Actor-bound parameters and results need a legal boundary crossing. |
| `isolated actor: A` | Borrows one actor’s isolation into a function. That function can perform synchronous isolated operations on it once entered. |
| `#isolation` | Expression representing the caller’s isolation for APIs that accept `(any Actor)?` with an isolated parameter. |
| `@isolated(any)` | Function value carries runtime isolation information with the closure. Its type records that isolation can vary per value. |
| Global actor–isolated conformance | `T: @MainActor P` isolates use of the conformance, independently of operations on `T` that have other isolation. |
| `InferIsolatedConformances` | Upcoming feature infers isolation in eligible conformance contexts. Explicit signatures keep public intent stable across target settings. |
| `SendableMetatype` | Constraint concerning whether the metatype and conformance use can cross isolation under Swift’s rules. Related by implication to `Sendable`, with a different subject. |
| Isolation region | Compiler abstraction groups values that can alias or share non-sendable state, then reasons about connection and transfer. |
| Disconnected region | A region provably disconnected from actor/global state and subsequent caller use. It can be sent even when its contents are non-`Sendable`. |
| `sending` parameter or result | Requires isolation-safe transfer. Using an alias after transfer can invalidate the very same transfer. |
| `@unchecked Sendable` | Lifts the compiler-verified audit to a programmer assertion. Synchronizing all access paths is part of its correctness. |
| `nonisolated(unsafe)` | Opts a declaration out of isolation enforcement. It neither establishes thread safety nor changes the storage’s semantics. |
| `@preconcurrency` import | Migration accommodation for older API annotations. It does not change where callbacks actually execute. |
| Actor reentrancy | Other actor jobs may run when a method suspends. Any pre-suspension fact that mutable actor state can invalidate needs reconciliation at commit. |
| Executor hopping | Resumption on required executor rather than an invariant OS thread across suspension. |
| Actor inheritance of isolation | A child closure may inherit lexical actor context where API attributes support that. Structured lifetime, task-local inheritance, and executor preference are separate rules. |

A reentrant cache assigns separate authority to read a running task’s result and to publish it. The reservation identifies the generation of one key without counters or synchronized clocks. The actor’s dictionary holds the current generation. Across `await`, the caller retains its own reservation and can commit only if it is still current.

```swift
actor SingleFlight<Key: Hashable & Sendable, Value: Sendable, Failure: Error> {
    private final class Reservation: Sendable {}
    private typealias Outcome = Result<Value, Failure>
    private typealias Work = Task<Outcome, Never>

    private enum Entry {
        case pending(Reservation, Work)
        case present(Value)
    }

    private var entries: [Key: Entry] = [:]
    private let load: @Sendable (Key) async throws(Failure) -> Value

    init(load: @escaping @Sendable (Key) async throws(Failure) -> Value) {
        self.load = load
    }

    func read(_ key: Key) async throws(Failure) -> Value {
        switch entries[key] {
        case .present(let value)?: return value
        case .pending(let reservation, let work)?:
            return try await resolve(key, reservation: reservation, work: work)
        case nil:
            let reservation = Reservation()
            let work = Task { [load] in
                await Result(catching: { () async throws(Failure) -> Value in try await load(key) })
            }
            entries[key] = .pending(reservation, work)
            return try await resolve(key, reservation: reservation, work: work)
        }
    }

    func invalidate(_ key: Key) { entries[key] = nil }

    private func resolve(_ key: Key, reservation: Reservation, work: Work) async throws(Failure) -> Value {
        let outcome = await work.value
        switch entries[key] {
        case .pending(let current, _)? where current === reservation:
            entries[key] = try? outcome.map(Entry.present).get()
        default: ()
        }
        return try outcome.get()
    }
}
```

`read(A)` creates `T1`. A parallel read joins `T1` while its reservation remains current. Invalidation removes that entry, and the next read creates `T2`. `T1` can still deliver its own outcome to existing waiters, while its reservation fails the commit pattern. A `T2` failure leaves the key absent for retry and preserves the typed failure for every joined waiter. The publication path projects success to an optional entry. The return path observes the original outcome. This policy deliberately gives the entry and its waiters independent lifetimes. Cancelling the shared work on invalidation or tracking per-waiter cancellation changes that policy and requires a distinct terminal outcome or waiter count. [SE-0306 actors and reentrancy](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md), [SE-0414 region-based isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md), [SE-0430 `sending`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md), [SE-0461 async isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md)

## Cancellation, registration, and time

An async bridge has at least four independently arriving events: installation of a continuation, successful registration of the foreign request, completion, and cancellation. Completion can happen synchronously inside registration. Cancellation can happen before the closure begins. A synchronous registration callback may cause an earlier completion to race the return of its cancellation token. A one-shot bridge therefore needs a state machine rather than a `Bool`. Resume outside the critical section after atomically extracting the sole resumption right. Keep a terminal result if no waiter exists. When a token arrives after cancellation, release or cancel it exactly once. Duplicate callback policy depends on the foreign API. [SE-0300 continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0300-continuation.md), [SE-0528 noncopyable continuation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md), [SE-0564 split continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md)

| Term | Contract and sharp edge |
| --- | --- |
| `async let` | Fixed structured children. Unused children are cancelled and joined when their scope exits. |
| `withTaskGroup` | Dynamic structured children whose scope waits for all children. Iteration yields completion order. |
| `withThrowingTaskGroup` | A child error becomes visible when its result is consumed. Propagation out of the body cancels outstanding work before joining. |
| `addTaskUnlessCancelled` | Avoids spawning a new child when the group is already cancelled. Child cooperation still controls completion latency. |
| Discarding task group | Usually preferable when children contribute only effects and the caller does not need a result queue. Throwing variants have distinct error propagation behavior. |
| `Task { … }` | Unstructured handle with context inheritance supplied by its initializer. Outliving the lexical block is possible. |
| `Task.detached` | Creates independent unstructured work without the usual inherited actor context or task-local values. |
| `Task.immediate` | Swift 6.2 task initializer begins synchronously in the caller context as permitted by isolation, potentially running effects before its handle is returned. |
| `withTaskCancellationHandler` | Cancellation callback can run before or concurrently with operation. Its synchronous body cannot await an actor round trip before recording cancellation. |
| `withTaskCancellationShield` | Scoped masking of cancellation in Swift 6.4, useful for required cleanup. End of shield restores normal cancellation observation. |
| Async `defer` | Swift 6.4 allows deferred suspension. Enclosing scope waits for completion of cleanup and cancellation remains its own policy. |
| `CheckedContinuation` | Dynamically diagnoses invalid continuation use. Type checking alone does not resolve competing completion and cancellation. |
| `Continuation<Value, Failure>` | Swift 6.4 noncopyable, typed continuation represents a single-use resumption capability. Synchronizing competing events is still required. |
| `ContinuationWaiter` | Swift 6.5 branch split wait capability. Cancellation can be installed on the waiter after registration, so the handler can address the actual registration. |
| `resumeSynchronously` | Swift 6.5 branch resumption can offer the current serial executor to the resumed task. A matching execution context can inline work, changing reentrancy assumptions. |
| `ContinuousClock` | Monotonic passage including system suspension. Choose it for physical elapsed time and deadlines intended to expire while suspended. |
| `SuspendingClock` | Monotonic passage that pauses while the machine is asleep. Use when sleeping time should not consume the budget. |
| `Clock.Instant` | Type-specific instant, compared and advanced using its own clock and duration relation. |
| Absolute deadline | One instant consuming a shared budget across retries and nested phases. Relative timeouts recreated per phase can extend the total. |
| `withTaskCancellationScope` | Swift 6.5 branch cancellation local to a nested scope without the separate task identity of a child. |
| `withDeadline(in:)` | Swift 6.5 branch deadline cancels its scope. A nested nearer deadline wins. An operation still has to cooperate. |
| Priority escalation | Scheduling hint that can propagate to dependencies. Swift 6.5 branch installs an initial escalation callback to close the observe/register race. |

A race between a request and a timer has two outcomes and one resource lifetime. Suppose the timer wins at 50 ms and invokes `group.cancelAll()`. If the request is waiting on a continuation that neither cancellation nor completion resumes, the group cannot return. If a runnable loop ignores cancellation, the scope still joins it. A race that needs bounded caller latency must have cancellable underlying work or deliberately move its lifetime outside the scope with explicit retention, late-result disposition, and cleanup. `.cancelAll()` is a signal, and `await` of scope completion is the join. [SE-0472 immediate task start](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0472-task-start-synchronously-on-caller-context.md), [SE-0493 async `defer`](https://www.swift.org/blog/swift-6.4-released/), [SE-0504 cancellation shields](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md), [6.5 branch changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

## Async streams and executors

A stream carries its delivery contract independently of which actor runs the consumer. A notification observer with dropping semantics, a work queue with backpressure, and a replayable state stream need different types or configuration. If one upstream value races a consumer cancellation, define whether that item remains deliverable, becomes dropped, or transfers to another consumer. `AsyncStream` wrapping synchronous callbacks does not suspend a synchronous `yield`. `AsyncChannel.send` supplies a suspending operation where producer code can participate in backpressure. [Swift Async Algorithms](https://github.com/apple/swift-async-algorithms), [SE-0314 AsyncStream](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0314-async-stream.md), [Swift AsyncStream source](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/Concurrency/AsyncStream.swift)

| Term | Contract and sharp edge |
| --- | --- |
| `AsyncSequence<Element, Failure>` | Pull-based suspension at the iterator. Sequence construction and iteration need distinct lifetime and isolation contracts. |
| `next(isolation:)` | Iterator admits caller isolation through the Swift 6 async-iteration design. This matters for non-sendable iterators crossing suspension. |
| `AsyncStream` / `AsyncThrowingStream` | Callback-adaptable production using a continuation and queue policy. Multiple consumers do not imply broadcast. |
| `YieldResult` | Reports enqueuing, dropping, or termination. Discarding it can erase demand or shutdown behavior. |
| `onTermination` | Upstream unregister/cleanup hook. Design it for the actual call context and relationship to producer completion or consumer cancellation. |
| `AsyncChannel` | Third-party-package primitive in Swift Async Algorithms. Sender suspension models consumer demand. |
| Broadcast | Independent subscriptions with per-subscriber cursors or buffering. Determine retention under a permanently slow consumer. |
| `SerialExecutor` | Enqueue interface for mutually exclusive actor jobs and current-context reasoning. An executor can serialize without pinning to one physical thread. |
| `UnownedSerialExecutor` | Runtime executor reference that does not retain its owner. An actor must ensure executor lifetime. |
| `TaskExecutor` | Scheduling resource used as an executor preference for work eligible for that preference. Actor isolation can still require its own executor. |
| `ExecutorJob` | Owned scheduled job value. The executor must honor its single execution and lifetime contracts. |
| `assumeIsolated` | Runtime assertion or context-based synchronous bridge into existing isolation, as allowed by the declaration. It performs no actor hop. |
| `SerialExecutor.checkIsolated` / `isIsolatingCurrentContext` | Custom executor participation in runtime isolation agreement. Correctness depends on actual context and target runtime support. |
| Cooperative executor | Runtime expects tasks to yield through suspension rather than synchronously blocking worker threads on work that needs those workers. |
| `Mutex<Value>` | Synchronous exclusive protection for a value over a lexical callback. A suspension cannot hold this lock across unrelated work. |
| `Atomic<Value>` | Individual atomic operations with explicit memory-ordering APIs. A relation spanning multiple independent atomic locations still needs a synchronization design. |
| Acquire/release | Inter-thread visibility establishes a happens-before relationship when paired according to atomic rules. Individually atomic relaxed operations do not establish that ordering. |

On a bounded callback feed, dropping `finished` behind data may strand a state machine. Distinguish a terminal signal carried by `finish()` from application-level end markers carried as elements. A relay that serves each observer at its own pace can store a monotonically increasing ordinal and use one cursor per observer. To bound memory when a consumer falls irrecoverably behind, define its resubscription point or error and specify when producers release the evicted elements. [SE-0353 constrained existential types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0353-constrained-existential-types.md), [SE-0433 synchronous mutual exclusion](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md), [SE-0471 custom serial executor isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0471-SerialExecutor-isIsolated.md)

## Constraint solving, SIL, and resilience
Swift generic compilation keeps type information in two places. A generic signature records canonical parameters and requirements, and the compiled function can receive metadata and witnesses to execute with an unknown concrete instantiation. Specialization substitutes concrete types and can remove witness calls, boxes, and generic value operations when implementations are visible. A protocol-oriented interface is therefore neither a promise of monomorphization nor a promise of dynamic dispatch on every use. The difference between logical erasure and physical allocation is similarly important. A native value existential can store a small value inline in its buffer. Larger or more strongly aligned values may require separate storage on the ABI in question. [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf), [Swift ABI metadata](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeMetadata.rst), [Swift ABI layout](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeLayout.rst)

| Term | Contract and sharp edge |
| --- | --- |
| Constraint locator | Solver trail identifying the subexpression or relation that produced a constraint. Diagnostics can identify a failed overload far from the source of ambiguity. |
| Overload disjunction | A choice among candidate declarations. Contextual type and earlier unambiguous operations can narrow it before the solver explores combinations. |
| Generic signature | Canonical description of parameters and requirements, including conformance, superclass, same-type and related constraints. |
| Requirement Machine | Swift compiler’s rewrite-system infrastructure for generic requirements, normal forms, and implications. |
| Archetype | Compiler representation for an abstract type constrained by a generic context. Opened existential archetypes have identity local to the opening. |
| Substitution map | Relates generic parameters and conformance requirements to actual substituted types and evidence. |
| Conformance descriptor | Runtime record describing a type–protocol conformance and conditional requirements. Distinct from the witness table instantiated for use. |
| Protocol witness table | Entries supplying implementations and associated type evidence for the required protocol operations. |
| Value witness table | Representation support for operations such as size, alignment, copying, moving and destruction. These witnesses can remain dynamic in unspecialized code. |
| Type metadata accessor | Runtime entry point for canonical type metadata, including generic instantiation. |
| Reabstraction thunk | Adapter between function representations and abstraction levels, such as a concrete call ABI and an abstract generic one. |
| `witness_method` | SIL instruction that obtains a protocol witness function under its conformance. |
| `open_existential_addr` / `open_existential_ref` | SIL operations giving local abstract identity to erased storage or a reference so it can feed a generic operation. |
| `partial_apply` | Captures part of a function’s argument set as a closure, potentially requiring an escaping context. |
| `begin_access` / `end_access` | SIL boundaries for formal storage access and exclusivity. |
| `begin_apply` / `end_apply` | Coroutine use, including yielded accessor projections controlled by the caller. |
| Ownership SSA / OSSA | SIL form assigning ownership invariants to value uses. Lifetime-ending operations must balance liveness on reachable paths. |
| `begin_borrow` / `end_borrow` | Delimit SIL borrow scope. Projections from it can extend the set of derived uses constraining the end. |
| `copy_value` / `destroy_value` | SIL ownership operations that optimization can eliminate or lower to representation-specific work. |
| `mark_dependence` | SIL expresses a use or lifetime dependency between an address or value and its source. |
| Loadable vs address-only | SIL represents some values directly and others through addresses because layout or abstraction requires it. Optimization can change what becomes known. |
| Mandatory passes | Enforce key source-language invariants and produce canonical SIL independently of the performance optimization level. |
| IRGen | Lowers SIL to LLVM IR and implements call conventions, metadata, and runtime entry points. |
| Devirtualization | Replaces dynamic witness or vtable calls with known implementations when identity and visibility make it legal. |
| `@specialized(where T == Int)` | Swift 6.3 pre-specializes an eligible generic declaration with concrete substitutions. Its generic entry dispatches to the specialization when types match. Overload resolution remains the one used in the generic body. [SE-0460](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md) |
| `@export(implementation)` | Swift 6.3 exports the implementation for client optimization in ABI-stable libraries. Old clients can retain already compiled behavior. |
| `@inlinable` | Publishes a body for use across module optimization boundaries, constraining referenced implementation symbols. |
| `@usableFromInline` | Marks internal support ABI-visible to exported bodies without normal public source access. |
| `@inline(always)` | Swift 6.3 strengthened direct-call inlining control. Larger duplicated hot subgraphs can regress instruction footprint. |
| `@frozen` | Exposes value layout or enum case set across a resilience boundary. Later layout or case changes can break binary compatibility. |
| Resilient field offset | A client accesses layout through runtime information when the type can evolve. |
| `.swiftinterface` | Textual module interface for module stability. Compatibility still depends on client SDK, features, and referenced modules. |
| `.swiftmodule` | Serialized compiler representation. Its format is toolchain-sensitive and distinct from language ABI compatibility. |
| `-enable-library-evolution` | Produces resilient library ABI where applicable. It affects code generation and changes what stored layout clients may assume. |

A core generic image kernel may accept a policy conformer whose requirement chooses radius and stencil. Switching through an enum for every pixel keeps a branch in the hot body unless the optimizer hoists it. Switching once at dispatch and instantiating a concrete generic policy makes the branch occur before traversal. A resilient binary can preserve generic fallback and publish specializations for measured hot types. Code size grows with the number of public specializations and policy cross-products. If two axes are cheap runtime scalars, make them scalar values under one static storage family. Use types for concrete properties that enable meaningful elimination, such as fixed layout or distinct vector widths. Treat optimized SIL as evidence of the chosen build, since visibility, resilience and representation can all change that result. [Swift SIL](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), [Ownership SSA](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md), [Swift library evolution](https://www.swift.org/blog/library-evolution/), [Swift 6.3 optimization attributes](https://www.swift.org/blog/swift-6.3-released/)

## ARC and foreign ABI

At a C entry point the ABI needs a concrete symbol and concrete representations. A high-level Swift API can still retain typed effects, ownership stages, and actor isolation on its side of the adapter. An opaque handle with a retained object behind it needs an explicit protocol distinguishing borrowed uses from one consuming close. A callback holding that handle can outlast close if registration is still live. Its reclaim path must wait for completion, unregister, or transfer a separate retain. ARC delays object destruction until references end, while orderly shutdown controls when an external resource stops bringing work back into the process. [Swift ARC](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/automaticreferencecounting/), [Swift 6.3 C interoperability](https://www.swift.org/blog/swift-6.3-released/)

| Term | Contract and sharp edge |
| --- | --- |
| `unowned(unsafe)` | Removes the runtime lifetime protection of safe unowned access. |
| Capture list | Evaluates capture expressions at closure creation. Capturing a value snapshot and referring to mutable local storage lead to different behavior. |
| `withExtendedLifetime` | Extends a value’s lexical/use lifetime through the scoped operation, or until a point where required. It transfers no ownership to an external async caller. |
| `Unmanaged.passRetained` | Produces an unmanaged reference with an explicit +1 obligation. A receiver must balance it exactly once. |
| `takeRetainedValue()` | Imports that +1 into ordinary managed ownership. It is incorrect for a borrowed +0 pointer. |
| `takeUnretainedValue()` | Accesses an unmanaged object without consuming a +1. The external owner must still keep it alive. |
| `deinit` | Lifetime-end hook. External cleanup with an async acknowledgement needs a separate explicit lifetime operation. |
| `MemoryLayout<T>.size` / `stride` / `alignment` | Value bytes, array-element spacing, and placement alignment. A Swift memory image need not be a stable C or wire record. |
| `@convention(c)` | C-callable function representation rather than arbitrary capturing Swift closure state. Use explicit context pointers where APIs provide them. |
| `@c` | Swift 6.3 public C exposure for eligible functions and enums, with optional C symbol naming. |
| `@c @implementation` | Swift checks a definition against an imported C declaration. The header can remain the canonical foreign ABI entry. |
| `@_cdecl` | Older underscored C entry spelling seen in codebases predating `@c`. Its provenance differs from a supported spelling. |
| `NSError` bridging | Converts to an Objective-C error boundary. Preserve an explicit domain, code, and reason when clients recover on structured failure. |
| Clang module map | Declares how C-family headers are organized for import. Source visibility follows the module and header structure. |
| API notes | Out-of-line importer metadata can refine names, nullability, and other import behavior without editing vendor headers. |
| `CF_RETURNS_RETAINED` | Signals CF ownership convention to importer and ARC integration. Match release behavior to that convention. |
| `SWIFT_SHARED_REFERENCE` | C++ importer can represent annotated reference-counted objects as Swift references under configured retain/release functions. |
| `SWIFT_REFCOUNTED_PTR` | Xcode 27’s C++ importer can bridge supported custom smart-pointer types for intrusive references. Check the new shape in the installed compiler. |
| `__counted_by` / `__noescape` | C/C++ annotations can turn pointer/count or span parameters into safe Swift span overloads under supported importer configurations. |
| `__lifetimebound` | Expresses a dependency of a returned C++ view. Xcode 27 still gates some generated return-side wrappers under `SafeInteropWrappers`. |
| C++ exception boundary | Swift cannot catch a C++ exception propagated through the Swift call boundary. Catch inside C++ and map to a defined status or data representation. |
| `.interoperabilityMode(.Cxx)` | SwiftPM target opt-in to C++ import. The dependent source and C++ standard library must be compatible with that mode. |
| Embedded Swift | Experimental compilation mode with less runtime metadata and an ABI distinct from full Swift. Swift 6.4 expanded existentials and error handling in the supported subset. |
| Swift SDK for Android | Official SDK as of 6.3. Target Swift libraries, Java interop, and Android platform APIs still have independent availability. |
| Swift SDK for Wasm | Swift.org distributes the SDK. Browser JS interop through JavaScriptKit, WASI support and native Foundation behavior are separate capabilities. |

Foreign lifetime annotations replace a family of handwritten unsafe adapters with generated language-level views. A pointer/count pair annotated `__counted_by` can connect length to a specific pointer. `__noescape` narrows the callee retention contract. A returned view with `__lifetimebound` requires an identified input whose lifetime survives the view. Importer support for one relation does not establish support for the inverse or for arbitrary templates. Xcode 27 release notes explicitly distinguish accepted annotated parameters from experimental returned-span wrappers. A stable C façade is particularly effective where the foreign API needs generic Swift behavior internally, since opaque pointers and stable C tags can isolate representation evolution across languages. [Swift C++ interop](https://www.swift.org/documentation/cxx-interop/), [C++ interop capability matrix](https://www.swift.org/documentation/cxx-interop/status/), [Xcode 27 C++ release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes), [Embedded Swift ABI](https://docs.swift.org/main/documentation/embeddedswift/abi/), [Swift 6.4 platforms](https://www.swift.org/blog/swift-6.4-released/)

## Toolchains and availability

As of December 19, 2026, Swift 6.4.4 is the latest stable patch release documented by Swift.org. Xcode 27.3 includes Swift 6.4.4. A branch snapshot can type-check a newer language feature while an embedded SwiftPM still requires an older manifest dialect. [Swift 6.4.4 announcement](https://forums.swift.org/t/announcing-swift-6-4-4/91745), [Swift 6.5 release process](https://forums.swift.org/t/swift-6-5-release-process/90442)

| Term | Contract and consequence |
| --- | --- |
| `swift-tools-version` | Selects the manifest API, minimum SwiftPM toolset and package defaults. It neither upgrades the host manifest loader nor sets OS availability. |
| `-swift-version 6` | Selects language-mode semantics for a compilation. It is an integer generation mode. A Swift 6.5 compiler can use Swift 5 or Swift 6 language mode. |
| `.swiftLanguageMode(.v6)` | Sets one target’s language mode through SwiftPM. Package defaults can differ from neighboring targets. |
| `#if compiler(>=6.5)` | Selects according to compiler generation. Useful for syntax the older compiler cannot parse in the inactive branch. |
| `#if swift(>=6)` | Tests the active language version, independently of compiler selection. |
| `#if hasFeature(Feature)` | Tests whether a specified language feature is enabled for the current compilation. A feature identifier is part of its spelling. |
| `#if canImport(Module)` | Tests whether a module can be imported in this compilation. It does not establish availability of a particular member or runtime service. |
| `#if os(macOS)` | Compiles target-OS-specific source. In a cross-build the target controls this conditional. |
| `#if targetEnvironment(simulator)` | Selects a target environment that can share base OS names with physical targets. |
| `@available(macOS 27, *)` | Limits the declaration’s use to a deployment context compatible with the named OS version. |
| `if #available(macOS 27, *)` | Performs an OS runtime query and supplies a refined context to the true branch. |
| Deployment target | Link/load and API minimum distinct from the installed SDK version. A new SDK still exposes declarations whose use needs an availability context. |
| Swift SDK bundle | Supplies cross-compilation target artifacts, sysroot settings, and compatible toolchain information. The host compiler still runs on the build machine. |
| `.enableUpcomingFeature` / `-enable-upcoming-feature` | Opts a target into a source-affecting language rule earmarked for a future mode, while clients and dependencies can remain in other modes. |
| `.enableExperimentalFeature` / `-enable-experimental-feature` | Enables an implementation feature under development. Stable compiler distribution alone does not promise shipping or source stability for this flag. |
| `.defaultIsolation(MainActor.self)` | Chooses target-level default isolation inference. A separately compiled target may infer differently from the same source. |
| `-strict-concurrency=complete` | Opts in to full concurrency diagnostics where applicable in a migration context. Swift 6 mode enforces full concurrency checking. |
| `.strictMemorySafety()` / `-strict-memory-safety` | Enables Swift’s memory-safety diagnostics, which concern use of memory-unsafe declarations and constructs. Data-race safety is a separate analysis. |
| `swiftly install 6.5.x-snapshot` | Selects an available release-branch snapshot. Reproduce by full dated build and target. |
| `swiftly install main-snapshot` | Selects a development snapshot of `main`, which can contain work absent from the 6.5 release branch. |
| Swift Build | Swift 6.4 makes it the SwiftPM default. SwiftPM package description and executable compiler still remain separate surfaces. |

Read Evolution’s status, release-branch changelog, and package or SDK availability together. An accepted design can be unimplemented or staged behind a flag. A `main` entry can miss a release branch. The public Apple interface may require deployment newer than the build host. A locally callable underscored declaration can disappear or change independently of published Evolution status. [Swift installs and snapshots](https://www.swift.org/install/macos/), [Swift Evolution](https://www.swift.org/swift-evolution/), [6.5 release-branch changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md), [Swift 6.4 release notes](https://www.swift.org/blog/swift-6.4-released/)

## Evolution frontier

The stable line is 6.4.4. The 6.5 release branch and `main` publish separate development snapshots. Here **branch** means named in the 6.5 release-branch changelog or recorded as implemented for 6.5 by the proposal. **Accepted** describes the language decision even when implementation, deployment or enablement is still unsettled. A nightly compiler’s parsed syntax, standard-library interface, and target runtime must each provide the needed support. [Swift 6.4.4](https://forums.swift.org/t/announcing-swift-6-4-4/91745), [Development snapshots](https://www.swift.org/install/macos/), [6.5 branch changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

| Term | Maturity and consequence |
| --- | --- |
| File defaults | 6.5 branch, SE-0478. `default @MainActor`, `default nonisolated`, `default @available(...)`, and `default @diagnose(...)` apply to top-level declarations in a file before more specific declaration annotations. Earlier implementation used `DefaultIsolationPerFile`. [SE-0478](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0478-default-isolation-typealias.md) |
| Singleton borrowed span | 6.5 branch, `Span(ofOne:)`, `MutableSpan(ofOne:)`, `RawSpan(bytesOf:)`, `MutableRawSpan(bytesOf:)`. Lend one existing value in place, including a noncopyable element for the typed span. [SE-0551](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0551-span-of-one.md) |
| `MutableSpan.updateAll(copying:)` | 6.5 branch. Source and destination counts must match exactly. The operation replaces already initialized elements. [SE-0558](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md) |
| `MutableSpan.updateSubrange(_:moving:)` | 6.5 branch. Transfer initialized elements from an `OutputSpan`, supporting move-only elements instead of invoking copy semantics. [SE-0558](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md) |
| `updateElements(startingAt:copyingAll:)` | 6.5 branch. Apposes several input regions into initialized destination storage by maintaining a write index. Read the `Iterable` version’s progress and failure contracts when partial progress matters. [SE-0558](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md) |
| `InlineArray: Hashable` | 6.5 branch, conditional conformance where elements satisfy the necessary protocols. Static count remains part of the type. [SE-0543](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md) |
| `Hasher.combine(bytes: RawSpan)` | 6.5 branch, scoped byte input for hashing. Swift `Hasher` still serves in-process hashed collections and its output is unsuitable as a persistent interchange identifier. [SE-0557](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0557-hasher-rawspan-primitive.md) |
| Borrowed subscript parameter | 6.5 branch, `subscript(handle: borrowing Resource) -> Value` extends ownership parameters to subscripts. An access pathway can borrow a noncopyable addressing capability at both get and set. [SE-0562](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0562-subscript-ownership-parameters.md) |
| `BorrowingIterator.skip(by: &remaining)` | Accepted with modifications, SE-0555. Reports residual distance after partial advancement, including a throwing advance. [SE-0555](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0555-iterable-inout-skip.md) |
| `Disconnected<Value>` | Accepted, SE-0538. Gives isolation-region disconnection a durable owned representation for storage and subsequent `sending` transfer of non-`Sendable` values, rather than retroactively transferring already aliased state. [SE-0538](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0538-disconnected.md) |
| Consuming or mutating `deinit` | Accepted, SE-0544. Affects which owned fields can move or mutate while releasing a noncopyable value. Determine support from actual compiler implementation. [SE-0544](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md) |
| Noncopyable dynamic casting | Accepted, SE-0572. Ownership-aware conditional casts can borrow the scrutinee or consume on selected control-flow paths, instead of requiring a speculative copy. [SE-0572](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0572-dynamic-casting-of-noncopyable-values.md) |
| Generic result-builder inference | Accepted, SE-0566. Allows generic builder arguments to derive from contextual/component information where the proposal’s inference rules permit. [SE-0566](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0566-infer-result-builder-generics.md) |
| Relaxed floating-point operators | Accepted with modifications, SE-0567. Local operator spellings such as `&+` and `&*` permit reassociation and fused multiply-add formation on floating-point operands under their proposed rules. Reproducibility depends on which expression uses them. [SE-0567](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0567-relaxed-floating-point-operators.md) |
| Integer literal expressions | Accepted, SE-0531, implemented under `LiteralExpressions` on applicable toolchains. Compiler-foldable integer grammar covers selected contexts such as enum raw values and `@section` initializers. It is narrower than arbitrary Swift evaluation. [SE-0531](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0531-literal-expressions.md) |
| `@once` / `@callable(once)` | SE-0571 proposal. A consuming callable can guarantee at most one invocation. Exactly-once additionally requires consumption on every path. This would change which uniquely owned or transferable captures can be expressed. [SE-0571](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0571-called-once-functions.md) |
| `MutableCell` | SE-0556 proposal. A thin interior-mutation primitive can expose mutable storage through a borrowing receiver, shifting rather than erasing the obligation for exclusivity and synchronization. [SE-0556](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md) |
| C arrays as `InlineArray` | SE-0573 under review. The proposal names upcoming feature `ImportInlineArrays`. Opt-in and a sufficiently high deployment target govern import to a homogeneous inline array instead of a tuple. Foreign ABI representation eligibility remains separate. [SE-0573](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0573-import-inline-arrays.md) |
| Synchronous cancellation/escalation handlers | SE-0574 under review. Synchronous handler overloads would make foreign blocking calls participate when invoked under a current task, without inventing an artificial async entry point for the foreign API. [SE-0574](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0574-sync-cancellation-escalation-handlers.md) |
| `Task` identity | Accepted, SE-0553. Exposes a task’s identity without making a result-bearing `Task<Success, Failure>` its universal identifier. [SE-0553](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0553-task-identity.md) |
| SwiftPM default target settings | 6.5 branch, SE-0540. Package authors can supply default settings across relevant targets, centralizing target policy while preserving per-target overrides as specified. [SE-0540](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0540-default-target-settings.md) |
| Flexible C interop for packages | 6.5 branch, SE-0541. SwiftPM formalizes generated C header exposure for supported target relationships. Treat language-level C export and package graph integration separately. [SE-0541](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0541-flexible-swift-c-interoperability-for-packages.md) |
| Build-configuration target dependencies | Accepted, SE-0560, targets newer PackageDescription. A debug-only dependency changes the build graph, independently of dead-code elimination in source. [SE-0560](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0560-swiftpm-build-configuration-conditional-target-dependencies.md) |
| Compiler caching in SwiftPM | Implemented for 6.5, SE-0547. Content-addressed compilation is a SwiftPM build option with specific backend/toolchain requirements. [SE-0547](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0547-swiftpm-compilation-caching.md) |
| Deployment target compile-time conditional | SE-0554 rejected. Runtime `#available`, `@available`, and compile-time OS or compiler conditionals remain different controls. [SE-0554](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0554-deployment-target-conditional-compilation.md) |
| `reasync` macros | SE-0533 rejected. An API cannot assume that generic async effect polymorphism is provided by that proposal. Use the shipped overload or effect model appropriate to the operation. [SE-0533](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0533-reasync-macros.md) |

The highest-leverage changes compose. `InlineArray` fixes extent, `Span(ofOne:)` lends existing storage without introducing a fake owner, a borrowing subscript accepts a move-only capability, and `updateSubrange(_:moving:)` transfers owned elements. An in-place staging layer can therefore separate storage shape, access scope, and data movement into distinct contracts. Equally, split continuations and nested cancellation scopes remove different incidental kinds of state from a bridge. The former binds cancellation to registration timing and the latter scopes propagation without creating a separate child identity. Neither changes the foreign system’s requirement to acknowledge cancellation or guarantee a terminal result.

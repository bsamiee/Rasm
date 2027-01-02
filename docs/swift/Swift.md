# [SWIFT]

The stable toolchain is Swift 6.4.4 as of December 19, 2026. Swift 6.5 is a release branch with development snapshots. The `main` branch has its own snapshots and can enable a feature before the release branch does. Compiler support, feature enablement, a public SDK declaration, and a deployable runtime are separate facts. Statuses below identify the source that establishes each one. [Swift 6.4.4 announcement](https://forums.swift.org/t/announcing-swift-6-4-4/91745), [Swift 6.5 release process](https://forums.swift.org/t/swift-6-5-release-process/90442), [Swift.org toolchains](https://www.swift.org/install/macos/)

## [01]-[EXPRESSIONS]

Match a value once when its cases carry different data or permit different work. Use a set for independently selectable fields. Preserve the order and number of reads and the failure that stops them. Use [Functional Swift](../functional/Swift.md#03-branching) for the expression each result takes.

For a dictionary of readers, `readers.mapKeyedValues { key, read in inputs[key].map(read) }` keeps every key and marks missing inputs with `nil`. Use `compactMapKeyedValues` with the same closure to omit them. [Keyed transforms](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Dictionary.swift#L976-L991), [Omitting keys](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Dictionary.swift#L1052-L1068)

A layered cache distinguishes an unanswered lookup from a known absence. Search layers in priority order and load only when every layer lacks the key.

```swift
import Algorithms

func lookup<Key: Hashable, Value, Failure: Error>(
    _ key: Key, in layers: some Sequence<[Key: Value?]>,
    load: (Key) async throws(Failure) -> Value?
) async throws(Failure) -> Value? {
    let cached: Value?? = layers.firstNonNil { $0[key] }
    return switch cached {
    case let answer?: answer
    case nil: try await load(key)
    }
}
```

`firstNonNil` stops at the first present key, including `.some(nil)`. `let answer?` unwraps just the outer optional. Store a negative answer with `layer.updateValue(nil, forKey: key)`. `layer[key] = nil` removes the key. [Swift Algorithms search](https://github.com/apple/swift-algorithms/blob/87e50f483c54e6efd60e885f7f5aa946cee68023/Sources/Algorithms/FirstNonNil.swift#L34-L43), [Dictionary subscript](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Dictionary.swift#L817-L853)

An event carries the identity of its producer. The transition owns both state and permission to start work. Its caller supplies a fresh Foundation `UUID` for each request. A vacant slot can grant one start, a matching completion can publish its value, and an absent result releases the slot.

```swift
enum Load<Value> { case request(UUID), completion(UUID, Value?), invalidate }
enum Slot<Value> {
    case vacant, pending(UUID), ready(Value)

    func applying(_ event: Load<Value>) -> (next: Self, start: UUID?) {
        switch (self, event) {
        case (.vacant, .request(let id)): (.pending(id), id)
        case (.pending(let current), .completion(let id, let value)) where current == id:
            (value.map(Self.ready) ?? .vacant, nil)
        case (_, .invalidate): (.vacant, nil)
        case (.pending, .request), (.ready, .request), (_, .completion): (self, nil)
        }
    }
}
```

Swift evaluates the entire subject tuple before matching. Keep a conditional read and its `try` or `await` inside the arm that needs it. Each `where` applies to one pattern after its bindings. A stale completion reaches the last arm. Adding an event requires a new decision. `applying` answers every pair of state and event, so its caller stores `next` without a test and receives the work as a value. A condition at the call repeats a decision the arm already made. Return a list when one event starts several operations, as [`Phase.next`](../functional/Swift.md#03-branching) does.

A `switch` expression can initialize, assign or return a value and serve as the operand of `throw`. Bind its result before passing it as an argument. Each arm yields one expression or terminates by throwing or calling a `Never` function. A contextual result type gives cases like `.vacant` their type. Optional patterns such as `let revision?` bind a present value. Case patterns also lift over optional subjects. For imported resilient enums, `@unknown default` handles future cases and still diagnoses missing known cases. [SE-0380 switch expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0380-if-switch-expressions.md), [Pattern grammar](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/patterns/), [SE-0192 non-exhaustive enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0192-non-exhaustive-enums.md)

Replaying events discovers the phase at runtime. In a statically staged API, `extension Batch where Stage == Collecting` can be the sole owner of `consuming func finish() -> Batch<Sealed>`. The type parameter withdraws the old operations from the returned value. A noncopyable owner also prevents retaining an independent copy of the old state. `Handle<Kind>` can rule out the wrong family of resources. Two arenas of the same kind still require an owner identity, and reuse within one arena requires a generation. Route `Decodable` through the invariant-owning initializer where synthesized field assignment would bypass those rules. [SE-0390 noncopyable values](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md), [Custom encoding and decoding](https://developer.apple.com/documentation/foundation/encoding-and-decoding-custom-types)

## [02]-[ALGEBRAS]

A filter can preserve evaluation order in its representation. The conjunction interpreter receives two thunks, so the same tree supports a short-circuiting measurement and an eager plan. The caller's `read` can fetch a measurement or record each probe.

```swift
indirect enum Filter<Probe> {
    case minimum(Probe, Double), both(Self, Self)

    func fold<A>(_ leaf: (Probe, Double) -> A, _ both: @escaping (() -> A, () -> A) -> A) -> A {
        switch self {
        case let .minimum(probe, floor): leaf(probe, floor)
        case let .both(left, right): both({ left.fold(leaf, both) }, { right.fold(leaf, both) })
        }
    }
}
```

`filter.fold({ read($0) >= $1 }, { $0() && $1() })` skips the right probe after a failed left comparison. `filter.fold({ [(probe: $0, minimum: $1)] }, { $0() + $1() })` calls both thunks to yield an ordered list of backend constraints. These calls interpret a constructed filter. Depth, rewriting and printing supply closures of their own, which leaves one recursive `switch` for the type. Moving the probe into the enum constructor makes acquisition eager. A strict fold that computes both results first gives up short-circuiting. The combining function can be invoked recursively by a child thunk, so its parameter uses `@escaping` even though the thunk parameters are nonescaping. A backend can coalesce two bounds on the same probe into the larger bound when the probe is stable, bounds exclude NaN and both comparisons use the same ordering and missing-value semantics. Recording each read, observing a new measurement and moving a trap all invalidate that rewrite. A flat plan built by repeated array concatenation copies prefixes on a skewed tree. Use an explicit worklist for an unbounded tree, ordered emission or pause and resume. An index-linked arena also avoids recursive destruction of deeply nested `indirect` storage. [Foundation predicate expressions](https://github.com/swiftlang/swift-foundation/tree/main/Sources/FoundationEssentials/Predicate), [Swift array implementation](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Array.swift)

This initial encoding retains the constructors for serialization and rewriting. The same rule in tagless-final form accepts the operations directly. For `func admitted<A>(_ minimum: (Probe, Double) -> A, _ both: (() -> A, () -> A) -> A) -> A`, a body of `both({ minimum(.voltage, 3) }, { minimum(.current, 2) })` constructs neither an enum nor a recursive visitor. Substituting `Bool` or an ordered query plan for `A` changes the result at every node. A protocol can give numeric and logical terms separate associated types. A new primitive changes every interpreter. A new rule only composes the existing primitives. [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf)

Members that each match `self` repeat the case list of their enum. One record per case states them together.

```swift
enum Step {
    case offset(Double), mirror(Double)

    var spec: (title: String, inverse: Self, apply: (Double) -> Double) {
        switch self {
        case .offset(let delta): ("Offset", .offset(-delta), { $0 + delta })
        case .mirror(let center): ("Mirror", self, { 2 * center - $0 })
        }
    }
}
```

Callers read `step.spec.title` or run `step.spec.apply(length)`, and a new case compiles once its arm states every field. Each read of `spec` builds the record, so bind it before a loop. Use a struct when most cases share a default and a table over `allCases` when no fact depends on an associated value.

### [02.1]-[PRODUCT_FOLDS]

Swift Algorithms already gives a single-pass `records.lazy.prefix(while: belongs).map(read).minAndMax()`. It returns the first minimum and last maximum, or `nil` on an empty input. Comparing elements in pairs saves comparisons. A more general product is useful when each consumer owns different private state and a distinct result. [Pairwise extrema](https://github.com/apple/swift-algorithms/blob/main/Sources/Algorithms/MinMax.swift#L429-L478)

```swift
struct Fold<Input, State, Output> {
    let start: () -> State
    let step: (State, Input) -> State
    let finish: (State) -> Output
}

func summarize<Input, each S, each O>(
    _ source: some Sequence<Input>, by folds: repeat Fold<Input, each S, each O>
) -> (repeat each O) {
    let states = source.reduce((repeat (each folds).start())) { states, x in
        (repeat (each folds).step(each states, x))
    }
    return (repeat (each folds).finish(each states))
}
```

For `summarize(samples, by: peak, mean)`, let `peak` retain `max(previous, abs(x))` starting at zero and `mean` retain `(total: Double, n: Int)`. The state tuple is `(Double, (Double, Int))` and finalization yields `(Double, Double?)`. On `[-2, 3, 5]` the states end at `(5, (6, 3))`, producing `(5, 2)`. Empty input produces `(0, nil)`. Neither consumer can inspect the other's state. Each expansion pairs a step with its own state. `each states` opens the abstract tuple, a facility unavailable on an arbitrary concrete tuple. [SE-0399 abstract tuple expansion](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0399-tuple-of-value-pack-expansion.md) · [Sequence](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Sequence.swift)

Precomposing `step` with `(Source) -> Input` gives `contramap`. Projecting once outside the product shares a read across every consumer. Applying the same projection separately to each consumer repeats it. A transducer transforms the step independently of the accumulator. A consumer that stops must also express whether the remaining consumers keep pulling. On a single-pass source, `prefix(while:)` consumes the first rejected element. To return it, retain that element and its iterator together. A traversal reconstructs a shape under an effect. Parallel regrouping requires a lawful merge and an explicit floating-point policy.

`sequence(first: node, next: parent).prefix(limit).first(where: matches)` searches a node and its ancestors. The nonnegative limit includes the starting node and bounds the search even in a cycle. The escaping `parent` closure runs only after a miss with room for another node. Return `nil` at the root. For distinct visits, carry visited identities in `sequence(state:next:)`. [Unfolding a sequence](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/UnfoldSequence.swift#L16-L93), [First match](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Sequence.swift#L861-L896)

A stable top-`k` derived from the same records uses a tie order such as the arrival ordinal. Partition search requires a monotone predicate and efficient displacement for logarithmic index work. Adjacent runs and count windows can stream with bounded retained state when their width is bounded. Global grouping and time windows also need rules for key order or late arrivals. An `ArraySlice` or `Substring` can retain a large base. A regex literal or RegexBuilder description can retain typed captures in `Regex<Output>`, whereas runtime construction with unknown capture shape yields `Regex<AnyRegexOutput>`. Byte offsets, UTF-16 units, scalars and grapheme clusters are separate coordinates. For example, lowercasing can expand a scalar into multiple scalars, so a normalized match range cannot be interpreted as an offset range in the original. Preserve a mapping during normalization when ranges must remain attributable to source text. [Swift Algorithms](https://github.com/apple/swift-algorithms), [SE-0350 Regex](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0350-regex-type-overview.md), [SE-0351 RegexBuilder](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0351-regex-builder.md), [Swift strings](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/stringsandcharacters/)

## [03]-[WITNESS_SELECTION]

```swift
protocol Reader<Value> {
    associatedtype Value
    var value: Value { get }
}
extension Reader { var bufferedCount: Int? { nil } }
struct Buffer<Element>: Reader {
    let value: [Element]
    var bufferedCount: Int? { value.count }
}
func inspect<R: Reader>(_ reader: R) -> (R.Value, Int?) { (reader.value, reader.bufferedCount) }
```

For `let buffer = Buffer(value: [42])`, `buffer.bufferedCount` is `1`. `inspect(buffer)` returns `([42], nil)`. So does `inspect(reader)` for `reader: any Reader<[Int]> = buffer`. Implicit opening supplies a fresh conformer identity and the `Value == [Int]` relation to the call. Access to `value` uses a protocol witness. `bufferedCount` belongs only to the extension and selects the generic implementation at the call site. Adding it as a requirement would select the concrete witness. Specialization can eliminate witness dispatch while retaining overload choices made during type checking. A constrained overload changes selection where its condition is statically known. `extension Buffer: Equatable where Element: Equatable` instead supplies a conformance that generic code can require. [SE-0352 implicit opening](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0352-implicit-open-existentials.md), [SE-0353 constrained existentials](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0353-constrained-existential-types.md), [SE-0143 conditional conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0143-conditional-conformances.md)

Change the result to `KeyPath<R, R.Value>` and return `\R.value`. Opening can still select the witness inside the generic body, but the invariant root makes that result inexpressible outside the opened scope. Existentials with the same primary associated type can also have different `Self` identities, so a function requiring two values of one `R` cannot correlate them from the associated-type equality alone. `any Reader.Type` holds a conformer's metatype. `(any Reader).Type` holds the existential type's own metatype. [SE-0335 existential syntax](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0335-existential-any.md), [SE-0352 result erasure](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0352-implicit-open-existentials.md)

A named generic parameter correlates multiple inputs or outputs. Each parameter declared as `some Reader<[Int]>` introduces a separate caller-chosen type. A result declared `some Reader<[Int]>` preserves a callee-chosen identity per generic substitution. A factory with closed alternatives can return one conforming enum for all arms. When consumers match an enum only to reach the type each case wraps, conform those types to a protocol and accept `some P` or an opened `any P`. Keep the enum where an operation compares cases or a wire format lists them. A mapping adaptor can hide its shape under `some Reader<Output>` while retaining a concrete base and the transformation `(Base.Value) -> Output`. Each read can invoke it again. Caching additionally requires identity and invalidation. An open registry can instead store mixed conformers as `any Reader<[Int]>`. In Swift 6.4, `some P?` and `any P?` spell optional opaque or existential values. `Module::Type` resolves a module qualification in source, while SwiftPM module aliases rename the module in the graph. [SE-0244 opaque results](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0244-opaque-result-types.md), [SE-0346 primary associated types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0346-light-weight-same-type-syntax.md), [SE-0521 optional spellings](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0521-improved-optional-opaque-and-any.md), [SE-0491 module selectors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0491-module-selectors.md), [SE-0339 module aliasing](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0339-module-aliasing-for-disambiguation.md)

## [04]-[PARAMETER_PACKS]

```swift
func unpack<Failure: Error, each Value>(_ fields: repeat Result<each Value, Failure>)
    throws(Failure) -> (repeat each Value) {
    (repeat try (each fields).get())
}
```

Passing `Result<Int, ReadError>` and `Result<Bool, ReadError>` reconstructs `(Int, Bool)` after two successes. Reversing the arguments reverses the tuple type. The first failure stops expansion and throws `ReadError`. Every argument has already run. To stop production itself, pass a pack of functions and call each inside the throwing expansion. Pack iteration opens one element type at a time and can stop early. Expansion assembles the heterogeneous result. Two packs named in one expansion impose equal length. A projection pack and a transform pack can therefore preserve a distinct input and output type at every position. An array of erased results discards that positional relationship. [SE-0393 parameter packs](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0393-parameter-packs.md), [SE-0398 variadic generic types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0398-variadic-types.md), [SE-0408 pack iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0408-pack-iteration.md)

For a batch, retain `(repeat Result<each Value, Failure>)` when callers need every outcome. Derive the strict read with `(repeat try (each replies).get())` on those same results. Native positional replies keep one outcome per request, including repeated keys, missing slots, explicit nulls, malformed values and individual errors. Reject the batch when the call fails, replies outnumber requests or a nonempty request lacks a decodable reply array. `zip` stops at the shorter input, `compactMap` closes gaps and a single value per key loses repeated positions. [Zip](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Zip.swift#L30-L51)

A kernel with `<let N: Int>` and parameters `_ signal: [N of Float], _ window: [N of Float]` requires equal extents before it can multiply corresponding indices. Use `InlineArray { signal[$0] * window[$0] }` in a `[N of Float]` result context to initialize the products directly at their fixed extent. A pair with unequal extents is rejected before either input is indexed. `[4 of Float]` spells `InlineArray<4, Float>`. Storage lies inline in its enclosing value, which can itself be heap allocated. Runtime dimensions belong in value-level storage. With experimental `LiteralExpressions`, `[(2 * 3) of Float]` and `[6 of Float]` denote the same type. The compiler folds the parenthesized arithmetic before matching extents. It also accepts literal expressions in enum raw values and section initializers. General symbolic arithmetic on an unknown `N` remains outside integer generics. [SE-0452 integer generics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md), [SE-0453 InlineArray](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md), [SE-0531 literal expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0531-literal-expressions.md), [6.5 constant folding](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/test/LiteralExpressions/IntegerGenericConstantFolding.swift#L5-L30)

## [05]-[BUILDERS_AND_MACROS]

A builder can turn heterogeneous key paths into a single row projection. For a ledger with `revision: Int`, `source: UUID` and `amount: Decimal`, the columns determine the heterogeneous result. Pack expansion preserves each result type through builder lowering.

```swift
@resultBuilder enum Columns {
    static func buildBlock<R, each V>(_ keys: repeat KeyPath<R, each V>)
        -> (R) -> (repeat each V) {
        { row in (repeat row[keyPath: each keys]) }
    }
}

@Columns var audit: (Ledger) -> (Int, UUID, Decimal) {
    \Ledger.revision
    \Ledger.source
    \Ledger.amount
}
```

The expansion `Columns.buildBlock(\Ledger.revision, \Ledger.source, \Ledger.amount)` evaluates the paths at construction. Applying `audit` projects one supplied row. Repeating an effectful getter retains its effects. Replacing the three paths with stored `PartialKeyPath<Ledger>` values would erase their distinct results.

`ViewBuilder.buildBlock` also takes a pack, and `Optional` conforms to `View`. Each row of a sum's editor can be an optional view, with no branch around the rows.

```swift
struct FieldEditor: View {
    @Binding var field: Field

    var body: some View {
        $field[case: \.title, \.summary].map { TextField(field.label, text: $0) }
        $field[case: \.isPinned].map { Toggle(field.label, isOn: $0) }
    }
}
```

`Field` is a `@CasePathable` enum of `title(String)`, `summary(String)` and `isPinned(Bool)` with a `label`. The [binding subscript](../../libs/swift/ui/Interface/Binding.swift) takes case paths of one associated type and returns a `Binding<Member>?`, present while one of those cases is active. Title and summary share one row, which keeps its identity when the value moves between them. A case without a row draws nothing and raises no diagnostic. Use one exhaustive `switch` when every case needs a view.

When a stage depends on its predecessor, use `buildPartialBlock(first:)` and `buildPartialBlock(accumulated:next:)`. A parser builder can take `parse: (Bytes) -> Result<Header, Fault>` followed by `open: (Header) -> Result<Body, Fault>`. The second partial block returns `{ bytes in parse(bytes).flatMap(open) }`. It changes the accumulator to `(Bytes) -> Result<Body, Fault>` and checks the shared `Header` at that edge. Here `buildExpression` can introduce a local conversion, `buildEither` a tagged alternative, `buildOptional` absence and `buildArray` iteration. `buildLimitedAvailability` prevents unavailable types from escaping. `buildFinalResult` can compile the accumulated representation. SE-0566's accepted generic builder-attribute inference has an open implementation. [SE-0289 result builders](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0289-result-builders.md), [SE-0348 partial blocks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0348-buildpartialblock.md), [SE-0566 implementation](https://github.com/swiftlang/swift/pull/86209)

```swift
@attached(extension, conformances: Reader, names: named(value))
macro ReaderField(_ field: AnyKeyPath) = #externalMacro(module: "ReaderMacros", type: "ReaderField")
```

On a declaration `Ledger` with `let revision: Int`, a plug-in for `@ReaderField(\Ledger.revision)` can read the selected field and its written type and generate `extension Ledger: Reader { var value: Int { revision } }`. The compiler checks that the chosen property is in scope, that its type fits and that the member witnesses `Reader`. The plug-in handles syntax and can attach diagnostics to that syntax. `@attached(member)` can add storage, `memberAttribute` annotates existing members, `accessor` implements a projection and `peer` introduces a sibling. `names: named(value)` bounds lookup. `MacroExpansionContext.makeUniqueName` gives helpers distinct identities. A `@propertyWrapper` supplies `wrappedValue` and optionally `projectedValue`. `@Observable` combines macro roles to instrument ordinary properties. `@ObservationIgnored` excludes a member. Swift 6.4's continuous tracking makes the observation transaction and delivery isolation separate choices. [SE-0389 attached macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0389-attached-macros.md), [SE-0402 extension macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0402-extension-macros.md), [SE-0407 macro conformance synthesis](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0407-member-macro-conformances.md), [SE-0258 property wrappers](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0258-property-wrappers.md), [SE-0506 Observation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0506-advanced-observation-tracking.md)

## [06]-[OWNERSHIP_AND_LIFETIMES]

A packet owns an array value. Direct access lends the actual field, and its payload view excludes the first byte. The consuming exit produces an escapable, independently owned array value. Copies made before construction still follow array copy-on-write semantics.

```swift
struct Packet: ~Copyable {
    private var storage: [UInt8]
    init(_ bytes: [UInt8]) { storage = bytes }
    var bytes: [UInt8] {
        borrow { storage }
        mutate { &storage }
    }
    @_lifetime(borrow self)
    borrowing func payload() -> Span<UInt8> { bytes.span.extracting(droppingFirst: 1) }
    consuming func detach() -> [UInt8] { (consume self).storage }
}
```

A scoped `let tail = packet.payload()` borrows the owner. Read a checked element into an owned byte within that scope, then mutate `packet.bytes` after the scope closes. Mutation while `tail` still has a later use overlaps its read access. `packet.detach()` ends ownership of the packet and can run after that borrow. Duplicating a copyable span duplicates the same lifetime obligation. `~Copyable` suppresses the default duplication requirement and `~Escapable` independently suppresses unrestricted escape. Conditional `Copyable` can restore duplication when a generic payload permits it. `borrowing` lends a value, `consuming` transfers one and `inout` modifies a location for an exclusive access. `Ref<T>` and `MutableRef<T>` express lifetime-dependent access to individual values. [SE-0377 parameter ownership](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md), [SE-0446 nonescapable types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md), [SE-0519 Ref and MutableRef](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md)

The custom annotation in `payload` uses `-enable-experimental-feature Lifetimes`. At that boundary, `borrow self` establishes a new dependency on an escapable owner. A subview function on a nonescapable argument `source` can declare `@_lifetime(copy source)` to propagate the argument's origins without tying the answer to a temporary binding. `@_lifetime(&source)` depends on an exclusive input access, and `target:` can bind the lifetime of an `inout` output. A `~Escapable` record containing both a checksum and a payload span carries the view's dependency. Extracting the checksum permits that owned scalar to escape. Standard-library operations already expose their compiled dependencies. The compiler infers dependencies from the declaration where supported, before any call-site specialization. [Lifetime annotations](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/LifetimeAnnotation.md), [Swift Span implementation](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Span/Span.swift)

A partial consume can leave the shell live with a field uninitialized until replacement. A destructor can constrain partial moves. Swift 6.4 also supports nonconsuming access to optional move-only values. An explicit `discard self` in a supported consuming method bypasses its own destructor and preserves field destruction semantics. SE-0544's main implementation allows mutation and field consumption inside noncopyable `deinit` under definite-initialization rules. [SE-0429 partial consumption](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0429-partial-consumption.md), [SE-0532 optional ownership](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0532-optional-noncopyable-improvements.md), [SE-0544 consuming in deinit](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md)

To release an observer once, `state.withLock { $0.observer.take() }?.invalidate()` takes ownership under the lock and calls out after unlocking. `take()` leaves `nil` for the next caller. For a whole registry, `exchange(&jobs, with: [:])` returns the old dictionary and installs an empty one in the same exclusive access. The mutex supplies synchronization. [Optional.take](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Optional.swift#L438-L456), [Exchange](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/MutableCollection.swift#L539-L555)

Dynamic casting extends ownership-aware elimination. In a `switch consume command` over a noncopyable existential, `case let write as Write` moves the matching payload, while the final irrefutable `case let other` receives the original existential on a miss. The original binding ends when entering that switch. A borrowing switch can test `case is Write` and retains its input without binding a converted value. A conditional cast outside that switch can consume on success and leave the source available in its failure arm. On December 19, main enables the feature by default, while the 6.5 branch registry lists `NoncopyableCasting` as experimental. Runtime availability can further constrain a cast. [SE-0572 noncopyable casting](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0572-dynamic-casting-of-noncopyable-values.md), [Main enablement](https://github.com/swiftlang/swift/pull/95553), [6.5 feature registry](https://github.com/swiftlang/swift/blob/release/6.5.x/include/swift/Basic/Features.def)

## [07]-[ACCESS_AND_STORAGE]

`swap(&packet.bytes[i], &packet.bytes[j])` attempts two exclusive accesses through the same projection even when the indices differ. `packet.bytes.swapAt(i, j)` accesses the array once. A getter and setter can instead produce temporary storage and write it back. A getter's copy of an array can retain its buffer and prevent in-place COW mutation. Swift 6.4's `borrow` and `mutate` can directly project stable backing storage. An outer getter can interrupt an inner direct access. Experimental `yielding borrow` and `yielding mutate` under `CoroutineAccessors` admit temporaries and cleanup on normal return or unwind. Standard-library implementations also use `_read` and `_modify`. An `init` accessor can establish backing fields under `@storageRestrictions(initializes: field)`. A `mutating get` can fill a cache. A `nonmutating set` can write through reference storage. A `get async throws(E)` accessor separates acquisition from subsequent exclusive access. Compiler diagnostics and dynamic exclusivity follow the actual path. Swift 6.5 subscript ownership parameters let a projection address a slot using a borrowed move-only key. [SE-0176 exclusivity](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0176-enforce-exclusive-access-to-memory.md), [SE-0507 direct accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md), [SE-0474 yielding accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0474-yielding-accessors.md), [SE-0400 init accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0400-init-accessors.md), [SE-0562 subscript ownership](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0562-subscript-ownership-parameters.md)

Path composition also carries a capability. For `catalog: KeyPath<Order, Account>` and `quota: ReferenceWritableKeyPath<Account, Int>`, `catalog.appending(path: quota)` yields `ReferenceWritableKeyPath<Order, Int>`. A read-only path to an object still permits mutating the referenced object. Erasing `quota` to `KeyPath<Account, Int>` loses that static permission. With two `WritableKeyPath` arguments the result requires mutation of the root. Appending a path to a `PartialKeyPath` can instead fail at runtime when the intermediate types disagree. [Standard-library overloads](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/KeyPath.swift#L2674-L2815)

For an already initialized destination, `try destination.updateElements(startingAt: &offset, copyingAll: source)` on the 6.5 branch copies from a throwing `Iterable`. A failure leaves every destination element initialized. The overwritten interval ends at the updated `offset`, and later elements retain their original values. The source must fit. `copyingFrom: &iterator` instead stops at capacity or source exhaustion and lets the caller continue with the same iterator. `updateAll(copying:)` requires equal extents. A move from `OutputSpan` into `updateSubrange(_:moving:)` replaces initialized destination elements and clears the source's initialized prefix. An `OutputSpan` from `withTemporaryAllocation` tracks which elements exist. It is a different contract from mutating initialized storage. [SE-0524 temporary spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md), [SE-0558 bulk updates](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md)

A borrowing iterator's `nextSpan(maxCount:)` lends a batch under exclusive access to its cursor. Reduce the span to owned state before advancing again. An empty span marks exhaustion. `BorrowingIteratorProtocol<Element, Failure>` preserves typed failure and supports element types that ordinary `Sequence` cannot hold. Main's `skip(by: &remaining)` updates the residual distance even on failure, enabling the caller to account for partial progress. A 6.5 singleton span can lend an individual noncopyable element with `Span(ofOne:)` or `MutableSpan(ofOne:)`. `RawSpan(bytesOf:)` requires `ConvertibleToBytes`. `MutableRawSpan(bytesOf:)` also requires `ConvertibleFromBytes`. [SE-0516 borrowing iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md), [SE-0555 residual skip](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0555-iterable-inout-skip.md), [Main implementation](https://github.com/swiftlang/swift/pull/92109), [SE-0551 singleton spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0551-span-of-one.md)

A frame decoder can use `RawSpan.load(fromByteOffset:as:_:)` to read an owned integer in wire byte order and return a payload view tied to the buffer's lifetime. Safe loads require `ConvertibleFromBytes`. Specifying byte order also requires `FixedWidthInteger`. `BitwiseCopyable` governs duplication of valid values and gives no guarantee that arbitrary bytes represent a valid value. Swift 6.5 accepts a `RawSpan` in `Hasher.combine(bytes:)`. [SE-0525 raw loads](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md), [SE-0557 raw span hashing](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0557-hasher-rawspan-primitive.md)

Reserve capacity before lending views when growth can move storage. `UniqueArray` can relocate move-only elements. `InlineArray` fixes its extent at compile time. On macOS 27, the December 11, 2026 Swift 6.5 snapshot supports direct `==` for inline arrays of `Equatable` elements and `hash(into:)` for `Hashable` elements. The compiler emits both methods into the client. The array's protocol conformances still carry the `anyAppleOS 9999` placeholder, so the array cannot satisfy those generic constraints on macOS 27. [SE-0527 unique and rigid arrays](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0527-rigidarray-uniquearray.md), [SE-0543 inline hashing](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md), [InlineArray implementation](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/InlineArray.swift#L647-L682)

A snapshot shared across versions can use a persistent `TreeDictionary`, where updates share unaffected branches. `Deque` models a moving front, `Heap` retains an extremal element, `OrderedDictionary` keeps insertion order and `RangeSet` compresses disjoint index ranges. A contiguous tail paired with a header can use `ManagedBuffer`. Its owner must track initialized elements, perform destruction and obtain exclusive access before a uniqueness query such as `isKnownUniquelyReferenced` can justify in-place mutation. `ContiguousArray` fixes native contiguous storage. `OutputRawSpan` describes the initialized prefix of an output buffer, while `UTF8Span` also carries a text invariant. [Swift Collections](https://github.com/apple/swift-collections) · [Standard-library storage](https://github.com/swiftlang/swift/tree/swift-6.4.4-RELEASE/stdlib/public/core)

## [08]-[FAILURE_AND_ISOLATION]

`throws(E)` names the effect in generic signatures and function values. Substituting `Never` removes the need for `try`. Plain `throws` is `throws(any Error)`. `rethrows` limits propagation under its body rules. A generic typed throw can also preserve the error in stored `Result<T, E>` values. `do throws(E)` supplies catch and inference context. A guarded catch matches only errors satisfying its predicate. A closed error type must choose how its operation handles cancellation. [SE-0413 typed throws](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md)

In Swift 6.5, `Sequence.map` and `filter` propagate `throws(E)` from a function reference or a closure annotated `throws(E) in`. `first(where:)`, `compactMap` and `reduce` use `rethrows` and can widen the error to `any Error`. The right operands of `??`, `&&` and `||` are synchronous throwing autoclosures. For an async or typed throwing fallback, match the optional as in `lookup`. [Sequence transforms](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Sequence.swift#L687-L744), [Sequence algorithms](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/SequenceAlgorithms.swift#L668-L845), [Coalescing](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Optional.swift#L835-L922), [Boolean operators](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Bool.swift#L279-L325)

For a search that must stop on the first value or failure, carry the error as a `Result`. Only a successful miss permits another read.

```swift
func firstReading<Element, Value, Failure: Error>(
    in source: some Sequence<Element>, read: @escaping (Element) throws(Failure) -> Value?
) throws(Failure) -> Value? {
    let answer = source.lazy
        .map { item in Result { () throws(Failure) in try read(item) } }
        .first {
            switch $0 {
            case .success(nil): false
            case .success(.some), .failure: true
            }
        }
    return try answer?.get()
}
```

The lazy `map` stores a nonthrowing transform and applies it each time an element is read. Passing a throwing transform directly can select eager `Sequence.map` even after `.lazy`. Here `get()` throws the original `Failure` only after the search stops. `try?` would make every failure, including a thrown cancellation, indistinguishable from a miss. [Lazy map](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Map.swift#L221-L231), [First match](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Sequence.swift#L879-L890), [Result.get](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/core/Result.swift#L304-L325), [SE-0230 optional flattening](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0230-flatten-optional-try.md)

Given async closures `loadManifest: @Sendable () async throws(ManifestFailure) -> Manifest` and `loadIndex: @Sendable () async throws(IndexFailure) -> Index`, the return type is `(Result<Manifest, ManifestFailure>, Result<Index, IndexFailure>)`.

```swift
async let manifest = Result(catching: loadManifest)
async let index = Result(catching: loadIndex)
return await (manifest, index)
```

Swift 6.4's asynchronous initializer captures each outcome before the join, so a caller can distinguish a missing manifest from a damaged index and keep both failures. Applying `get()` from left to right chooses a failure after both have finished. A throwing task group can react in completion order, and an error leaving its body cancels and joins remaining children. The result-product policy also applies to a failed operation and failed cleanup. [SE-0317 async let](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0317-async-let.md), [SE-0304 structured concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md), [SE-0530 async Result](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0530-async-result-support.md)

Inside `actor Cache<Value>`, the property `private(set) var slot: Slot<Value> = .vacant` holds the state. The isolated method installs the transition before returning the command. A reentrant call can now observe the pending generation before I/O begins.

```swift
func apply(_ event: sending Load<Value>) -> UUID? {
    let change = slot.applying(event)
    slot = change.next
    return change.start
}
```

Let producer A receive a start token, then call `apply(.invalidate)` and issue request B while A awaits I/O. Completing A with its own generation preserves B's pending slot. Completing B publishes B's value. A single actor turn can project multiple fields of a non-sendable object without publishing the object itself.

```swift
func snapshot<Root, Output: Sendable>(
    _ owner: isolated Cache<Root>, project: @Sendable (Root) -> Output
) -> Output? {
    switch owner.slot {
    case .ready(let root): .some(project(root))
    case .vacant, .pending: nil
    }
}
```

For a cached ledger, `await snapshot(cache) { ($0.revision, $0.source) }` performs one hop from outside isolation. Both fields come from one observation. Two separate awaited getters could straddle invalidation. The synchronous projection can see `Root` inside the actor. `Output: Sendable` permits transferring the result, and `@Sendable` constrains the closure's captures independently. With an optional field, `.some(nil)` preserves a ready entry containing an absent field. The outer `nil` denotes no ready entry.

`sending Load<Value>` lets a producer transfer a disconnected completion even when `Value` is non-sendable. Its aliases participate in the same region, so later use by the sender can invalidate the transfer. A producer that must both publish and deliver needs a safely shared value or a separate owned representation for each recipient. The 6.5 branch's `Disconnected<Value>` stores a region transfer as a noncopyable sendable value. Its initializer takes a `sending` value and its consuming extraction returns one. [SE-0306 actors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md), [SE-0414 region isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md), [SE-0430 sending parameters and results](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md), [6.5 Disconnected implementation](https://github.com/swiftlang/swift/blob/release/6.5.x/stdlib/public/Synchronization/Disconnected.swift)

`nonisolated(nonsending)` async code stays on the caller's isolation, and `NonisolatedNonsendingByDefault` makes that the ordinary nonisolated async rule. `@concurrent` leaves actor isolation. An `isolated` actor parameter lets a synchronous body use that actor, and `#isolation` represents a caller's possibly absent isolation. An `@isolated(any)` function value carries its dynamic isolation. `@Sendable` independently constrains its transfer. A global-actor-isolated protocol conformance restricts use of its witnesses, while `SendableMetatype` governs transfer of type metadata. Swift 6.4's `~Sendable` annotation suppresses inference and lets a synchronized subclass supply its own conformance. `@unchecked Sendable` substitutes a programmer-provided contract. `@preconcurrency` changes migration diagnostics. [SE-0461 async isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md), [SE-0431 isolated function types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0431-isolated-any-functions.md), [SE-0470 isolated conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0470-isolated-conformances.md), [SE-0518 tilde Sendable](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0518-tilde-sendable.md)

## [09]-[TASK_LIFETIMES]

An unread `async let` is cancelled and joined on scope exit. Task groups create dynamic child sets, and `addTaskUnlessCancelled` admits work while the group remains active. Discarding groups avoid retaining successful results and handle child failure under their own policy. `Task { … }` creates unstructured work with inherited context, and `Task.detached` omits parent isolation and task-local inheritance by default. `Task.immediate` runs to the first suspension on a compatible executor. An executor hop can precede registration, so wait for the dependency to report registration before relying on it. The 6.5 snapshot declares `Task.ID`, `Task.id` and `Task.currentID` for correlation without retaining a result-bearing handle. Cancellation is cooperative. A cancelled child waiting on a continuation can hold a structured scope open. To close a scope after the first useful child result, select that result in the group body, cancel the remaining children and let the group join them. Awaiting `task.value` still waits for the producer after the waiter is cancelled. To let waiters leave independently, give each a cancellable registration and let the owner decide when to cancel the shared producer. [SE-0304 structured concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md), [SE-0472 immediate tasks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0472-task-start-synchronously-on-caller-context.md), [6.5 Task implementation](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/Concurrency/Task.swift#L495-L516)

The December 11, 2026 Swift 6.5 snapshot marks the single-body `withContinuation` overload `@available(anyAppleOS 27.0, *)`. Use it on macOS 27. Split continuations and the standard library’s `withDeadline` carry the `anyAppleOS 9999` placeholder. The snapshot back-deploys the `TaskID` type, while `Task.ID`, `Task.id` and `Task.currentID` still require the future runtime. [Availability mapping](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/utils/availability-macros.def#L29-L54), [Single-body continuation](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/Concurrency/Continuation.swift#L159-L167), [Split continuation](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/Concurrency/Continuation.swift#L426-L445), [Deadline](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/stdlib/public/Concurrency/Task+Deadline.swift#L222-L234)

The split continuation gives a port ownership of resumption and the caller a `ContinuationWaiter` during registration. `register` returns a token even for synchronous completion, and `cancel` is thread-safe and harmless for a completed token. The enclosing function returns `Data` with `throws(ReceiveFailure)`.

```swift
try await withContinuation(of: Data.self, throwing: ReceiveFailure.self) {
    (resume, waiter) async throws(ReceiveFailure) in
    let token = port.register(consume resume)
    return try await waiter.wait(onCancel: { _ in port.cancel(token) })
}
```

`wait` can deliver a result made during registration without suspension. A cancellation handler installed during `wait` has its token, including when cancellation arrived earlier. The port must arbitrate completion and cancellation. Cancellation can request upstream work to stop, while the adapter still owns delivering exactly one terminal result. A native API with independent callbacks may call them concurrently or send a final notification after cancellation. Each registration can store its move-only continuation in a `Mutex<Continuation<Data, ReceiveFailure>?>`. `withLock { $0.take() }` gives one terminal caller ownership. That caller invokes `resume(with:)` after unlocking. `resumeSynchronously` can run the task inline on a compatible executor, so state must already be consistent. Priority escalation handlers receive one installation call with the current priority in both arguments. Swift 6.4's single-body `withContinuation` gives ownership to the registration but leaves token installation races to the adapter. Dropping a move-only continuation without resuming traps. A `CheckedContinuation` uses dynamic diagnostics when an API requires a copyable callback token. For the single-body bridge, preserving early cancellation takes a stored cancellation decision and a later action once registration returns a token. [SE-0300 continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0300-continuation.md), [SE-0528 typed continuation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md), [SE-0564 split continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md), [SE-0433 Mutex](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md)

A shared load can give each waiter its own deadline and leave the producer registered until its own policy terminates it. `withDeadline(in:)` cancels its scoped operation. The nearer deadline wins for a given clock, and cooperation determines the time at which the operation returns. SE-0568's accepted cancellation scope keeps the surrounding task identity. Its implementation is SPI under the current source. A retry can reuse the original instant to share a budget. `ContinuousClock` includes system sleep and `SuspendingClock` excludes it. [SE-0526 task deadlines](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0526-deadline.md), [SE-0568 cancellation scopes](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0568-task-cancellation-scopes.md)

For nonthrowing cleanup in an async scope, register `defer { await session.finish() }` after acquisition and `return try await body(session)` directly. Swift waits for cleanup on both return and throw. Cancellation alone leaves the scope active until the body exits. Use `withTaskCancellationShield` when cleanup must ignore enclosing cancellation. Keep explicit outcomes when cleanup can also throw and both errors matter. [SE-0493 async defer](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0493-defer-async.md), [Swift 6.4 release](https://www.swift.org/blog/swift-6.4-released/), [SE-0504 shields](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md)

## [10]-[ASYNC_DELIVERY]

An actor-isolated consumer keeps a non-sendable `AsyncSequence<Element, Failure>` iterator local to a single invocation and pulls with `try await iterator.next(isolation: #isolation)`. Use one consumer to maintain exclusive access to the cursor. A relay can then `await outbound.send(frame)` before pulling again. An `AsyncChannel` suspends a sender while consumers create demand, and a successful rendezvous acknowledges receipt. A consumer can still fail during processing. Cancellation or termination can also release a waiting sender. `AsyncStream.Continuation.yield` is synchronous and reports enqueuing, dropping or termination. The `YieldResult` of a dropping buffer can report a lost sentinel. A producer callback that must remain synchronous cannot turn `yield` into backpressure by inventing a blocking handoff. The adapter can instead bound retained elements at the callback boundary or pause an upstream source that has its own demand API. Cancellation should reach that upstream policy through the iterator or its termination handler. `finish()` marks termination directly. Broadcast needs a retention or eviction policy per subscriber and cleanup suitable for the actual `onTermination` context. [SE-0421 generalized async iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0421-generalize-async-sequence.md), [SE-0314 AsyncStream](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0314-async-stream.md), [AsyncChannel implementation](https://github.com/apple/swift-async-algorithms/blob/main/Sources/AsyncAlgorithms/Channels/AsyncChannel.swift)

A native event loop can own an actor's execution context. A relay that stores a `DispatchSerialQueue` and returns `queue.asUnownedSerialExecutor()` from `unownedExecutor` can receive a queue callback through `queue.async { relay.assumeIsolated { $0.receive(event) } }` when the runtime recognizes that queue's isolation. `assumeIsolated` validates the current context without hopping. Custom `checkIsolated` and `isIsolatingCurrentContext` describe how foreign execution agrees with the executor. `UnownedSerialExecutor` does not retain the queue, and a custom executor's `enqueue` takes ownership of its `ExecutorJob`. A task executor preference supplies execution resources subject to actor requirements. Serial work can use multiple physical threads over time. Blocking cooperative workers on their own queued work can deadlock. [SE-0392 custom executors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md), [SE-0424 custom isolation checks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0424-custom-isolation-checking-for-serialexecutor.md), [SE-0471 runtime isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0471-SerialExecutor-isIsolated.md), [SE-0417 task executor preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md)

Use one actor or mutex transition for subscriber ordinals, retained frames and terminal state. Queue notifications in that same transition. Have one sender drain the queue outside the lock so concurrent publishers cannot reverse delivery order. An atomic operation governs one atomic state change. Publishing separately initialized storage takes a release and an acquiring observation of that publication. Relaxed atomicity of an ordinal supplies no ordering for the frames it names. [SE-0433 Mutex](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md), [SE-0410 atomics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0410-atomics.md)

## [11]-[DISTRIBUTED_ACTORS]

A location-transparent caller of a `distributed func` uses `try await` even when an actor-isolated local call is synchronous. A reference exposes `id` and `actorSystem` without accessing remote storage. `whenLocal` lends a local receiver under isolation, while `resolve(id:using:)` can find a local instance or construct a remote reference. The actor system fixes serialization requirements for remote arguments and results. [SE-0336 distributed isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0336-distributed-actor-isolation.md), [Distributed actor implementation](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/Distributed/DistributedActor.swift)

Inside a distributed inventory actor, `journal.transaction` makes a recorded outcome and its stock update durable together. `reserveAndRecord` records both a granted and declined decision under the request's identity.

```swift
distributed func reserve(_ request: Reservation) throws(any Error) -> Decision {
    try journal.transaction { try $0.recorded(request.id) ?? $0.reserveAndRecord(request) }
}
```

The synthesized remote thunk supplies a `RemoteCallTarget`, arguments, generic substitutions and type information to the actor system's invocation encoder. The sending system uses `remoteCall` or `remoteCallVoid`, and the receiver decodes, resolves the destination and invokes `executeDistributedTarget` with a result handler. The actor system also manages ID assignment, readiness and resignation. Encoders and decoders for a transport must agree on argument order, generic substitutions, return representation and typed application failure. Full Swift and Embedded Swift can use different invocation machinery. A stable wire schema can retain the request identity and outcome format as the synthesized invocation target changes. Bind each identity to a canonical request or reject reuse for a different quantity. Keep the journal entry at least as long as the promised retry window. A client may lose the reply after the remote transaction commits. Sending the same request identity again can recover the stored decision after a crash. A deadline on the client governs its wait. Remote cancellation needs a protocol and races with the remote commit. [SE-0344 distributed runtime](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0344-distributed-actor-runtime.md), [DistributedActorSystem implementation](https://github.com/swiftlang/swift/blob/main/stdlib/public/Distributed/DistributedActorSystem.swift), [SE-0428 distributed protocol resolution](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0428-resolve-distributed-actor-protocols.md)

## [12]-[SOLVER_AND_SIL]

For a generic read `inspect<R: Reader>(_ r: R) -> (R.Value, Int?)` applied to `reader: any Reader<[Int]>`, generated SIL uses `open_existential_addr immutable_access` before applying `inspect` with the opened type. Within `inspect`, `witness_method $R, #Reader.value!getter` selects the requirement and a `function_ref` selects the extension getter for `bufferedCount`. The protocol witness table describes declared behavior and associated types. Value witnesses instead describe layout, copy, take and destroy for storage with opaque layout. Type metadata identifies the runtime type and conditional conformance descriptors state when witnesses exist. Small existentials can use inline storage. Oversized or over-aligned values can require separate storage. [Swift SIL](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), [Swift ABI metadata](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeMetadata.rst), [Swift ABI layout](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeLayout.rst)

For `packet.bytes.swapAt(i, j)`, SILGen places `begin_access [modify]` and `end_access` around the accessor and update. `Packet.bytes.mutate` returns a `struct_element_addr` using the `@inout` result convention. The caller then applies `swapAt` to that address. A yielding accessor instead begins with `begin_apply`, then resumes via `end_apply` after a normal return or `abort_apply` on unwinding. Both paths can run accessor cleanup. The access scope governs exclusivity, while `begin_borrow` and `end_borrow` govern ownership lifetimes. In the borrowing method `Packet.payload() -> Span<UInt8>`, the array's `span` getter result has `@lifetime(borrow 0)`, and `extracting(droppingFirst:)` propagates its receiver's dependency as `@lifetime(copy 1)`. SIL can materialize that relationship with `mark_dependence`. [SE-0507 direct accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md), [SE-0474 yielding accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0474-yielding-accessors.md), [Swift SIL ownership](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md), [Lifetime annotations](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/LifetimeAnnotation.md)

The constraint solver represents overloads as disjunctions with locators back to source. Giving a pipeline stage a definite input type can prune independent disjunctions around overloads and literals. The Requirement Machine canonicalizes generic requirements as rewrite rules. An archetype stands for a type under those requirements, and a substitution map supplies the types and conformance evidence for an instantiation. SIL's mandatory passes enforce language invariants before optimization and IRGen. A closure capturing an argument can lower to `partial_apply`. `copy_value` and `destroy_value` delimit ownership obligations, which optimization can eliminate separately from the closure. `swiftc -emit-silgen` shows initial lowering. `swiftc -O -emit-sil` shows the optimized result, where an optimizer with the concrete reader and implementation can remove opening, indirect dispatch or temporary storage. [Swift constraint system](https://github.com/swiftlang/swift/blob/main/include/swift/Sema/ConstraintSystem.h), [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf), [Swift SIL](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md)

Client optimization depends on what crosses the module boundary. With `-enable-library-evolution`, resilient access can require a runtime field offset or a resilient accessor call for a nonfrozen public type. `@frozen` commits to layout or case-set knowledge. `@inlinable` and `@export(implementation)` make implementation available under their respective contracts and can preserve older behavior inside compiled clients. `@usableFromInline` makes supporting declarations part of the ABI. `@specialized(where T == Int)` can put a specialization behind a generic entry point without exporting the body. A stencil kernel can specialize storage layouts that change instructions and keep scalar parameters as data to avoid multiplying variants. A textual `.swiftinterface` can load in compatible compilers given the requisite SDK and features. A binary `.swiftmodule` uses a compiler-specific serialization format. An opened existential can cease to require an allocation after devirtualization if its concrete producer and uses are visible together. Module stability concerns loading a module, ABI stability concerns calling it, and library evolution governs changes across compatible versions. [SE-0460 specialization](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md), [Swift 6.3 optimization controls](https://www.swift.org/blog/swift-6.3-released/), [Swift library evolution](https://www.swift.org/blog/library-evolution/)

## [13]-[NATIVE_INTEROPERABILITY]

Bounds and escape annotations can change the Swift API while preserving the native symbol.

```c
int clipped_samples(const float * __counted_by(count) samples __noescape, int count);
```

Alongside the raw-pointer import, Swift 6.4.4 and the 6.5 branch expose `func clipped_samples(_ samples: Span<Float>) -> CInt` with no feature flag. The header gets its annotations from `<ptrcheck.h>` and `<lifetimebound.h>`. The wrapper derives the count from the view. `__counted_by` supplies the bounds relationship, and `__noescape` permits scoped access through a span. Shared count parameters additionally constrain participating views to equal lengths. Without a lifetime annotation, a counted pointer produces an `UnsafeBufferPointer` overload. A `_Nullable` counted pointer still imports as a nonoptional view, where null can stand only for a zero count, and `__counted_by_or_null` keeps the optional. A `std::span` parameter marked `__noescape` follows the same rule under `.interoperabilityMode(.Cxx)`.

A `__lifetimebound` parameter or receiver suppresses the default wrapper for its whole function. `-enable-experimental-feature SafeInteropWrappers` selects the legacy wrappers, which return a view dependent on that argument in the way that `Packet.payload()` ties Swift storage to a projected view. Legacy mode treats the parameter as nonescaping, propagates optionality from `_Nullable`, and will not stabilize. The 6.5 branch replaces the return side with `Span` over cells under the experimental `Cells` feature, since native code can mutate elements through an alias. Catch a C++ exception on its own side before mapping it to Swift failure. [Wrapper conditions](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/lib/ClangImporter/SwiftifyDecl.cpp), [Feature registry](https://github.com/swiftlang/swift/blob/release/6.5.x/include/swift/Basic/Features.def), [Swift safe interop](https://www.swift.org/documentation/cxx-interop/safe-interop/), [C++ interop capability matrix](https://www.swift.org/documentation/cxx-interop/status/)

Swift 6.3 `@c` exports an interoperable declaration, and `@c @implementation` checks its Swift definition against an imported C declaration. The 6.5 branch accepts Core Foundation classes, `CFTypeRef` and `Unmanaged` of either in a `@c` signature, optionals and pointers to them included. Swift 6.4.4 refuses imported Core Foundation classes there, and `@_cdecl("name") @implementation` keeps the typed signature and the same prototype check. Swift classes stay unrepresentable, so an exported object crosses as an opaque pointer from `Unmanaged.passRetained`. A result slot such as `UnsafeMutablePointer<CFString?>` takes an owned reference through `initialize(to:)`, because assignment first releases whatever the slot held. A `@convention(c)` callback carries no arbitrary Swift capture environment. A context from `Unmanaged.passRetained` transfers a +1 obligation. `takeUnretainedValue()` reads while another owner keeps it live, and `takeRetainedValue()` consumes that obligation into ARC. Unregister and await any required acknowledgment before reclaiming a context reachable by later callbacks. `withExtendedLifetime` only extends the Swift scope it governs. `CF_RETURNS_RETAINED`, `SWIFT_SHARED_REFERENCE` and Xcode 27's `SWIFT_REFCOUNTED_PTR` carry import-side ownership contracts. A closure capture list computes its values at construction while a shared mutable capture preserves storage identity. [Swift 6.3 C interoperability](https://www.swift.org/blog/swift-6.3-released/), [CF types under @c](https://github.com/swiftlang/swift/pull/90029), [Swift ARC](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/automaticreferencecounting/), [Swift C++ interop](https://www.swift.org/documentation/cxx-interop/), [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)

`MemoryLayout<T>.size`, `.stride` and `.alignment` give value bytes, array-element spacing and placement requirements. A wire message needs its own representation for byte order and padding. `NSError` bridging can expose a domain and code across an Objective-C boundary. Explicit shutdown still owns any asynchronous acknowledgment even when ARC releases the local resource. [Swift ABI layout](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeLayout.rst), [SE-0112 NSError bridging](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0112-nserror-bridging.md)

Embedded Swift uses a distinct experimental ABI and more restricted runtime metadata. Swift 6.4 extends existential and error support within that subset. In 6.5, the uncaptured path `\Header.kind` can survive optimization as a static immortal object, while `\Table.[index]` can allocate to store its captured index. `KeyPathAllocation` identifies that diagnostic. `@section` now covers functions, initializers, deinitializers, accessors and closures, and `@section(default)` overrides inherited placement. Swift SDK bundles supply cross-compilation targets such as Android and WebAssembly. Browser JavaScript interoperation and WASI have different host APIs. [Embedded Swift ABI](https://docs.swift.org/main/documentation/embeddedswift/abi/), [Swift 6.4 platforms](https://www.swift.org/blog/swift-6.4-released/), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md), [SE-0537 function sections](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0537-function-sections.md)

## [14]-[TOOLCHAIN_EVOLUTION]

A 6.5 file with `default @MainActor` can declare a main-actor model beside a `nonisolated struct Sample`. Moving the model to a file with `default nonisolated` changes its inferred contract. File defaults also cover `@available` and `@diagnose`. A declaration can narrow inherited availability, and Swift 6.4 already allows `@diagnose(Group, as: warning)` in a declaration scope. The 6.5 branch removes outward global-actor inference on actor declarations from wrappers and certain conformances, which can change initializer and static member isolation. [SE-0478 file defaults](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0478-default-isolation-typealias.md), [SE-0522 warning control](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0522-source-warning-control.md), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

| [INDEX] | [CONTROL]                                                | [WHAT_IT_SELECTS]                                             |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `swift-tools-version`                                    | Minimum SwiftPM version, manifest API and package defaults    |
|  [02]   | `-swift-version 6` / `.swiftLanguageMode(.v6)`           | Language semantics supported by both compiler generations     |
|  [03]   | `#if compiler(>=6.5)` / `#if swift(>=6)`                 | Compiler generation for new syntax or active language mode    |
|  [04]   | `#if hasFeature(Name)` / `#if canImport(Module)`         | Compiler feature enablement or module importability           |
|  [05]   | `@available` / runtime availability refinement           | SDK or runtime contract independent of compiler generation    |
|  [06]   | `.enableUpcomingFeature` / `.enableExperimentalFeature`  | Target opt-ins to future semantics or in-development features |
|  [07]   | `.defaultIsolation(MainActor.self)`                      | Target inference subject to file and declaration overrides    |
|  [08]   | `-strict-concurrency=complete` / `.strictMemorySafety()` | Full concurrency diagnostics or memory-unsafety diagnostics   |

Swift 6.5 development builds give each expression experiment a separate flag. `DoExpressions` permits `let text = do { try render(value) } catch { describe(error) }`. A handler list in this expression must end in an unconditional `catch`. `ThenStatements` lets a multi-statement arm end in `then value`. `ImplicitLastExprResults` uses the final expression itself. Enabling `LiteralExpressions` or `Lifetimes` leaves these features unchanged. Under ordinary expression rules, bind shared inputs once and keep each arm a single expression. [6.5 feature registry](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/include/swift/Basic/Features.def#L461-L472), [Do expressions](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/test/expr/unary/do_expr.swift#L59-L66), [Catch requirements](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/test/expr/unary/do_expr.swift#L133-L141), [Explicit results](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/test/stmt/then_stmt.swift), [Implicit results](https://github.com/swiftlang/swift/blob/76453fdde1c598a1fa9dd2e3139e422eecb9a1ed/test/expr/unary/do_expr_implicit_last_expr.swift#L1-L10)

Swift 6.4 makes Swift Build the SwiftPM default. SwiftPM's 6.5 work includes package-wide target defaults, flexible generated C headers and caching. The accepted design for build-configuration-conditional dependencies changes the build graph before source compilation. The compiler and package manifest can acquire capabilities on different schedules. Deployment-target compilation conditions and `reasync` macros were rejected. [Swift 6.4 release](https://www.swift.org/blog/swift-6.4-released/), [SE-0540 target defaults](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0540-default-target-settings.md), [SE-0541 package C interop](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0541-flexible-swift-c-interoperability-for-packages.md), [SE-0547 compilation caching](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0547-swiftpm-compilation-caching.md), [SE-0560 conditional dependencies](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0560-swiftpm-build-configuration-conditional-target-dependencies.md), [SE-0554 deployment conditions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0554-deployment-target-conditional-compilation.md), [SE-0533 reasync macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0533-reasync-macros.md)

| [INDEX] | [ACTIVE_CHANGE]                         | [STATUS_AND_CONSEQUENCE_ON_DECEMBER_19]                                                                                                                                                                                                                                                                                                              |
| :-----: | :-------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `@once` and `@callable(once)`           | Review design, with experimental `OnceFunctions`. Each call consumes the function. `@once` additionally rejects dropping the function on a reachable path. A function can own a move-only capture. [SE-0571](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0571-called-once-functions.md)                                         |
|  [02]   | Interior mutation                       | Review design with a main implementation. A borrowing receiver can access a `Cell` or `ConstCell` under its ownership contract. Inter-thread synchronization remains a separate operation. [SE-0556](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md), [Implementation](https://github.com/swiftlang/swift/pull/92786) |
|  [03]   | C fixed arrays                          | In review. `ImportInlineArrays` on main, `ModernImportedCArrays` on the 6.5 branch, imports a fixed array member as an inline array given a sufficient deployment target. [SE-0573](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0573-import-inline-arrays.md)                                                                   |
|  [04]   | Synchronous task handlers               | In review with an open implementation. Synchronous code running under a task can install cancellation or escalation handlers, for example around a foreign call. [SE-0574](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0574-sync-cancellation-escalation-handlers.md)                                                           |
|  [05]   | Relaxed floating-point operators        | Accepted with modifications, with an open implementation. Selected reassociation and contraction follow from operators used in the expression. [SE-0567](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0567-relaxed-floating-point-operators.md)                                                                                  |
|  [06]   | `TopLevelEncoder` and `TopLevelDecoder` | Accepted move from Combine to the standard library, enabling generic format-independent APIs after implementation and deployment. [SE-0569 acceptance](https://forums.swift.org/t/accepted-se-0569-move-toplevelencoder-and-topleveldecoder-to-the-standard-library/91702)                                                                           |

Main's post-6.5 changes preserve evaluation of discarded mutable expressions with effects, including a trapping force unwrap. Swift 6.5 separately diagnoses forward references to stored script globals while ordinary globals retain lazy initialization. [Main changelog](https://github.com/swiftlang/swift/blob/main/CHANGELOG.md), [6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

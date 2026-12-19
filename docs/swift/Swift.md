# Swift

The stable toolchain is Swift 6.4.4 as of December 19, 2026. Swift 6.5 is a release branch with development snapshots. The `main` branch has its own snapshots and can enable a feature before the release branch does. Compiler support, feature enablement, a public SDK declaration, and a deployable runtime are separate facts. Statuses below identify the source that establishes each one. [Swift 6.4.4 announcement](https://forums.swift.org/t/announcing-swift-6-4-4/91745), [Swift 6.5 release process](https://forums.swift.org/t/swift-6-5-release-process/90442), [Swift.org toolchains](https://www.swift.org/install/macos/)

## Expression forms and representation

A transition function can match domain state, input and an observed fact in one `switch` expression. Associated values keep a revision and its receipt together once a write commits. The successful arm can return a product of the next state and commands for an interpreter. A failure arm can throw a concrete error describing the attempted transition. Using explicit rejection patterns preserves an exhaustiveness diagnostic on new enum cases. A catch-all makes every newly introduced combination inherit the same rejection. Imported resilient enums have a different contract. `@unknown default` handles a future case and still warns about any omitted case visible to the current SDK. [SE-0380 if and switch expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0380-if-switch-expressions.md), [SE-0192 non-exhaustive enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0192-non-exhaustive-enums.md)

`if` and `switch` expressions occupy an initializer, assignment, return, throw or implicit-return position. Bind the result before passing it as a function argument. An arm supplies one expression or terminates by throwing or with a `Never` expression. A contextual result type lets each arm resolve leading-dot members and literals without requiring inference across arms. Use `if case` or `guard case` when only one shape matters. In `case let (.committed(revision, _), .revoke(requested)) where revision == requested`, binding precedes the guard. An optional pattern such as `case let revision?` opens the optional, and Swift can lift enum-case patterns over optional subjects. [Swift expression grammar](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/expressions/), [Swift pattern grammar](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/patterns/)

| Representation | Invariant and scope |
| --- | --- |
| `enum Phase` with associated values | One runtime case and its data. Replay, decoding and inspection can discover the phase |
| `Batch<Collecting>` and `Batch<Finished>` | Same generic family, different available operations through constrained extensions. Stage requires no stored discriminator |
| `consuming func finish() -> Batch<Finished>` on `Batch<Stage>: ~Copyable` | Ends ownership of the collecting value and transfers its storage to the finished value. Copyable stages permit duplication |
| `Handle<Kind>` with slot, generation and arena identity | Type parameter separates resource kinds. Generation distinguishes slot reuse. Arena identity distinguishes two owners of the same kind |
| `WritableKeyPath<Root, Value>` | Carries a typed structural projection. Authorization to change that field remains a separate value or capability |

A constructor can establish a domain invariant once. A synthesized `Decodable` initializer can assign a stored representation without calling a domain constructor, so an invariant-owning type needs a decoding path that shares the constructor’s rule. A phantom stage describes a fact known at the call site. An enum carries a fact learned at runtime. Both can coexist, with a consuming transition converting a uniquely owned stage into a persisted enum case. [SE-0390 noncopyable structs and enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md), [Encoding and decoding custom types](https://developer.apple.com/documentation/foundation/encoding-and-decoding-custom-types)

## Algebras, interpreters and traversal

A filter with both local and remote execution has two extensibility axes. An initial encoding exposes one recursive enum whose cases optimizers, compilers and serializers can inspect. A final encoding exposes an algebra whose interpreters pick a representation via an associated type. A generic method on `Criterion` makes each composed criterion work for every algebra. A planner constructs a syntax tree, while the evaluator can compose short-circuiting functions directly.

```swift
struct Sample {
    let voltage: Double
    let temperature: Double
    let calibrated: Bool
}

enum Metric {
    case voltage, temperature

    var projection: KeyPath<Sample, Double> {
        switch self {
        case .voltage: \.voltage
        case .temperature: \.temperature
        }
    }
}

protocol FilterAlgebra {
    associatedtype Clause

    func atLeast(_ metric: Metric, _ bound: Double) -> Clause
    func calibrated() -> Clause
    func both(_ left: Clause, _ right: Clause) -> Clause
}

protocol Criterion {
    func interpret<A: FilterAlgebra>(_ algebra: A) -> A.Clause
}

struct Threshold: Criterion {
    let metric: Metric
    let bound: Double

    func interpret<A: FilterAlgebra>(_ algebra: A) -> A.Clause {
        algebra.atLeast(metric, bound)
    }
}

struct Calibrated: Criterion {
    func interpret<A: FilterAlgebra>(_ algebra: A) -> A.Clause {
        algebra.calibrated()
    }
}

struct Both<L: Criterion, R: Criterion>: Criterion {
    let left: L
    let right: R

    func interpret<A: FilterAlgebra>(_ algebra: A) -> A.Clause {
        algebra.both(left.interpret(algebra), right.interpret(algebra))
    }
}

struct Evaluate: FilterAlgebra {
    typealias Clause = (Sample) -> Bool

    func atLeast(_ metric: Metric, _ bound: Double) -> Clause {
        { $0[keyPath: metric.projection] >= bound }
    }

    func calibrated() -> Clause { \.calibrated }

    func both(_ left: @escaping Clause, _ right: @escaping Clause) -> Clause {
        { left($0) && right($0) }
    }
}

indirect enum Query {
    case threshold(Metric, Double)
    case calibration
    case conjunction(Self, Self)
}

struct Plan: FilterAlgebra {
    func atLeast(_ metric: Metric, _ bound: Double) -> Query { .threshold(metric, bound) }
    func calibrated() -> Query { .calibration }
    func both(_ left: Query, _ right: Query) -> Query { .conjunction(left, right) }
}

func admission(voltage: Double) -> some Criterion {
    Both(left: Calibrated(), right: Threshold(metric: .voltage, bound: voltage))
}
```

Calling `admission(voltage: floor).interpret(Evaluate())` builds a closure that skips the voltage read when calibration fails. Interpreting the same criterion with `Plan()` yields a tree a remote backend can normalize or parameterize. Such rewrites must preserve observable results, including the backend’s treatment of nulls and NaNs. A metric case determines both its schema identity and its projection. If the domain needs an open metric set, an abstract witness can store both under a construction policy that correlates them. Adding an algebra primitive changes every interpreter. Adding a derived composition uses existing operations. Swift can express one result sort through `A.Clause` or several through distinct associated types. An algebra that needs arbitrary type-indexed associated constructors must choose a representation Swift can name. [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf), [Foundation predicate expression types](https://github.com/swiftlang/swift-foundation/tree/main/Sources/FoundationEssentials/Predicate)

A fold over an initial encoding removes the recursion from a consumer’s interface. If the conjunction arm first recursively computes both child results and then passes them to a callback, a Boolean callback has already lost short-circuit control. Give the operation deferred children or write an interpreter whose conjunction arm controls when each child runs. A tree with adversarial depth benefits from an explicit worklist, which also makes traversal resumable. An unfold generates the next node or element from a seed and successor. A scan exposes intermediate accumulations. A traverse reconstructs the original shape under a specified effect and error policy. [Swift Sequence source](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Sequence.swift), [Swift Algorithms](https://github.com/apple/swift-algorithms)

Producer fusion and consumer fusion solve different allocations. A lazy projected sequence avoids an intermediate array and repeats its projection on another traversal. A product of two consumers advances both accumulators on a single input pull. A contravariant input adapter `(Source) -> Input` belongs outside that product so both steps share one projection. Place a filter before the projection to inspect untouched source fields. Expose a separate completion operation for a stage holding a partial batch, and give a short-circuiting step a `continue` or `done` result so its driver can stop pulling. Parallel reduction additionally requires a lawful combine operation and a grouping policy. Ordinary floating-point addition changes with reassociation. [Swift lazy sequence source](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/LazySequence.swift), [Swift Algorithms](https://github.com/apple/swift-algorithms)

| Operation | Representation consequence |
| --- | --- |
| Adjacent chunking and global grouping | Adjacent runs can stream. One group per distinct key requires keyed state and an ordering contract |
| Partition point and stable top-`k` | Binary search needs a monotone predicate and efficient index displacement. Bounded heap selection needs an explicit tie order |
| Overlapping windows | Count windows depend on index category and tail policy. Time windows need state for eviction and out-of-order events |
| Normalized matching | Folding and normalization can change length. Track originating ranges if matches must address the original text |
| Borrowed slices | `Substring` and `ArraySlice` can retain large owners. `Span` bounds access to the owner’s lifetime |

A regex literal or RegexBuilder composition can preserve captures in `Regex<Output>`. Runtime construction gives `Regex<AnyRegexOutput>` when capture shape is unknown. Captured ranges refer to the input’s indices. A UTF-8 byte offset, UTF-16 code-unit offset, Unicode scalar and extended grapheme cluster are different coordinate systems even when a run of ASCII makes them coincide. [SE-0350 Regex type](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0350-regex-type-overview.md), [SE-0351 RegexBuilder](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0351-regex-builder.md), [Swift strings and characters](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/stringsandcharacters/)

## Generic identity and witness selection

| Form | Type choice and surviving relationships |
| --- | --- |
| `func read<R: Reader>(_ source: R)` | Caller chooses `R`. Repeating `R` or `R.Value` makes identity and associated-type equality part of the signature |
| `func read(_ source: some Reader<Packet>)` | Caller chooses an implicit generic parameter. Another `some` parameter introduces a separate identity |
| `func makeReader() -> some Reader<Packet>` | Callee chooses one underlying type per generic substitution. Callers retain opaque identity and the `Value == Packet` relation |
| `any Reader<Packet>` | Each runtime value supplies a concrete conformer and its witnesses. A collection can mix conformers while retaining the same `Value` equality |

An adaptor `MappedReader<Base, Output>` stores a concrete `Base: Reader` and a function `(Base.Value) -> Output`. Returning `some Reader<Output>` keeps the relation in the API and hides the nested adaptor type. Each read can invoke the function again. Memoization changes evaluation and introduces identity and invalidation. A factory with two closed alternatives can return one conforming enum under `some Reader<Packet>`. A growing registry can store `any Reader<Packet>`. When the registry also needs a cache key or an argument adaptation, a custom eraser can own that additional behavior. [SE-0244 opaque results](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0244-opaque-result-types.md), [SE-0346 primary associated types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0346-light-weight-same-type-syntax.md), [SE-0353 constrained existentials](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0353-constrained-existential-types.md)

Implicitly opening an existential gives one call a fresh abstract identity for the contained type. Two existential operands can have unrelated identities even when both expose the same associated type. Matching `Value` witnesses does not prove matching `Self`. A generic function that returns an invariant `Envelope<R>` can prevent opening when its result must escape as a type the caller can express. An existential appearing as a covariant result can often be erased. `any P.Type` holds the metatype of a conformer, while `(any P).Type` describes the metatype of the container type and has the value `(any P).self`. [SE-0335 existential syntax](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0335-existential-any.md), [SE-0352 implicitly opened existentials](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0352-implicit-open-existentials.md)

A declaration in a protocol requirement occupies a witness slot. A same-named extension-only member is selected from the static type at the call site. Overloading a member under `where Element: Hashable` supplies an operation for a subset of a generic family. Conditional conformance supplies a witness table for that subset so generic consumers can ask for the conformance itself. Swift chooses a witness when it forms a conformance. Specializing a generic caller later can remove dispatch but does not re-run overload selection for that caller’s source. `RandomAccessCollection` refines the cost of index displacement, which makes logarithmic partition search meaningful. General `Collection` still gives reusable indices and multipass iteration, while a `Sequence` can be single-pass. [SE-0143 conditional conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0143-conditional-conformances.md), [Swift collection requirements](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/core/Collection.swift)

Swift 6.4 accepts `some P?` and `any P?` as optional opaque and existential forms. `Module::Type` selects a declaration through a module when member lookup on a same-named type would be ambiguous. This source disambiguation differs from SwiftPM module aliases, which rename a module in a dependency graph. The optional forms still obey the corresponding opaque or existential type rules when an optional contains a value. [SE-0521 optional opaque and existential types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0521-improved-optional-opaque-and-any.md), [SE-0491 module selectors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0491-module-selectors.md), [SE-0339 module aliasing](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0339-module-aliasing-for-disambiguation.md)

## Parameter packs and compile-time values

An expansion pattern substitutes one element of each referenced pack per position. Mentioning two packs in one pattern imposes a same-shape requirement on their lengths. Reusing the same pack positions in a projection and its transform preserves heterogeneous argument relationships from the call to the result.

```swift
struct Field<Root, Input, Output> {
    let path: KeyPath<Root, Input>
    let transform: (Input) -> Output

    func read(_ root: Root) -> Output {
        transform(root[keyPath: path])
    }
}

func project<Root, each Input, each Output>(
    _ root: Root,
    _ fields: repeat Field<Root, each Input, each Output>
) -> (repeat each Output) {
    (repeat (each fields).read(root))
}
```

`project` can return a tuple of a normalized `String`, converted `Double` and classified enum with a different field declaration at each position. Arrays or erased heterogeneous storage discard those positional relationships. `for result in repeat each results` exposes one abstract position at a time. Use pack iteration when an early `return` must stop evaluating the remaining expansion or when aggregating a homogeneous failure type from heterogeneous `Result` inputs. A subsequent `(repeat try (each results).get())` reconstructs the success tuple once the failures are accounted for. An expansion of `try get()` alone chooses first failure in evaluation order. [SE-0393 parameter packs](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0393-parameter-packs.md), [SE-0398 variadic generic types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0398-variadic-types.md), [SE-0408 pack iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0408-pack-iteration.md)

`struct Stripe<let width: Int, Element>` can relate an input and output `InlineArray<width, Element>`. The fixed extent participates in type identity and storage layout. The alternate spelling `[4 of Float]` names an inline array. Inline storage belongs to the enclosing representation, which can itself be heap allocated. Arbitrary runtime dimensions belong in value-level storage, and integer generics do not provide general arithmetic over generic dimensions. SE-0531 describes compiler-evaluated literal expressions in contexts including enum raw values, section initializers and parenthesized integer generic arguments. The compiler feature registry still lists `LiteralExpressions` as experimental. Treat a documented literal expression and symbolic arithmetic on generic parameters as different capabilities. [SE-0452 integer generics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md), [SE-0453 InlineArray](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md), [SE-0531 literal expressions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0531-literal-expressions.md), [Main feature registry](https://github.com/swiftlang/swift/blob/main/include/swift/Basic/Features.def)

## Result builders, macro roles and synthesized behavior

A result builder elaborates an expression block into an ordinary value. Its calls can preserve a static product, construct an inspectable tree or fuse to an executable function. The initial `buildPartialBlock(first:)` and subsequent `buildPartialBlock(accumulated:next:)` can return `Both<Accumulated, Next>`, making each stage’s type explicit. Repeated prefix-array concatenation can become quadratic. A nested generic product can expand downstream specialization. `buildExpression` receives an already evaluated argument, so a compiler or scheduler that needs deferred execution must receive descriptions. [SE-0289 result builders](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0289-result-builders.md), [SE-0348 partial blocks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0348-buildpartialblock.md)

| Elaboration | Contract |
| --- | --- |
| `buildExpression` | Lifts an input and supplies local type context before combination |
| `buildEither(first:)` and `buildEither(second:)` | Encode heterogeneous branch components in one statically typed choice |
| `buildOptional` and `buildArray` | Encode absence and runtime iteration. A loop contributes a homogeneous array of components |
| `buildLimitedAvailability` | Transforms a branch before its unavailable underlying type escapes the guarded context |
| `buildFinalResult` | Changes representation after combination. The accumulated component and returned product can differ |

SE-0566’s accepted design adds inference of generic arguments in a result-builder attribute. Its linked compiler implementation is still open as of the snapshot date. Keep explicit generic arguments where a released compiler requires them. [SE-0566 and implementation status](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0566-infer-result-builder-generics.md), [Swift compiler PR](https://github.com/swiftlang/swift/pull/86209)

A freestanding expression macro expands in a type-checked expression position, and a freestanding declaration macro introduces declarations. Attached `peer`, `member`, `memberAttribute`, `accessor` and `extension` roles place generated syntax at different declaration sites. A macro can describe bounded generated names with `named`, `prefixed` or `suffixed`. `arbitrary` broadens lookup obligations. `#externalMacro(module:type:)` points to the compiler plug-in. The plug-in receives syntactic nodes and expansion context. It can use `makeUniqueName` for helpers and issue anchored diagnostics through `SwiftDiagnostics`. The expanded code can ask the compiler to prove payload conformances through ordinary generic constraints. A tag-based codec macro can diagnose duplicate literal tags from syntax, then emit one exhaustive switch and normal conformance witnesses. Changing generated tags changes the wire contract. [SE-0382 expression macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0382-expression-macros.md), [SE-0389 attached macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0389-attached-macros.md), [SE-0402 extension macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0402-extension-macros.md), [SwiftSyntax](https://github.com/swiftlang/swift-syntax)

A property wrapper defines storage and the `wrappedValue` and `projectedValue` access contracts. An accessor macro can instead synthesize access over ordinary members, as `@Observable` does with observation registration and mutation instrumentation. `@ObservationIgnored` excludes storage from generated tracking. Choosing an actor, making mutations transactional across several fields, and choosing a loss or coalescing policy for consumers are separate decisions. Swift 6.4 extends Observation with continuous and fine-grained tracking facilities. [SE-0258 property wrappers](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0258-property-wrappers.md), [SE-0395 Observation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0395-observability.md), [SE-0506 advanced observation tracking](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0506-advanced-observation-tracking.md)

## Ownership, borrowing and lifetime dependence

Swift tracks duplication, storage access and escape independently. A generic `T: ~Copyable` suppresses the implicit `Copyable` requirement and permits either kind of argument. A nominal type declared `~Copyable` can expose a conditional `Copyable` conformance for copyable payloads where the layout and rules permit it. A noncopyable wrapper can represent one owner of a native handle. External aliases to the native resource remain possible. `~Escapable` suppresses a separate default requirement and supports values with scoped lifetimes. A `Span` can itself be copyable, with every copy constrained by its owner’s lifetime. [SE-0377 parameter ownership](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md), [SE-0390 noncopyable values](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md), [SE-0446 nonescapable types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md)

| Form | What the compiler tracks |
| --- | --- |
| `borrowing T` / `borrowing func` | A read-use scope, including derived borrows. An explicit copy can create a separately owned value where `T: Copyable` |
| `consuming T` / `consuming func` | Callee owns the value. A copyable caller argument can be duplicated when the caller still needs it |
| `consume value` / `copy value` | Explicit end of one binding’s current value or duplication under the type’s copy contract |
| `inout T` | Exclusive mutable access to a storage location with writeback semantics |
| `Optional.take()` | Transfers the payload out, replacing the container with `nil` |
| `Ref<T>` / `MutableRef<T>` | Swift 6.4 first-class lifetime-dependent read or exclusive mutable projections to individual values |

A field can be partially consumed where supported, leaving its containing storage partially initialized until the field is reinitialized. The destructor matters because an ordinary `deinit` can rely on stored parts still being present. SE-0544’s accepted rule permits mutation and consumption from noncopyable `deinit` under definite-initialization rules. Its implementation merged to `main`. `discard self` provides a separate way to bypass a destructor from a consuming method while retaining field destruction semantics. Swift 6.4 also adds nonconsuming optional access for noncopyable payloads. Pattern matching, scoped access and taking ownership answer different questions. [SE-0429 partial consumption](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0429-partial-consumption.md), [SE-0544 mutation and consumption in deinit](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md), [SE-0532 Optional improvements](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0532-optional-noncopyable-improvements.md), [SE-0519 Ref and MutableRef](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md)

Existing standard-library views use lifetime dependence even when the consumer enables no experimental source feature. Custom annotations remain experimental. In the compiler’s `Lifetimes` implementation, `@_lifetime(borrow source)` ties a result to a new read-borrow scope on a source. `@_lifetime(&source)` ties it to an exclusive mutable access. `@_lifetime(copy source)` propagates the existing origins of a nonescapable input, which suits a subview of a view. It need not bind the result to the intermediate local that briefly holds the input view. An optional `target:` selects an `inout` output instead of the function result. Some standard-library interfaces serialize the `@lifetime` spelling. The compiler chooses default dependencies at declaration time, including same-type propagation for a nonescapable input and result. Same-type specialization at a call site cannot fix an ambiguous or invalid declaration. [Lifetime annotation reference](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/LifetimeAnnotation.md), [Lifetime dependencies proposal](https://github.com/swiftlang/swift-evolution/pull/2750)

SE-0572 casts add conditional ownership transfer. `value is Concrete` borrows. `if let concrete = value as? Concrete` can consume a noncopyable scrutinee on success and leave it usable on failure. Model a move-only dispatcher that hands the fallback the original `any Command & ~Copyable` after a failed cast. Converting the operation to an ordinary copy-producing cast would lose that contract. On December 19, `main` enables this feature by default and lists it under 6.5. The observed `release/6.5.x` registry still lists `NoncopyableCasting` as experimental. Some cast combinations require a newer target runtime. [SE-0572 noncopyable dynamic casting](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0572-dynamic-casting-of-noncopyable-values.md), [Main enablement](https://github.com/swiftlang/swift/pull/95553), [6.5 branch feature registry](https://github.com/swiftlang/swift/blob/release/6.5.x/include/swift/Basic/Features.def)

## Access paths and storage layout

A get/set access can make a temporary and later write it back. In a copy-on-write aggregate, the getter’s temporary can retain the same buffer as the backing storage. Uniqueness can then fail during mutation. Swift 6.4 `borrow` and `mutate` accessors provide direct read and exclusive mutable projections, including noncopyable fields. An accessor requiring a temporary, deferred writeback or cleanup can use a yielding coroutine. `_read` and `_modify` are underscored forms used in library source. The accepted public `yielding borrow` and `yielding mutate` spellings have a partial experimental implementation behind `CoroutineAccessors`. [SE-0507 borrow and mutate](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md), [SE-0474 yielding accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0474-yielding-accessors.md)

| Access form | Point of control |
| --- | --- |
| `get async throws(E)` | Read-only accessor can suspend and report a typed failure. Mutation remains a separately modeled operation |
| `mutating get` / `nonmutating set` | Read can mutate a value receiver. Write can use reference-backed or external state without replacing the binding |
| `init` accessor and `@storageRestrictions` | Definite initialization can initialize backing fields through a computed property |
| Borrowing subscript arguments | Swift 6.5 implements ownership modifiers such as `borrowing` for addressing a projection without transferring a move-only handle |
| `swapAt(i, j)` | One collection modification can govern two indices. `swap(&a[i], &a[j])` can overlap two accesses rooted at one array |

Exclusivity follows the actual access path. A direct mutable field projection can be cut off by an outer getter/setter using a temporary. The compiler can diagnose visible overlapping accesses and can use runtime enforcement for others. An arena lookup that temporarily extracts a resource and lends it to a throwing closure has a writeback obligation on both normal and exceptional exit. A borrowing projection avoids extraction when the backing representation can lend the actual storage. [SE-0176 exclusivity](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0176-enforce-exclusive-access-to-memory.md), [SE-0400 init accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0400-init-accessors.md), [SE-0562 subscript ownership](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0562-subscript-ownership-parameters.md)

| Owner or view | What varies |
| --- | --- |
| `Array` and `ContiguousArray` | Copy-on-write value owners. Native contiguity and Objective-C bridging have different guarantees |
| `InlineArray<let count: Int, Element>` | Elements inline in their owning value. Static extent can enable specialization and copying a value can copy all elements |
| `UniqueArray` / `UniqueBox` | Exclusive growable storage or one unique allocation. A growth operation can move noncopyable elements |
| `_RigidArray` | The standard library uses this runtime-extent backing type internally. SE-0527 describes `RigidArray` publicly in the design |
| `Span` / `MutableSpan` | Borrowed or exclusive mutable access to initialized contiguous elements |
| `RawSpan` / `MutableRawSpan` / `UTF8Span` | Byte access, exclusive byte access or a UTF-8 view. Element validity, encoding and byte order remain distinct |
| `OutputSpan` | Tracks live initialization in output storage. Uninitialized tail bytes cannot be treated as initialized elements |
| `ManagedBuffer` | ARC-managed class with header and tail elements. Its owner controls COW, initialization and destruction |
| `Deque`, `Heap`, `OrderedDictionary`, `TreeDictionary`, `RangeSet` | Ring storage, extremal access, insertion order, shared hash-tree branches or disjoint index ranges |

Swift 6.4 adds `withTemporaryAllocation` with `OutputSpan` or `OutputRawSpan`, and typed safe loading from raw spans for eligible `ConvertibleFromBytes` types. A type’s `BitwiseCopyable` conformance says its valid values permit bitwise copying. It does not make every incoming byte sequence a valid value or fix an external wire format. When decoding a framed byte stream, keep an owned scalar header and give a borrowed payload the buffer’s dependency. Validate the payload count against the remaining bytes before projecting, and interpret multi-byte fields in the protocol’s byte order. Reserve capacity before creating a view when a later append can invalidate that view through movement or exclusivity. A COW owner can avoid a copy with `isKnownUniquelyReferenced` only under a valid exclusive mutation design. [SE-0524 temporary spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md), [SE-0525 safe raw loading](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md), [SE-0527 arrays](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0527-rigidarray-uniquearray.md), [Swift Collections](https://github.com/apple/swift-collections)

`Iterable` and `BorrowingIteratorProtocol<Element, Failure>` in Swift 6.4 let a loop borrow elements while preserving an element type that can be noncopyable or nonescapable and a typed error from iteration. An iterator can expose a projection whose validity depends on the current cursor and ends on advancement. A consumer can derive an owned summary immediately or retain a view only where the iterator’s contract permits it. The `skip(by: &remaining)` overload accepted with modifications reports residual distance on success and error, making partial progress explicit for retry. Its implementation merged to `main` on December 18. [SE-0516 borrowing iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md), [SE-0555 residual skip count](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0555-iterable-inout-skip.md), [Main implementation](https://github.com/swiftlang/swift/pull/92109)

On the 6.5 branch, `Span(ofOne:)` and `MutableSpan(ofOne:)` project an existing value in place, including a noncopyable element. `RawSpan(bytesOf:)` and `MutableRawSpan(bytesOf:)` form corresponding byte views subject to their element constraints. `MutableSpan.updateAll(copying:)` requires matching extents. `updateSubrange(_:moving:)` replaces initialized destination elements with owned values taken from an `OutputSpan`. `updateElements(startingAt:copyingAll:)` reports progress through its index as it copies an `Iterable`, so partial failure can leave an initialized prefix already replaced. `Hasher.combine(bytes:)` accepts a `RawSpan`, with hashing semantics intended for hashed collections. `InlineArray` gains conditional `Hashable`. [SE-0551 singleton spans](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0551-span-of-one.md), [SE-0558 bulk updates](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md), [SE-0557 Hasher](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0557-hasher-rawspan-primitive.md), [SE-0543 InlineArray hashing](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md)

## Typed failure, isolation and transfer

`throws(E)` preserves an error type through generic operations, including a function parameter of type `() throws(E) -> T`. Substituting `Never` removes the effect and the call-site `try`. A plain `throws` is `throws(any Error)`. `rethrows` ties permitted propagation to throwing parameters under its body rules. A generic typed throw additionally names the error when a transformation stores it as `Result<T, E>`. `do throws(E)` supplies a contextual error for inference and catch patterns. A guarded catch covers only the cases that satisfy its predicate. Cancellation remains a separate effect policy. An API with a closed error type must decide whether cancellation becomes a case, returns a value or stays observable in task state. [SE-0413 typed throws](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md)

Swift 6.4’s async `Result(catching:)` can capture each typed outcome inside its own structured child. The join then observes the product while preserving each error’s type and provenance. A caller can treat a missing primary manifest and corrupt secondary index separately, or implement one precedence rule in a switch over the two results.

```swift
func loadBoth<L: Sendable, R: Sendable, LE: Error, RE: Error>(
    _ left: @escaping @Sendable () async throws(LE) -> L,
    _ right: @escaping @Sendable () async throws(RE) -> R
) async -> (Result<L, LE>, Result<R, RE>) {
    async let a = Result(catching: left)
    async let b = Result(catching: right)
    return await (a, b)
}
```

One error type plus a tuple of `try result.get()` calls gives immediate left-first failure after the join. A switch can preserve both failures, or reconcile operation and cleanup outcomes while keeping a successful value when cleanup succeeds. A throwing task group can instead act on observed completion order. Throwing out of its body cancels and joins remaining children. Handling a child’s error inside the body lets the operation set a different policy. [SE-0317 async let](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0317-async-let.md), [SE-0304 structured concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md), [SE-0530 async Result](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0530-async-result-support.md)

| Declaration | Contract |
| --- | --- |
| `nonisolated(nonsending) func f() async` | Runs with the caller’s isolation. `NonisolatedNonsendingByDefault` gives plain nonisolated async declarations the same default |
| `@concurrent func f() async` | Switches off actor isolation to concurrent execution. Crossing values must satisfy isolation rules |
| `isolated actor: A` | Brings one actor’s isolation into a function. `isolated (any Actor)? = #isolation` can carry the caller’s optional isolation |
| `@isolated(any) () async -> T` | Function value carries its dynamic isolation. `@Sendable` separately constrains safe transfer of the function |
| `T: @MainActor P` | Isolates use of the conformance. `SendableMetatype` and isolation of instance operations express different obligations |
| `sending T` | Transfers an isolation region when the compiler can prove the necessary disconnection. Subsequent access through an alias can invalidate the transfer |
| `@unchecked Sendable` / `nonisolated(unsafe)` | Replace compiler evidence with a programmer-supplied invariant. `@preconcurrency` adjusts migration diagnostics rather than callback scheduling |

Swift 6.4’s `~Sendable` type annotation suppresses inferred `Sendable`. An unavailable conformance inherited by a class hierarchy can prevent a subclass from adding its own conformance. Explicit suppression expresses the base class’s design while allowing a synchronized subclass to declare its own contract. [SE-0518 tilde Sendable](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0518-tilde-sendable.md)

Region-based isolation reasons about potential aliasing, including when a local non-sendable object is connected to actor-owned storage. `sending` one binding can transfer an entire disconnected region and preclude uses through its aliases. In the 6.5 branch source, `Synchronization.Disconnected<Value>` turns the transfer proof into an owned, noncopyable, sendable wrapper. Its initializer takes a `sending` value, and its extraction returns a `sending` value, allowing the intermediate region to be stored as data. It cannot recover an exclusive transferable region from an object that remains aliased in the sender. [SE-0414 region-based isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md), [SE-0430 transferring parameters and results](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md), [SE-0538 Disconnected](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0538-disconnected.md), [6.5 branch implementation](https://github.com/swiftlang/swift/blob/release/6.5.x/stdlib/public/Synchronization/Disconnected.swift)

An actor serializes isolated work between suspension points. A cache that deduplicates requests can store `.pending(Reservation, Work)` or `.present(Value)`. Hold the reservation locally across `await work.value` and send its original outcome back to the waiter. Publish success or remove a failed entry only when the pending slot still owns that same reservation. Invalidation followed by a new load can therefore leave old waiters with their result while preventing stale publication. Cancelling a single waiter is a different policy from cancelling the shared work. Reference identity on an immutable reservation is sufficient when the only relation is whether this outstanding generation matches the current slot. [SE-0306 actors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md), [SE-0461 async isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md), [SE-0470 isolated conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0470-isolated-conformances.md)

## Task lifetimes, cancellation and registration

Structured children belong to their enclosing scope. An `async let` left unused is cancelled and joined on exit. A task group can create a dynamic set of children, read results in completion order and use `addTaskUnlessCancelled` to avoid spawning after cancellation. Discarding groups avoid retaining successful results and have distinct throwing-child handling. `Task { … }` forms an unstructured task with inherited context as its initializer specifies. `Task.detached` does not inherit the caller’s actor and task-local values by default. Swift 6.2’s `Task.immediate` can execute synchronously in its caller’s context before returning a handle. The 6.5 branch provides `Task.ID`, `Task.id` and `Task.currentID` for correlation without retaining a typed result-bearing handle. Scheduling, lifetime, isolation and identity are separate properties. [SE-0304 structured concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md), [SE-0472 immediate tasks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0472-task-start-synchronously-on-caller-context.md), [6.5 Task source](https://github.com/swiftlang/swift/blob/release/6.5.x/stdlib/public/Concurrency/Task.swift)

Cancellation changes cooperative task state. A timeout child can cancel its sibling and still wait forever if that sibling waits for an unresumed continuation. Cancellation handlers can run before or concurrently with operation setup. Model a callback bridge through transitions over waiter availability, registration token and terminal result. Registration can finish after synchronous completion. Cancellation can arrive before a token. A lock-protected transition can take the unique resumption capability and return an action to run outside the lock. If cancellation wins before registration, dispatch cancellation when the delayed token arrives. If no waiter exists when the terminal event wins, store that outcome until installation. `CheckedContinuation` supplies dynamic diagnostics, while Swift 6.4’s typed noncopyable `Continuation<Value, Failure>` makes the resumption capability single-owner. Neither supplies a foreign cancellation acknowledgment. [SE-0300 continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0300-continuation.md), [SE-0528 noncopyable continuation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md)

The 6.5 branch splits resumption from waiting. The async `withContinuation(of:)` body receives a `Continuation` to register and a `ContinuationWaiter` whose `wait(onCancel:)` can install a now-valid cancellation handler. A completion can still occur during registration. `resumeSynchronously` can run the suspended task inline if its serial executor accepts the offered context. Release locks and restore invariants before invoking a resumption that can enter client code. A priority escalation handler is called at installation with current priority as both arguments. This closes the race between reading the priority used during registration and installing a handler for future escalation. [SE-0564 split continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

Swift 6.4 allows asynchronous `defer` and supplies `withTaskCancellationShield` for cleanup that must continue through enclosing cancellation. A defer waits for cleanup on scope exit. When cleanup also throws and both causes matter, collect explicit outcomes and combine them as data. Swift 6.5 `withTaskCancellationScope` lets a nested operation observe and initiate scoped cancellation while preserving the surrounding task identity. `withDeadline(in:)` cancels its scoped operation, and a nearer enclosing or nested deadline wins. Cooperation still determines when the operation returns. Preserve one clock instant across retries when they share a budget. `ContinuousClock` includes system sleep, while `SuspendingClock` excludes it. Each instant belongs to its clock type. [SE-0493 async defer](https://www.swift.org/blog/swift-6.4-released/), [SE-0504 shields](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md), [SE-0568 cancellation scopes](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0568-task-cancellation-scopes.md), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

## Async delivery and executor contracts

`AsyncSequence<Element, Failure>` exposes suspension at the iterator and can preserve failure type. `next(isolation:)` uses caller isolation to support operations on a non-sendable iterator without an unnecessary isolation crossing. A callback-driven `AsyncStream.Continuation.yield` returns a `YieldResult` for enqueuing, dropping or termination. Its synchronous caller does not suspend to await demand. `AsyncChannel.send` in Swift Async Algorithms can suspend its producer. Broadcast needs per-subscriber state, with a retention or eviction rule for a slow reader. `onTermination` can unregister upstream and must work with the context that actually calls it. Use `finish()` for stream termination. A sentinel element in a dropping queue can disappear with ordinary data. [SE-0314 AsyncStream](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0314-async-stream.md), [SE-0421 generalized async iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0421-generalize-async-sequence.md), [Swift Async Algorithms](https://github.com/apple/swift-async-algorithms)

`SerialExecutor` promises serial execution and can interoperate with an existing event loop. A returned `UnownedSerialExecutor` does not keep the executor alive. An `ExecutorJob` is owned work that must be enqueued and run under its execution contract. `assumeIsolated` tests whether execution is already on the required isolation and performs no hop. Custom `checkIsolated` and `isIsolatingCurrentContext` support runtime agreement when code arrives from outside Swift’s scheduler. A `TaskExecutor` preference chooses a scheduling resource for eligible work, subject to actor isolation’s executor requirements. Serial execution can move between physical threads. Blocking a cooperative worker on work that requires the same workers can deadlock. [SE-0392 custom actor executors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md), [SE-0417 executor preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md), [SE-0471 runtime executor isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0471-SerialExecutor-isIsolated.md)

A synchronous `Mutex<Value>.withLock` makes a multi-field transition exclusive and can return an owned action for execution after unlocking. An `Atomic<Value>` protects one atomic state transition and exposes memory-ordering parameters. Publishing separately initialized state involves a release and an acquiring observation of that publication. Relaxed atomicity on one location supplies no ordering for unrelated values. An `AsyncSequence` relay can use a lock or actor for ordinals, subscribers, retention and terminal state as one invariant, and send notifications outside that state mutation. [SE-0433 Mutex](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md), [SE-0410 atomic operations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0410-atomics.md)

## Distributed isolation and remote invocation

A `distributed actor` reference can be local or remote. Calls to its `distributed func` and eligible distributed computed members use `try await` from a location-transparent caller, even when the local implementation neither suspends nor throws. Actor-isolated code on the local instance can call its isolated methods directly. `whenLocal` provides a conditional local path with an isolated receiver. Outside that context, `id` and `actorSystem` are usable without fetching actor storage. Resolving an identity through `resolve(id:using:)` lets the system locate a local instance or construct a remote reference. Distributed isolation constrains which methods are remotely callable and which types meet the actor system’s serialization requirements. [SE-0336 distributed actor isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0336-distributed-actor-isolation.md), [Distributed actor implementation](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/stdlib/public/Distributed/DistributedActor.swift)

`DistributedActorSystem` owns ID assignment, readiness and resignation, invocation encoding, target dispatch and transport. A synthesized remote thunk supplies a `RemoteCallTarget`, arguments, generic substitutions and type information to an invocation encoder. `remoteCall` or `remoteCallVoid` sends it. A receiving system decodes, resolves the destination and runs `executeDistributedTarget` with a result handler. Full Swift and Embedded Swift can use different invocation machinery. Swift’s typed method boundary does not imply a stable cross-version RPC identifier or a schema negotiation protocol. If peers deploy independently, version the wire contract separately from Swift’s declaration layout. [SE-0344 distributed actor runtime](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0344-distributed-actor-runtime.md), [DistributedActorSystem source](https://github.com/swiftlang/swift/blob/main/stdlib/public/Distributed/DistributedActorSystem.swift), [SE-0428 distributed protocol resolution](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0428-resolve-distributed-actor-protocols.md)

For a distributed reservation, let `reserve(requestID:quantity:)` return a domain decision and throw transport or execution failure. A lost response can follow a committed reservation. Repeating the same request ID lets the receiving actor consult its deduplication and committed outcome state. Actor isolation serializes a local transition, and the application’s persistence boundary determines whether the deduplication entry and reservation survive a crash together. A task deadline stops the client waiting when adapters cooperate. Remote cancellation still needs an actor-system protocol, and it competes with remote commit independently of local cancellation. [Distributed target invocation](https://github.com/swiftlang/swift/blob/main/stdlib/public/Distributed/DistributedActorSystem.swift), [Swift 6.5 deadline semantics](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

## Constraint solving, SIL and binary evolution

The constraint solver represents overloaded declarations as disjunctions and tracks origin through constraint locators. A long expression can accumulate unrelated overload choices around unconstrained literals, leading-dot members and generic closure results. Give one semantic boundary a contextual type, such as the result of a decoder or the input to an interpreter, to prune the search. The Requirement Machine normalizes and queries generic requirements as a rewrite system. An archetype stands for an abstract type under such a signature. A substitution map supplies concrete types or other archetypes plus conformance evidence. Canonical requirements govern whether two differently spelled constraints express the same relationship. [Swift constraint system](https://github.com/swiftlang/swift/blob/main/include/swift/Sema/ConstraintSystem.h), [Requirement Machine](https://github.com/swiftlang/swift/blob/main/lib/AST/RequirementMachine/RequirementMachine.h), [Implementing Swift Generics](https://download.swift.org/docs/assets/generics.pdf)

| Compiler artifact | Question it answers |
| --- | --- |
| Type metadata and accessor | Which runtime type is this, and how is canonical metadata instantiated at a generic substitution? |
| Conformance descriptor and protocol witness table | Which potential conformance applies, under what conditional requirements, and which implementations and types satisfy it? |
| Value witness table | How does opaque-layout code copy, take, destroy or lay out a value? |
| `witness_method` and `open_existential_*` | Which call uses an abstract witness, and where was the underlying existential identity opened? |
| `partial_apply` and reabstraction thunk | What environment does the closure capture, and which calling conventions require adaptation? |
| `begin_access` / `end_access` | Which storage use has formal exclusivity? |
| `begin_apply` / `end_apply` | Where did a caller begin and finish using a yielding coroutine? |
| `begin_borrow` / `end_borrow`, `mark_dependence` | Which formal borrow and dependency keep a value or projected address valid? |
| `copy_value` / `destroy_value` | Where do ownership SSA lifetimes acquire and end obligations before optimization or lowering? |

Swift lowers to SIL, performs mandatory passes for language invariants, optimizes and then passes SIL to IRGen for LLVM IR, ABI and runtime lowering. SIL’s loadable and address-only forms depend on known layout and abstraction. A small value existential can fit within its inline buffer under a given ABI. Larger or over-aligned values can need separate storage. Specialization and devirtualization can remove allocation, existential or witness overhead when types and definitions are visible. `swiftc -emit-silgen` shows generated SIL, and `swiftc -O -emit-sil` shows what survived the optimized build. Ownership SSA tracks value lifetime independently of formal access duration. [Swift SIL](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), [Ownership SSA](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md), [Swift ABI metadata](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeMetadata.rst), [Swift ABI type layout](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeLayout.rst)

For a stencil kernel, dispatch on storage layout before the pixel loop and instantiate a concrete policy for each layout whose instructions differ. Keep axes used only as scalars in data to bound generic cross-product growth. Swift 6.3 `@specialized(where T == Int)` can create a specialization that the generic entry dispatches to for matching arguments. `@export(implementation)` and `@inlinable` make bodies available to client optimization under their respective contracts. `@usableFromInline` exposes supporting declarations at the ABI without making them ordinary public source API. Client-compiled bodies can preserve behavior from the previous library revision. `@inline(always)` can remove a call and duplicate a large hot region. [SE-0460 specialized functions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md), [Swift 6.3 optimization controls](https://www.swift.org/blog/swift-6.3-released/)

`-enable-library-evolution` permits resilient layouts across module boundaries. A client can use runtime field offsets for a nonfrozen struct and handle new enum cases where evolution permits them. `@frozen` makes layout or case-set knowledge part of the binary contract. A textual `.swiftinterface` gives a compatible client compiler a way to load a module, subject to referenced SDKs and features. A serialized `.swiftmodule` belongs to a compatible compiler format. Module stability, ABI stability and library evolution answer different deployment questions. [Swift library evolution](https://www.swift.org/blog/library-evolution/)

## Native lifetimes, foreign ABI and Embedded Swift

An exported C function needs a concrete symbol and interoperable representations. Swift 6.3 `@c` exports supported declarations, and `@c @implementation` checks Swift against an imported C declaration. `@convention(c)` describes a C-callable function representation without an arbitrary Swift capture environment. For a retained opaque context, `Unmanaged.passRetained` transfers a +1 obligation, `takeRetainedValue()` consumes it into ARC, and `takeUnretainedValue()` reads under an external owner. Store a separate retain for a registered callback or terminate registration before reclaiming the owning context. `withExtendedLifetime` extends a Swift use scope but establishes no continuing contract for an asynchronous foreign caller. ARC and `deinit` can release a resource. A shutdown requiring remote or asynchronous acknowledgment needs an explicit operation. [Swift 6.3 C interoperability](https://www.swift.org/blog/swift-6.3-released/), [Swift ARC](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/automaticreferencecounting/)

A closure capture list evaluates its expressions when forming the closure. Capturing a value snapshot and referencing shared mutable storage preserve different lifetimes. `unowned(unsafe)` removes runtime protection for an expired reference. `MemoryLayout<T>.size`, `.stride` and `.alignment` give value bytes, array-element spacing and placement alignment. A Swift memory image can contain padding and have a different layout or byte order from its wire representation. Use an explicit representation at the boundary and keep Swift-native type or error information inside. `NSError` bridging can expose a stable domain and code for a recoverable Objective-C error instead of requiring clients to parse a message. [Swift value layout](https://github.com/swiftlang/swift/blob/main/docs/ABI/TypeLayout.rst), [Bridging between Swift and NSError](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0112-nserror-bridging.md)

Clang module maps govern imported header boundaries. API notes can refine imported names and nullability without modifying the header. `CF_RETURNS_RETAINED` supplies a Core Foundation ownership convention. C++ importer annotations such as `SWIFT_SHARED_REFERENCE` and Xcode 27’s `SWIFT_REFCOUNTED_PTR` describe reference-counted types and supported smart pointers. `__counted_by` associates a pointer with its bounds, `__noescape` constrains retention, and `__lifetimebound` describes a returned value’s dependence on a source. Swift 6.4 supports `std::span` bridging and can generate safe wrappers for supported annotated forms. Xcode 27 lists some return-side wrapper generation as experimental under `SafeInteropWrappers`. Catch a C++ exception inside C++ before mapping it onto a Swift-facing ABI. `.interoperabilityMode(.Cxx)` changes SwiftPM import behavior for a target and has downstream toolchain implications. [Swift C++ interop](https://www.swift.org/documentation/cxx-interop/), [Interop capability matrix](https://www.swift.org/documentation/cxx-interop/status/), [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)

Embedded Swift remains an experimental compilation mode with a distinct ABI and more restricted runtime metadata. Swift 6.4 extended existential and error support within the subset. The 6.5 branch completes key-path support, emitting static immortal objects for uncaptured paths that survive optimization and potentially allocating for captured indices. `KeyPathAllocation` names the diagnostic group for allocations. In 6.5, `@section` also applies to functions, initializers, deinitializers, accessors and closures, with `@section(default)` overriding inferred placement. Swift SDK bundles provide Android, WebAssembly and other cross-compilation targets. Browser JavaScriptKit interoperation, WASI and native SDK APIs remain target-specific. [Embedded Swift ABI](https://docs.swift.org/main/documentation/embeddedswift/abi/), [Swift 6.4 platforms](https://www.swift.org/blog/swift-6.4-released/), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md), [SE-0537 function sections](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0537-function-sections.md)

## Toolchain semantics and active evolution

The 6.5 branch adds file defaults for `@MainActor`, `nonisolated`, `@available` and `@diagnose`. `default @MainActor` applies to top-level declarations before individual modifiers are applied. An explicit `nonisolated` overrides isolation and a declaration can narrow inherited availability. Moving identical source between files can change its inferred contract. Swift 6.4’s `@diagnose(Group, as: warning)` already adjusts a named diagnostic group within a declaration scope. The older `DefaultIsolationPerFile` experimental spelling covered a narrower stage of implementation. The 6.5 branch removes invalid outward global actor inference on actor declarations from property wrappers and certain protocol conformances, which can change initializer and static member isolation. [SE-0478 file defaults](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0478-default-isolation-typealias.md), [SE-0522 source warning control](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0522-source-warning-control.md), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

| Control | What it selects |
| --- | --- |
| `swift-tools-version` | Minimum SwiftPM tool version, manifest API and package defaults |
| `-swift-version 6` / `.swiftLanguageMode(.v6)` | Language semantics for a compilation or target. A 6.5 compiler supports Swift 6 mode |
| `#if compiler(>=6.5)` / `#if swift(>=6)` | Compiler generation or active language mode. Use the compiler condition to guard syntax unavailable to older parsers |
| `#if hasFeature(Name)` | Enablement of a specific compiler feature in that compilation |
| `#if canImport(Module)`, `os(...)`, `targetEnvironment(...)` | Importability and compilation target, separate from the presence of an SDK member or deployment runtime |
| `@available` and `if #available` | Declaration availability and runtime refinement, independent of installed compiler generation |
| `.enableUpcomingFeature` / `.enableExperimentalFeature` | Per-target opt-in to future language rules or implementation features in development |
| `.defaultIsolation(MainActor.self)` | Target isolation inference, subject to declaration and file-level overrides |
| `-strict-concurrency=complete` / `.strictMemorySafety()` | Full concurrency diagnostics in a migration context, or diagnostics for memory-unsafe APIs and operations |
| `swiftly install 6.5.x-snapshot` / `swiftly install main-snapshot` | Different development snapshot streams. Record the full snapshot and target to identify actual behavior |

Swift Build is SwiftPM’s default starting in 6.4. SwiftPM implements package-wide default target settings, flexible generated C-header exposure and compilation caching for 6.5. A debug-only target dependency changes the graph before source compilation under SE-0560’s accepted design. Compiler features and manifest features have independent implementation repositories and availability. SE-0554 deployment-target compile-time conditionals and SE-0533 `reasync` macros were rejected. [Swift 6.4 release](https://www.swift.org/blog/swift-6.4-released/), [SE-0540 target defaults](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0540-default-target-settings.md), [SE-0541 flexible package C interop](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0541-flexible-swift-c-interoperability-for-packages.md), [SE-0547 compilation caching](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0547-swiftpm-compilation-caching.md), [SE-0560 conditional target dependencies](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0560-swiftpm-build-configuration-conditional-target-dependencies.md), [SE-0554 deployment target conditional](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0554-deployment-target-conditional-compilation.md), [SE-0533 reasync macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0533-reasync-macros.md)

| Active change | Status and consequence on December 19 |
| --- | --- |
| `@once` and `@callable(once)` | Review proposal. Both calls consume the function. `@once` further rules out dropping it on a control-flow path and can enable uniquely owned or `sending` captures. [SE-0571](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0571-called-once-functions.md) |
| Cell interior mutation | Published review design. The implementation landed on `main`, with `Cell` and `ConstCell` in its linked change. Access through a borrowing receiver cannot infer inter-thread synchronization from value ownership. [SE-0556](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md), [Main implementation](https://github.com/swiftlang/swift/pull/92786) |
| C arrays as `InlineArray` | In review. Main has importer implementation work. `ImportInlineArrays` plus sufficient target deployment can change an imported array’s Swift type from a tuple to an inline array. [SE-0573](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0573-import-inline-arrays.md) |
| Synchronous cancellation and escalation handlers | In review with an open implementation. Extends handler installation to synchronous code acting under a current task, including foreign calls. [SE-0574](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0574-sync-cancellation-escalation-handlers.md) |
| Relaxed floating-point operators | Accepted with modifications. The linked compiler implementation remains open. Explicit operators permit selected reassociation and contraction in their expression rather than granting them to every calculation in a module. [SE-0567](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0567-relaxed-floating-point-operators.md) |
| `TopLevelEncoder` and `TopLevelDecoder` | Accepted move from Combine to the standard library, with format-agnostic generic interfaces available independently of Combine once implemented and deployed. [SE-0569 acceptance](https://forums.swift.org/t/accepted-se-0569-move-toplevelencoder-and-topleveldecoder-to-the-standard-library/91702) |

Main’s post-6.5 changelog records a semantic difference in discarded mutable expressions. An unused expression with side effects still evaluates, including a force unwrap that traps. The 6.5 branch independently diagnoses forward references to stored script globals while ordinary globals retain lazy initialization. Swift 6.5 also changes `Float.pi` from the adjacent value below π to its nearest representable value, which is above π. Code with exact expected bit patterns for coefficients can observe the change. [Main changelog](https://github.com/swiftlang/swift/blob/main/CHANGELOG.md), [Swift 6.5 changelog](https://github.com/swiftlang/swift/blob/release/6.5.x/CHANGELOG.md)

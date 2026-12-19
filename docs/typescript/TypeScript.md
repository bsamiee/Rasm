# TypeScript

## Schema-derived command algebras

A routed protocol is a relation between an operation, its encoded input, its decoded input, and its result. Modeling those columns as independent unions introduces combinations the protocol never defined. A **literal registry**, a **distributive object type**, and a **mapped handler family** preserve the relation across decoding, dispatch, and declaration emit. Keep runtime services and error policy outside the route specification.

```ts
import { Context, Effect, Schema } from "effect"

const protocol = {
  reserve: {
    request: Schema.Struct({
      bin: Schema.NonEmptyString,
      count: Schema.NumberFromString.check(Schema.isInt(), Schema.isGreaterThan(0)),
    }),
    reply: Schema.Struct({ remaining: Schema.Int }),
  },
  freeze: {
    request: Schema.Struct({ bin: Schema.NonEmptyString, reason: Schema.NonEmptyString }),
    reply: Schema.Struct({ frozen: Schema.Literal(true) }),
  },
} satisfies Record<string, {
  readonly request: Schema.Top
  readonly reply: Schema.Top
}>

type Endpoint = keyof typeof protocol
type Body<K extends Endpoint> = (typeof protocol)[K]["request"]["Type"]
type Reply<K extends Endpoint> = (typeof protocol)[K]["reply"]["Type"]
type Message<K extends Endpoint = Endpoint> = {
  [P in K]: { readonly kind: P; readonly body: Body<P> }
}[K]

type Unavailable = { readonly _tag: "Unavailable"; readonly bin: string }
type Conflict = { readonly _tag: "Conflict"; readonly bin: string }
type Rejected = Unavailable | Conflict

class Inventory extends Context.Service<Inventory, {
  readonly reserve: (body: Body<"reserve">) => Effect.Effect<Reply<"reserve">, Rejected>
  readonly freeze: (body: Body<"freeze">) => Effect.Effect<Reply<"freeze">, Rejected>
}>()("Inventory") {}

type Handlers = {
  readonly [K in Endpoint]: (body: Body<K>) => Effect.Effect<Reply<K>, Rejected, Inventory>
}

const handlers: Handlers = {
  reserve: (body) => Inventory.use((store) => store.reserve(body)),
  freeze: (body) => Inventory.use((store) => store.freeze(body)),
}

const execute = <K extends Endpoint>(message: Message<K>): Effect.Effect<
  Reply<K>, Rejected, Inventory
> => handlers[message.kind](message.body)
```

A transport selects `protocol.reserve.request` and decodes `{ bin: "B4", count: "3" }` into a body containing the number three. `execute` receives the `reserve` case, resolves the service, and produces `{ remaining: number }`. The request and reply declarations can also derive client signatures, transport schema projections, documentation, or generated wire fixtures. The service implementation owns atomic inventory mutation, so an HTTP handler, replay tool, and in-memory interpreter reuse the same dispatch with different capabilities. Freeze reasons live in the freeze case. A handler cannot accidentally receive that field on a reservation.

The catalog is a closed declaration. A new operation adds a declaration and forces all total interpreters to handle it. A plug-in system assembled across independent packages needs a different extension mechanism. **Open registration** uses a typed builder or a module augmentation, with a runtime registration contract. Augmentation changes the checker’s world through declaration merging. A runtime registration imports and installs the value separately. A builder threads an accumulated registry type across composition, while enforcing actual installation via value construction. Duplicate runtime tags, hot unloading, and version compatibility remain policy at that boundary.

| Mechanism | Contract |
| --- | --- |
| `satisfies` on the registry | Check schema-valued structure while retaining its finite key set and each concrete codec |
| Distributive object type | Map legal cases, then index the result. `Message<A \| B>` remains a union of correlated pairs |
| Indexed access `T[K]` | Project a selected contract column from a common key |
| Contextual mapped annotation | Type the implementation with the mapped relation, preserving evidence at a generic lookup |
| Indexed effect signature | Keep success dependent on the route, failure as a typed alternative, and service requirements explicit |
| Exhaustive interpretation | A second interpreter implements all known cases under the same derived family |
| Open-world extension | The authority shifts from an exhaustive closed registry to a typed composition and registration protocol |

A two-argument `<K>(kind: K, payload: Body<K>)` accepts incompatible values when `K` is instantiated as a union. A widened object typed `{ kind: Endpoint; body: Body<Endpoint> }` has the same defect. A union of products and a product of unions contain different combinations. Closed domain state has the same distinction. A `Frozen` parcel can require a reason in type space, and a transition can still reject an otherwise valid command when a stored revision changes. A pure decision, a typed commit boundary, and interpretation of commit conflicts are three distinct operations. [Correlated mapped types](https://github.com/microsoft/TypeScript/pull/47109) · [Effect Schema and service source](https://github.com/Effect-TS/effect/tree/effect%404.2.1/packages/effect/src).

## Checker evidence and soundness

TypeScript assigns structural compatibility under a deliberately pragmatic model. A **fresh object literal** gets excess-property checking in a contextual assignment. An object bound first can be structurally assignable with additional properties. `satisfies` checks the expression at construction and can contribute contextual typing that affects the inferred result. A hand-written `Exact<T>` alias rarely establishes extensional exactness across generics, unions, indexed types, and runtime objects. A codec’s excess-property policy is the appropriate behavioral operation at an external boundary.

| Mechanism | Material consequence |
| --- | --- |
| Flow-sensitive narrowing | A discriminant, assignment, equality, or reachability proof updates a use-site type. Aliases and intervening mutation can make the runtime fact stale |
| Inferred predicate | Under TypeScript’s eligibility conditions, a boolean return can infer an `x is T` contract. A truthiness filter can exclude valid falsy values |
| Assertion signature | `asserts x is T` trusts that normal return proves the condition. Its implementation must establish it |
| `never` and exhaustiveness | Passing the residual union to a `never` parameter makes an added variant force a consumer decision |
| `unknown` and `any` | `unknown` demands evidence before operations. `any` can defeat type relations across a complete generic pipeline |
| `exactOptionalPropertyTypes` | Separate absence from present undefined in writes. Reads of optional properties remain potentially undefined |
| `noUncheckedIndexedAccess` | Include missing values on indexing where the declared key domain cannot establish presence |
| `strictBuiltinIteratorReturn` | Preserve the completion value of standard iterators, preventing a default `any` from contaminating `next().value` |
| User-defined brand | Distinguish equal representations with a nominal witness. External construction and unit conversion still need a principled boundary |
| Type query | `typeof value` names the static type of a value without reflection |
| Runtime class private brand | A `#field` participates in JavaScript runtime branding and can distinguish a proxied receiver from the underlying instance |
| Ambient augmentation | Extend compile-time declarations. Load the corresponding implementation explicitly when the augmentation describes runtime behavior |

A value proved non-null before yielding to an external callback can be changed through another alias. The checker cannot in general track mutation performed by arbitrary callbacks, so use immutable snapshots or re-establish a necessary fact after suspension. `readonly` prevents writes through a declared access path while allowing other aliases to mutate the object. A brand approximates a refinement or nominal distinction, with no consumption semantics for resources passed through aliases. [TypeScript compatibility and soundness](https://www.typescriptlang.org/docs/handbook/type-compatibility.html#a-note-on-soundness) · [Control-flow narrowing](https://www.typescriptlang.org/docs/handbook/2/narrowing.html) · [Inferred predicates](https://devblogs.microsoft.com/typescript/announcing-typescript-5-5/#inferred-type-predicates) · [Strict iterator return](https://devblogs.microsoft.com/typescript/announcing-typescript-5-6/#strict-builtin-iterator-checks-and---strictbuiltiniteratorreturn).

## Representation and ownership

Representation is part of a JavaScript library’s cost model. A union of records preserves domain correlation and can be convenient at a protocol boundary. A hot scan over weights and status bits can use a **struct of arrays** to read only the necessary columns. The domain meaning stays defined by an explicit row index and column invariants. Variable-width text can live in a byte buffer with an offset table. A row’s type can retain its nominal identity while the storage engine chooses layout entirely independently.

| Representation | What it preserves or costs |
| --- | --- |
| Dense tagged records | Domain correlation, reference identity, and familiar traversal. Each row has an object allocation and property access pattern |
| Structure of arrays | Contiguous column reads and independent representation per field. Filtering everything as objects first forfeits the layout advantage |
| `ArrayBuffer` plus typed views | Shared binary backing store with view-local offsets and lengths. Views can alias and cannot establish ownership at type level |
| `DataView` | Endianness- and offset-aware interpretation, including unaligned fields. Endianness belongs to the protocol |
| `BigInt64Array` | Signed fixed-width persistence in a typed view. JS `bigint` arithmetic itself has unbounded precision |
| Resizable ArrayBuffer | Grow or shrink within a declared maximum. Length-tracking and fixed-length views behave differently after resizing |
| `ArrayBuffer.transferToFixedLength` | Move ownership into a nonresizable ArrayBuffer and detach the original backing store |
| Binary64 `number` | Same representation for signed integer, fractional, and nonfinite values. Exact integer representation is bounded by the safe-integer interval |
| `bigint` | Exact integer arithmetic. Its representation at JSON, FFI, and typed storage boundaries needs an explicit policy |
| Persistent collection | Update while sharing unaffected structure. Retaining old roots retains reachable shared state |
| Optic | Define a focus independently of edit intent. A missing prism case and an absent optional field admit different update semantics |
| Opaque resource handle | Hide native ownership behind operations or scoped use. A static brand does not invalidate an escaped alias |

A packing pipeline that reads a borrowed `Uint8Array` can store offsets into the source while a batch is live. Publishing those slices outside that scope can retain the entire allocation. A **copy-on-retention** policy copies only the small field handed to a longer-lived consumer. **Transfer ownership** instead detaches the source after sending its backing store to a worker. A decoder returning an independent object and one returning a view can have identical TypeScript field types, so model the contract in the API and retain the actual buffer owner. [ECMAScript structured data and memory](https://tc39.es/ecma262/#sec-structured-data) · [Node Buffer backing storage](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/buffer.md).

## Inference and variance

A generic parameter declares a relationship across positions. An inference source supplies candidates. A constraint describes the permitted region. A return type determines what evidence escapes the function.

```ts
const defaults = <const K extends string>(
  choices: readonly K[],
  preferred: NoInfer<K>,
) => ({ choices, preferred })

const preference = defaults(["compact", "expanded"], "compact")
```

Here `choices` supplies `"compact" | "expanded"`. `preferred` must already fit that choice. Calling `defaults(["compact", "expanded"], "print")` is rejected. Without `NoInfer`, the second argument participates in inferring `K` and TypeScript can widen the union to accept `"print"`. An already-widened `string[]` makes `K` a candidate for `string`. Runtime configuration supplies no literal evidence, so membership moves to the decoder. [TypeScript 5.4 `NoInfer`](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#noinfert) · [TypeScript 5.0 const type parameters](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#const-type-parameters).

**Variadic tuple inference** preserves labels, optional entries, and rest tails across higher-order adapters. For `<A, Tail extends unknown[], Out>(f: (first: A, ...tail: Tail) => Out, first: A) => (...tail: Tail) => Out`, the function body can bind the first parameter without erasing the rest of the call signature. The public overload of a dependency can still hide the underlying tuple relation. `Parameters` and `ReturnType` use the last overload signature. A mapped signature is a better fit when the relation itself must be passed into higher-order tooling.

### Variance and inference across callbacks

A producer function `() => Measured` can serve callers who expect `() => ParcelState`. That is covariance in the result. A consumer of every `ParcelState` can serve as a consumer of `Measured`. That is contravariance in the parameter. A mutable box that both reads and writes the same parameter should generally be invariant. Array and method compatibility in TypeScript include pragmatic soundness tradeoffs. Under `strictFunctionTypes`, a function-valued property gets stricter parameter comparison than method syntax. When designing a public interface, choose read and write capabilities separately or use a function-valued property where consumer variance matters. `in` and `out` variance annotations describe and can check variance during instantiation-based comparisons. They cannot force unrelated structural comparisons to obey a new rule. [TypeScript 2.6 strict function types](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-2-6.html#strict-function-types) · [TypeScript variance annotations](https://www.typescriptlang.org/docs/handbook/2/generics.html#variance-annotations).

## Type computation

For a finite set, a type can compute properties that already follow from a declaration. A mapped type is a projection or transformation over keys. A conditional type performs pattern-directed selection. A template literal type constructs string types or matches segments. A recursive type can interpret a small static grammar.

### Homomorphic mapping and key remapping

```ts
type ObserversFor<T extends object> = {
  [K in keyof T & string as `on${Capitalize<K>}`]: (value: T[K]) => void
}

type ReadingObservers = ObserversFor<Body<"reserve">>
```

A homomorphic map of the form `{ [K in keyof T]: T[K] }` preserves optional and readonly modifiers. Modifier removal uses `-?` or `-readonly`. Key remapping corresponds to a separate projection. Mapping a key to `never` filters it. When remapped keys collide, values merge, so the map ceases to be reversible. A dynamic subscription API still requires runtime event registration.

### Conditional distribution

```ts
type TagOfEach<T> = T extends { kind: infer K } ? K : never
type EveryoneIsNumber<T> = [T] extends [number] ? true : false

type AllCommandTags = TagOfEach<Message>
type Mixed = EveryoneIsNumber<number | string>
```

A conditional on the naked type parameter `T` distributes over union members. `TagOfEach<Message>` processes each case and returns `"reserve" | "freeze"`. Wrapping both sides in a tuple prevents distribution and checks the union as a whole. `Mixed` is `false`. Applying a distributive conditional to `never` produces `never` because there are zero alternatives. To test specifically for `never`, use `[T] extends [never]`. `infer` is a binding form inside a conditional pattern. It can pull an inner type out of a tuple, function, schema, or promise shape. [Conditional and distributive types](https://www.typescriptlang.org/docs/handbook/2/conditional-types.html).

### Template recursion and inference limits

The type interpreter recognizes colon-prefixed segments in a slash-delimited literal. URL decoding belongs to the runtime grammar.

```ts
type SegmentParameter<S extends string> =
  S extends `:${infer Name}`
    ? Name extends "" ? never : Name
    : never

type PathParameters<Path extends string, Seen extends string = never> =
  string extends Path
    ? string
    : Path extends `${infer Head}/${infer Tail}`
      ? PathParameters<Tail, Seen | SegmentParameter<Head>>
      : Seen | SegmentParameter<Path>

type ParcelKeys = PathParameters<"/aisles/:aisle/parcels/:parcel">
type ParcelPath = Record<ParcelKeys, string>
```

For `"/aisles/:aisle/parcels/:parcel"`, `Head` successively becomes `""`, `"aisles"`, `":aisle"`, and `"parcels"`. `Seen` changes from `never` to `"aisle"`. The final tail contributes `"parcel"`. A plain `string` triggers the broad input branch, because the checker lacks a finite literal grammar to compute. Mark the supported grammar explicitly, and share a source of truth if runtime parsing is richer. Catching repeated parameter names or supporting arbitrary escaped slashes doubles the design question across the checker and runtime. A runtime route compiler or generated types from its grammar can make that ownership simpler. [Template literal types](https://www.typescriptlang.org/docs/handbook/2/template-literal-types.html) · [TypeScript 4.5 tail-recursion elimination](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-5.html#tail-recursion-elimination-on-conditional-types).

### Budget type computation separately from work execution

Template literal interpolation can multiply candidate unions. Forty resource names times five verbs times ten variants yields two thousand strings before later transforms. A recursive schema type that expands every nested object, reconstructs unions at each depth, and remaps every path can consume significant checker time and hurt diagnostics. Naming a reusable expensive type can improve caching. A public annotation can keep inferred internals from becoming a consumer’s giant declaration type. A generic library’s work repeats across the instantiations consumers request, so a quick local build says little about the largest downstream input. Use `--extendedDiagnostics` for coarse comparison, and a supported trace for a specific slow build. Keep target program and compiler comparable. [TypeScript compiler performance guidance](https://github.com/microsoft/TypeScript/wiki/Performance).

Tail-recursive conditional forms can avoid intermediate instantiations. Limits vary with type shape and compiler version. A shallow public type confines the recursive work to its owning declaration. Generated declarations can move finite computations out of downstream instantiations.

## Fused consumers and policy specialization

A **reducer algebra** isolates the change in meaning per input from traversal. A **transducer** transforms a consumer, preserving its accumulator while changing the input it accepts. This lets independent operators compose without intermediate arrays and lets the sink choose how to accumulate. For a valid `Transducer<A, B>`, the accumulator parameter is universal, so a stage cannot depend on the sink’s private state type.

```ts
type Reduced<S> =
  | { readonly done: false; readonly state: S }
  | { readonly done: true; readonly state: S }

type Step<S, A> = (state: S, item: A) => Reduced<S>
type Transducer<A, B> = <S>(sink: Step<S, B>) => Step<S, A>

const project = <A, B>(read: (item: A) => B): Transducer<A, B> =>
  (sink) => (state, item) => sink(state, read(item))

const retain = <A>(accept: (item: A) => boolean): Transducer<A, A> =>
  (sink) => (state, item) => accept(item)
    ? sink(state, item)
    : { done: false, state }

const compose = <A, B, C>(
  first: Transducer<A, B>,
  next: Transducer<B, C>,
): Transducer<A, C> =>
  (sink) => first(next(sink))

type Reading = { readonly bin: string; readonly grams: number }

const measurementPolicy = (minimum: number) =>
  compose(
    retain((reading: Reading) => reading.grams >= minimum),
    project((reading: Reading) => reading.grams / 1_000),
  )

const firstWeight: Step<number | undefined, number> =
  (_, kilograms) => ({ done: true, state: kilograms })

const accumulateWeight: Step<number, number> =
  (total, kilograms) => ({ done: false, state: total + kilograms })

const firstAdmitted = measurementPolicy(200)(firstWeight)
const accumulateAdmitted = measurementPolicy(200)(accumulateWeight)
```

The first sink stops when it sees 450 grams in `[30, 450, 210]`. The second sees all three readings and returns approximately 0.66 kg. The interpreter of `Step` owns traversal and closes the iterator when a step marks completion. The policy is configured once outside each hot traversal. A different sink can calculate quantiles or record metrics without reopening the selection logic. For multi-emission or windowed transforms, the protocol also needs initialization, completion/flush, and buffered state. A streaming framer that drops the last partial chunk because its only contract is `step` lacks a completion operation.

| Structure | When it earns its representation |
| --- | --- |
| Higher-rank consumer transform | Independent policy operators compose across sink representations and retain short-circuiting |
| Fold algebra | A recursive variant defines one operation per constructor. The traversal owns recursion and stack policy |
| Hylomorphism | Unfold then fold without retaining the whole intermediate tree, when producer and consumer can fuse |
| Tagless-final encoding | A program is polymorphic in an algebra’s representation. Schema documentation, runtime evaluation, and code generation can choose separate interpreters |
| `HKT.TypeLambda` and `HKT.Kind` | Effect encodes a type constructor and applies its type slots, since TypeScript cannot directly quantify over a generic type constructor |
| Reducer fusion | Compose consuming steps and eliminate intermediate collection allocation. Per-item closures or result boxes can still matter |
| Pre-specialization | Resolve policy, layout, host adapter, or dispatch once and keep the per-item kernel narrow |
| Predicate pushdown | Move selection upstream where a source can execute it more cheaply. Reordering must preserve error, side-effect, and null semantics |

A **final encoding** is attractive when the application supplies programs and the library supplies interpreters over multiple representations. A closed AST gives easier serialization, structural inspection, and rewriting. Using generic operations with an Effect type lambda lets an interpreter represent success, failure, and environment at the type level. An interpreter targeting SQL has a different constraint from a JavaScript predicate: it can lower explicit field identifiers and a fixed operation algebra, while a closure over arbitrary JS has no structural meaning there. Preserve typed field identity and defer host-specific policy to the compiler of the algebra. A data-oriented kernel over typed arrays can mix the same algebra with a prechosen reader and column layout, avoiding repeated object or method dispatch in the scan. [Effect HKT implementation](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/HKT.ts).

## Codecs and refinement

A codec relates encoded and decoded representations. Refinements restrict either side and transformations can be asymmetric. An encoder and decoder need an explicit round-trip law. `decode(encode(domain))` can preserve a domain value while `encode(decode(wire))` canonicalizes equivalent spellings. A schema AST is also an inspectable declaration from which tools can derive properties such as documentation, generated values, or a transport schema under a stated projection.

Effect 4.2.1 can decode a textual measurement to a positive integer with a nominal unit and separately derive each representation. [Effect 4.2.1 Schema source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts).

```ts
import { Schema } from "effect"

const Grams = Schema.NumberFromString
  .check(Schema.isInt(), Schema.isGreaterThan(0))
  .pipe(Schema.brand("Grams"))

const WireCommand = Schema.TaggedUnion({
  Scan: { grams: Grams },
  Archive: {},
})

type DecodedCommand = typeof WireCommand.Type
type EncodedCommand = typeof WireCommand.Encoded

const CommandJson = Schema.fromJsonString(WireCommand)
const decodeCommand = Schema.decodeUnknownResult(CommandJson)
const encodeCommand = Schema.encodeResult(CommandJson)

const accepted = decodeCommand('{"_tag":"Scan","grams":"500"}')
const rejected = decodeCommand('{"_tag":"Scan","grams":"-3"}')
```

The first result holds a `Scan` with a branded numeric 500. The second reaches the numeric refinement and fails. A wire number 500 fails earlier because the encoded field is a string. Encoding the first decoded value passes through the numeric encoder, then the JSON encoder. JSON text is a transport representation with its own normalization, escaping, and number reliability. A production transport derives the domain type from `WireCommand.Type` or translates once at an explicit version or format boundary.

| Construct | Role and consequence |
| --- | --- |
| `Schema.Schema<A>` | Describes decoded meaning. A consumer requiring reversible representation also needs codec constraints |
| `Schema.Codec<A, I, RD, RE>` | Retains decoded type, encoded type, decode requirements, and encode requirements |
| `Schema.TaggedUnion` | Derives variants and operations from case fields and a common discriminator |
| `Schema.toTaggedUnion` | Derives tagged operations on an existing union with the selected discriminator |
| `Schema.TaggedClass` | Creates a class constructor, schema, and tagged instance representation |
| `Schema.TaggedError` | Combines tagged error construction with codec derivation |
| `Schema.Opaque` | Names a schema with a chosen public type and optional brand |
| `Schema.suspend` | Defers a recursive schema reference. Unbounded or cyclic input still requires a defined policy |
| `Schema.brand` | Distinguishes a decoded meaning by brand while preserving underlying representation |
| `Schema.check` | Attaches refinements. The underlying transform must run before a decoded-side refinement observes the domain value |
| `Schema.decodeTo` | Composes representation changes, with explicit directional transformations where needed |
| `SchemaTransformation` | Holds decode and encode operations whose error and environment contracts can differ |
| `Schema.optionalKey` | Allows a missing property. A present `undefined` must still satisfy its value schema |
| `Schema.optional` | Allows a missing key or an explicitly undefined value |
| `Schema.UndefinedOr` | Allows an undefined value in a required slot when the surrounding property is required |
| `Schema.NullOr` | Represents explicit null in the accepted value space |
| `Schema.OptionFromOptionalKey` | Interprets property absence as a domain `Option` |
| `Schema.withDecodingDefaultKey` | Supplies a default for an omitted encoded key |
| `Schema.withDecodingDefault` | Supplies a default for missing or undefined encoded input |
| `Schema.withConstructorDefault` | Changes constructor input behavior, which is a different boundary from decoding |
| `Schema.fromJsonString` | Composes JSON parsing or serialization with a declared value codec |
| `Schema.TemplateLiteralParser` | Derives a decoder and representation for template-shaped values |
| `Schema.decodeUnknownResult` | Synchronous decoding with structured error in a `Result` |
| `Schema.decodeUnknownEffect` | Decode within Effect, retaining decoding requirements and typed failure |
| `Schema.encodeResult` | Synchronous encoding of a decoded typed argument |
| `Schema.toStandardSchemaV1` | Exposes the Standard Schema validation contract for ecosystem consumers |
| `Schema.toCodecJson` | Projects a schema toward a JSON representation. It does not serialize arbitrary custom transform closures |
| `Schema.toJsonSchemaDocument` | Projects representable schema structure to a JSON Schema document |
| `onExcessProperty` | Parse policy for surplus fields. Omission, preservation, and rejection have different forward-compatibility semantics |
| `errors: "all"` | Collect applicable independent parse issues. A dependent decoding stage still needs its earlier value |

Absent keys, undefined, null, defaults, and optional decoded values have separate protocol meanings. A PATCH field can mean keep when omitted, clear when null, and replace when present. `patch.key ?? old.key` erases clear. `exactOptionalPropertyTypes` distinguishes optional writes at the static boundary. JSON serialization has its own omission behavior, and a schema must state how it crosses the wire. Non-injective transformations are common, including case normalization, timestamps with several accepted offsets, and integer strings. A codec’s exact law belongs in its public contract.

## Typed effects and error algebra

`Effect<A, E, R>` describes a computation yielding `A`, failing through `E`, and requiring services identified by `R`. It is a value that can be composed before execution. An environment requirement is eliminated by supplying its service, an expected failure is eliminated by handling it, and success feeds subsequent operations. Effects also admit defects and interruption represented by `Cause`. The expected error parameter does not enumerate every way execution can stop. [Effect 4.2.1 Effect source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts) · [Cause source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Cause.ts).

| Construct | Meaning |
| --- | --- |
| `Effect.sync` | Delay a synchronous thunk, with unexpected throws reported as defects |
| `Effect.suspend` | Delay construction of the next effect, including recursive definitions |
| `Effect.try` | Delay a fallible synchronous operation and map a throw into `E` |
| `Effect.promise` | Delay a promise operation whose rejection is treated as a defect |
| `Effect.tryPromise` | Map sync throws and promise rejection into `E` and optionally pass an interruption signal to foreign work |
| `Effect.callback` | Suspend for a foreign callback and supply cleanup when interrupted |
| `Effect.zipWith` | Combine two successes under the operation’s sequencing or concurrency policy |
| `Effect.all` | Combine collections of effects, with explicit concurrency and failure mode |
| `Effect.forEach` | Traverse inputs with effectful work and a controlled concurrency option |
| `Effect.partition` | Keep both errors and successes as data when evaluating inputs |
| `Effect.validate` | Accumulate expected errors according to its collection interpretation |
| `Effect.catchTag` | Recover one tagged expected error and remove that case where the recovery type permits |
| `Effect.catchTags` | Recover selected error variants with a case table |
| `Effect.catchCause` | Expose the complete failure cause to a handler, including defects and interruption |
| `Effect.orDie` | Promote expected failure to a defect |
| `Effect.exit` | Reify an effect’s outcome as an `Exit` |
| `Effect.gen` | Interpret generator delegation as composed Effect operations |
| `Effect.fn` | Wrap an effectful function with named tracing and optional pipeline steps |
| `Effect.fnUntraced` | Compose an effectful function without introducing a named trace span |
| `Effect.runPromiseExit` | Start execution and preserve the runtime exit value |

A generator-based implementation yields the program’s effects. JavaScript `yield*` delegates to an iterable, while Effect’s interpreter determines dependency provision, error short-circuiting, interruption, and resumption. The apparent sequence inside `function*` conveys dependent data flow. Independent operations can use `Effect.all`. Order, concurrency, and early termination come from the combinator and its options.

### Interpret expected foreign failures at the boundary

```ts
import { Context, Data, Effect, Layer } from "effect"

class TransportError extends Data.TaggedError("TransportError")<{
  readonly cause: unknown
}> {}

class HttpStatus extends Data.TaggedError("HttpStatus")<{
  readonly status: number
}> {}

class InvalidJson extends Data.TaggedError("InvalidJson")<{
  readonly cause: unknown
}> {}

class ParcelFeed extends Context.Service<ParcelFeed, {
  readonly load: (
    id: string,
  ) => Effect.Effect<unknown, TransportError | HttpStatus | InvalidJson>
}>()("warehouse/ParcelFeed") {}

const feedLive = (base: URL) => Layer.succeed(
  ParcelFeed,
  ParcelFeed.of({
    load: Effect.fn("ParcelFeed.load")(function* (id: string) {
      const url = new URL(encodeURIComponent(id), base)
      const response = yield* Effect.tryPromise({
        try: (signal) => fetch(url, { signal }),
        catch: (cause) => new TransportError({ cause }),
      })

      return yield* response.ok
        ? Effect.tryPromise({
            try: (): Promise<unknown> => response.json(),
            catch: (cause) => new InvalidJson({ cause }),
          })
        : Effect.fail(new HttpStatus({ status: response.status }))
    }),
  }),
)

const loadParcel = (id: string) =>
  ParcelFeed.use((feed) => feed.load(id))
```

Here the successful `Response` is a value at an intermediate boundary. HTTP 404 yields a fulfilled fetch promise and must be interpreted from `status`. A fetch rejection belongs to transport failure. `response.json()` failures include body consumption failures as well as JSON syntax, so a production classifier can name the case `BodyDecodeError` or split the errors through separate reads. `fetch` interruption while response headers are pending receives an abort signal. Once the fetch effect has completed, the later promise effect as written has no signal connected to body consumption. An operation promising cancellation through full body decode should retain a controller and own body consumption in the same interruptible adapter or scope.

The environment of `loadParcel` requires `ParcelFeed` and has no prescribed base URL. `Effect.provide(feedLive(base))` supplies the adapter at the application boundary, with independent test or alternative host implementations available as values. Schema decoding can run after the read and add `Schema.SchemaError`. A service that retries HTTP 503 can decide that policy in the adapter or leave typed status for a caller’s policy. A decoder retry repeats a grain of work with no likelihood of changing if its source value remains the same.

### Model the layer graph

| Construct | Graph role |
| --- | --- |
| `Context.Service` | Stable service key and shape. Different declarations reusing a runtime key collide |
| `Context.Reference` | A key with a default supplied when the context has no override |
| `Layer.effect` | Construct a service through an effect, handling its scope as part of layer construction |
| `Layer.merge` | Compose layers providing independent outputs under a shared parent scope |
| `Layer.provide` | Satisfy an upstream construction requirement and expose the target layer’s outputs |
| `Layer.provideMerge` | Satisfy construction and retain both sets of services in the resulting layer |
| `Layer.fresh` | Disable sharing for a layer instance in the applicable construction context |
| `Layer.MemoMap` | Memoize layer builds within a graph, with references scoped to their lifetime |
| `ManagedRuntime.make` | Own a runtime built from a layer across host calls and dispose it deliberately |
| `Scope` | Service identifying where cleanup is registered |

A service’s method effects can have their own requirements even when the service is already built. A layer’s build requirements are a different graph from the requirements incurred every time a method runs. Model configuration and durable connections at construction, request-specific values and authorization context at invocation. A layer that hides a global single-instance resource in a module side effect bypasses memoization and scope. Effect 4 consolidates v3’s tag and service styles under `Context.Service`. A class with a `make` option exposes that constructor, while layer selection remains explicit. [Effect v4 service migration](https://github.com/Effect-TS/effect/blob/main/migration/services.md) · [Layer source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Layer.ts).

## Lifetimes, interruption, and scheduling

Lexical disposal determines when a block releases a resource. Structured concurrency determines which work belongs to a parent or a scope. Cooperative interruption determines how that work ends. The three can support each other, while a `Promise` value alone implies none of them.

| Construct | Lifetime or timing |
| --- | --- |
| `using` | Registers each acquired disposable and releases in reverse registration order |
| `await using` | Awaits disposal on block exit and accepts asynchronous or synchronous disposables |
| `DisposableStack.adopt` | Register release of a value that lacks the disposal protocol |
| `DisposableStack.defer` | Register standalone cleanup |
| `DisposableStack.move` | Transfer responsibility to a new stack and mark the old stack disposed |
| `SuppressedError` | Retains an earlier failure when disposal also throws |
| `Effect.acquireRelease` | Register a finalizer with a scope after acquisition. Acquisition is uninterruptible by default |
| `Effect.acquireUseRelease` | Bracket a use between acquisition and release |
| `Effect.acquireDisposable` | Bridge JS disposal protocols to a scope |
| `Effect.scoped` | Create and close the scope for an effect that requires one |
| `Effect.onInterrupt` | Observe interruption specifically |
| `Effect.uninterruptibleMask` | Defer interruption in a critical region and restore interruptibility where appropriate |
| `Effect.forkChild` | Tie child execution to the parent fiber |
| `Effect.forkScoped` | Tie a child’s lifetime to the surrounding scope |
| `Effect.forkIn` | Own a child under an explicit scope |
| `Effect.forkDetach` | Start without automatic parent ownership |
| `Fiber.join` | Observe completion with the child’s success or failure, including fiber state inheritance per API |
| `Fiber.await` | Observe an `Exit` as a successful value |
| `Fiber.interrupt` | Request interruption and await its completion |
| `Effect.timeout` | Race work against elapsed time and map timeout into the operation’s typed contract |
| `Effect.race` | Choose by success semantics. Losing work belongs to the race’s lifetime policy |
| `Effect.raceFirst` | Choose the first completion including failure |
| `Effect.retry` | Repeat a failed effect under a schedule or predicate policy |
| `Effect.repeat` | Repeat a successful effect under a schedule or predicate policy |
| `Schedule.exponential` | Compute growing retry intervals |
| `Schedule.recurs` | Bound recurrences |
| `Schedule.jittered` | Randomize a schedule’s delays |
| `Schedule.max` | Combine schedules, stopping if any input stops and deriving the larger delay |
| `Schedule.min` | Combine schedules, continuing while some input continues and deriving the smaller available delay |
| `AbortSignal.any` | Abort when any constituent aborts and preserve its reason |
| `AbortSignal.timeout` | Produce a host signal that aborts after an interval |

With two `await using` resources, a body exception starts cleanup of the second, then the first. An exception in cleanup can become a `SuppressedError` holding the new and prior errors. The same nesting can arise from asynchronous finalizers. Unlike an Effect scope, an escaped alias to the disposed resource is still a valid JavaScript reference. Make use-after-disposal semantics part of the resource’s operations, or limit exposure to a callback. [ECMAScript Explicit Resource Management](https://github.com/tc39/proposal-explicit-resource-management) · [Effect scope source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Scope.ts) · [Effect schedule source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schedule.ts).

Cancellation follows operation boundaries. A fiber can stop waiting for a promise even when its producer continues. A promise constructed before entering `tryPromise` is already running. Passing the signal to `fetch`, a worker protocol, or a local abort-aware adapter makes the request actionable. An acquired resource can become visible before a finalizer is registered if foreign acquisition is interruptible and yields a handle after the caller stops. The default bracket handles the normal acquisition-to-registration region. A custom interruptible acquire requires its own failure and cancellation story.

A **retry budget** combines attempt count, remaining time, retryable error, and idempotency. A repeating task after a partial write needs a key or transaction that makes another attempt safe. A schedule computes future recurrence and state. A circuit breaker or execution plan selects a different health and fallback policy. An HTTP process deadline and a cleanup deadline are also separate. An uninterruptible finalizer with no termination condition can hold a request long after its deadline.

## Demand, ordering, and shared work

A pull pipeline needs a precise answer to four questions. Pull can demand an item or a chunk. Memory can be bounded in items or bytes. Parallel work can acknowledge in input order or completion order. Downstream cancellation can drop an unneeded result while upstream continues, or it can unwind an owned upstream operation. Each decision survives a change of library.

```ts
import { Effect, Option, Schema, Stream } from "effect"

type Cursor = string | undefined
type Page = {
  readonly records: ReadonlyArray<unknown>
  readonly next: Cursor
}

const firstArchive = <E, R>(
  page: (cursor: Cursor) => Effect.Effect<Page, E, R>,
) =>
  Stream.paginate<Cursor, unknown, E, R>(undefined, (cursor) =>
    Effect.map(page(cursor), ({ records, next }) =>
      [records, Option.fromNullishOr(next)] as const,
    ),
  ).pipe(
    Stream.mapEffect(Schema.decodeUnknownEffect(WireCommand)),
    Stream.filter((command) => command._tag === "Archive"),
    Stream.runHead,
  )
```

For pages `[Scan]`, `[Scan, Archive]`, `[Archive]`, the reader acquires the first two pages and yields the first archive. `Stream.runHead` needs no third page. A malformed command encountered on the way fails in the stream’s typed channel. Mapping concurrently can cause work beyond the first useful result to start, even when the output order is preserved. If the page operation returns ten thousand records per request, stream backpressure still permits that whole page’s memory cost. A maximum item size plus maximum batch size, or a framer that incrementally decodes bounded records, is a meaningful memory contract. [Effect 4.2.1 Stream source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Stream.ts).

| Construct | Design choice |
| --- | --- |
| `Stream.paginate` | Unfold an effectful cursor step into chunks until the next cursor is `None` |
| `Stream.unwrap` | Defer selecting a stream until an effect completes. Its stream scope is part of acquisition semantics |
| `Stream.mapEffect` | Delay effects until demand and choose parallelism and output order |
| `Stream.runHead` | Return the first item and close the pull when possible |
| `Stream.peel` | Interpret an initial sink and expose the remainder of the same pull |
| `Stream.share` | Share upstream work with explicit buffering, lag policy, and replay |
| `Stream.switchMap` | Supersede a previous inner stream when a newer input arrives |
| `Stream.callback` | Adapt a push producer and choose queue capacity and overflow strategy |
| `Sink` | Interpret a stream into a result, potentially leaving unconsumed data |
| `Channel` | Describe a composable input/output protocol, with separate elements, errors, and completion |
| `Queue` | Separate producers from consumers through delivery and capacity policy |
| `PubSub` | Give multiple subscribers a shared publication with lag policy |
| `Semaphore.withPermits` | Limit concurrent access to a resource and return permits at scope exit |
| `FiberMap.run` | Own jobs by key and supersede or keep existing work under its option |
| `Deferred` | Represent a single completion accessible to multiple waiters |
| `SynchronizedRef` | Serialize effectful modifications to a value |
| `SubscriptionRef` | Observe state and its changes through a stream |
| `TxRef` | Participate in a retriable transaction across mutable cells |
| `Effect.txRetry` | Suspend a transaction until a value it read changes |
| `RequestResolver` | Batch requests against a domain-specific resolver |
| `ExecutionPlan` | Choose ordered resources or policies after outcomes. Its stability is separately tagged |
| `PartitionedSemaphore` | Partition concurrent permits by policy or key. Effect 4.2.1 marks it unstable |
| `FiberDiagnostics` | Observe blocking and fiber state. Read its experimental contract at the installed release |

**Queue capacity** bounds one queue. Ordered concurrent processing can retain results behind a slow earlier item. A consumer may cancel while a writer is blocked awaiting a slot. A push host without pausing must choose reject, drop newest, slide oldest, spool, or disconnect. Stating “backpressure” without naming producer cooperation and overload policy hides the system’s actual behavior.

**Transactions** replay pure decisions. An effect that writes to an external system inside a replayable transactional body can write twice after a conflict. Use a single atomic domain decision and a durable outbox, or a durable host transaction with a defined external idempotency key. **Batching** also changes failure attribution. A resolver can fail a batch transport while individual keys still need independent domain errors or correlation. [Effect 4.2.1 transaction and request source](https://github.com/Effect-TS/effect/tree/effect%404.2.1/packages/effect/src).

## Decorators and runtime metaprogramming

TC39-style decorators receive a value and an explicit context, then may replace the value, arrange initialization, or both according to the element kind. TypeScript can emit this form without the legacy `experimentalDecorators` flag. TC39 still lists the decorators proposal at Stage 3 in the December snapshot. Legacy TypeScript decorators use a different calling convention, can target parameters, and can be paired with legacy `emitDecoratorMetadata`. The modern decorator contract has no parameter decorators and no automatic reification of the TypeScript type behind a field or parameter. [TypeScript decorator semantics](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#decorators) · [TC39 Stage 3 proposal and ordering](https://github.com/tc39/proposal-decorators).

```ts
const observeCall =
  (record: (method: string | symbol, elapsed: number) => void) =>
  <This, Args extends unknown[], Out>(
    method: (this: This, ...args: Args) => Out,
    context: ClassMethodDecoratorContext<
      This,
      (this: This, ...args: Args) => Out
    >,
  ) =>
    function (this: This, ...args: Args): Out {
      const start = performance.now()
      try {
        return method.apply(this, args)
      } finally {
        record(context.name, performance.now() - start)
      }
    }
```

Applied as `@observeCall(record)`, the replacement preserves the receiver and parameter tuple. If the return type is a promise, the metric measures synchronous call time. Measuring eventual completion requires returning a promise wrapper or attaching observation with explicit rejection and cancellation semantics. A throwing recorder in `finally` can replace the method’s original throw or return. A decorator accepting arbitrary generic and overloaded methods also lacks a universal higher-rank TypeScript signature for all relationships they express. A narrow instrumentation API can constrain decorated method shapes or keep an auditable trust boundary.

| Construct | Execution contract |
| --- | --- |
| `ClassMethodDecoratorContext` | Observe or replace a method subject to its signature and receiver |
| `ClassFieldDecoratorContext` | An initializer transformation receives the original field value at construction |
| `ClassAccessorDecoratorContext` | Decorate an auto-accessor’s getter, setter, and initialization through the returned object |
| `context.addInitializer` | Schedule additional class or instance setup according to the decorated element kind |
| `context.access` | Use proposal-defined accessors for the particular property, including supported private members |
| `context.metadata` | Shared metadata for a class when the relevant metadata mechanism is available |
| `Symbol.metadata` | Metadata storage associated with the constructor under the separate metadata proposal |
| `accessor` | Auto-accessor syntax with hidden backing state and ordinary access operations |
| Decorator evaluation order | Evaluate expressions in source order and apply decorators to a given element in reverse |
| Static initialization block | Run ordinary class initialization with access to static private state |
| `Reflect.get` | Forward a property read with its receiver. Essential when a proxy should preserve accessor semantics |
| Proxy invariants | Relevant traps must respect nonconfigurable properties and target extensibility |
| Private brand check | `#field in x` checks membership in the declaring class’s private brand |
| `Symbol.hasInstance` | Change the runtime meaning of `instanceof` at a particular constructor |
| WeakMap side table | Store runtime metadata by object identity without requiring storage on the object |

An ordinary proxy around a class instance can fail when a method invoked with the proxy as `this` touches `#field`. Own-property forwarding and private branding are separate mechanisms. Likewise an inherited accessor can observe its receiver and change behavior when forwarding omits it. A decorator whose job is declarative route metadata can use a data registry instead, since the registry supports enumeration, type derivation, and host-independent interpretation. A syntax transformer is appropriate when behavior must participate in source-level tooling, declaration emission, or a build-time analysis. [ECMAScript proxy internals](https://tc39.es/ecma262/#sec-proxy-object-internal-methods-and-internal-slots) · [TC39 decorator metadata](https://github.com/tc39/proposal-decorator-metadata).

## Native compilation and staged generation

**TypeScript 7.1.2** is the stable npm release in the December 19, 2026 snapshot. **7.2.0-dev.20261217.1** is the observed `next` tag. July’s 7.0 release moved `tsc` and the language service to the native Go implementation and LSP. December’s 7.1 adds the public native API, content mappers, `es2026` declarations, source-phase imports, and experimental WASI execution. The 7.2 iteration plan includes order-agnostic type checking and dynamic checker concurrency. A roadmap entry states scope and maturity, independently of behavior in a particular nightly. [TypeScript npm metadata](https://registry.npmjs.org/typescript/latest) · [TypeScript 7.0](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/) · [TypeScript 7.1](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/) · [7.2 iteration plan](https://github.com/microsoft/TypeScript/issues/65969).

| Interface | Contract |
| --- | --- |
| `typescript/sync` | Native synchronous API. Blocked RPC is a tooling cost |
| `typescript/async` | Promise-based compiler client. Independent requests still require attention to scheduling and batching |
| `typescript/fs` | Snapshot-scoped directory and file overlays, with explicit host fallback |
| `typescript/ast` | Public syntax types and tokens. An AST is insufficient for resolving a symbol |
| `typescript/ast/is` | Generated node-kind refinements |
| `typescript/ast/factory` | Construct and immutably update syntax nodes |
| `typescript/wasm` | Experimental WASI preview 1 transport with `@typescript/typescript-wasip1-wasm` |
| `@typescript/typescript6` | Classic JavaScript compiler distribution. Maintains classic integration for consumers of its API |
| `@typescript/native-preview` | Earlier preview distribution and binary naming. Current native releases publish as `typescript` |
| `@effect/tsgo` | Third-party bridge for Effect diagnostics and editor support against supported native compiler builds |
| `API.createSnapshot` | Create a revision of the compiler world with chosen program roots and virtual input |
| `Snapshot.update` | Fork a new revision with incremental state and lazy program updates |
| `ensurePrograms` | Request resolution of the indicated programs in the updated snapshot |
| `createFileSystemWithLib` | Complete synthetic source tree plus compiler-owned standard declaration library |
| `createFileSystemLayer` | Overlay selected paths against the current snapshot’s file system |
| `createFileSystemFromSnapshot` | Carry selected virtual file system state into a later snapshot |
| `Program.emitToString` | Emit without writing generated artifacts through the host file system |
| Content mapper | Convert embedded source regions into type-checkable virtual files and map diagnostics and edits back |
| `--runExternalCode` | Enable CLI execution of configured content mappers |
| `--checkers` | Control per-project checker concurrency |
| `--builders` | Control concurrency in the project-reference build graph |
| `--singleThreaded` | Serialize compiler work for comparative profiling or isolating order effects |
| `--pprofDir` | Capture native Go CPU and memory profiles |
| `--generateTrace` | Emit a compiler events and type trace where supported |
| `isolatedDeclarations` | Require public declarations to be sufficiently explicit for per-file declaration emit |
| `isolatedModules` | Reject constructs that need cross-file information for a correct isolated transform |
| `noCheck` | Skip full semantic checking. Declaration emit can still need type computation unless constrained |

Compiler integration is now a lifetime-sensitive distributed object model. A JS handle names a Go object in a snapshot. Cleanup crosses the process boundary explicitly. Dispose program and snapshot handles in dependency order, and compare facts from distinct revisions by a stable identity you define, such as canonical path and exported name. A type handle, symbol, or source node taken from the original program belongs to that snapshot’s semantic world. The Go server can reuse underlying representations, and the consumer must still respect revision identity. [Native compiler API lifecycle](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#typescript-71-api) · [Native compiler implementation](https://github.com/microsoft/typescript-go) · [Classic TypeScript 6 maintenance](https://github.com/microsoft/TypeScript/issues/62963).

### Stage the declaration and retain provenance

A typed configuration language can project **one** user file into a virtual module with source ranges, expose a schema for completion, and interpret compiled bindings against a runtime engine. A compiler integration stores the authored file, generated text, and **bidirectional span mappings** in the same revision. A symbol query in the generated file gives a semantic answer, while an edit offered to the user must use its original source range. Generated imports can shift later offsets, so position mapping cannot use a single global delta. Unmappable synthetic spans should remain synthetic. This is the difference between a **content mapper** and a string preprocessor that only invokes `tsc` afterward. [TypeScript content mapper introduction](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#content-mappers).

Given a DSL source describing a rounded measurement, a mapper can emit a call into a typed algebra and use a preserved literal to associate an error with its authored unit. Changing one field in a snapshot creates a new semantic world without changing the author’s original file. The same model can drive checking, declaration extraction, and signature help. For library generation, use the schema AST or compiler symbol graph as the authority. A type assertion inside textual output is no substitute for carrying enough information to generate the correct type.

```ts
import { resolve } from "node:path"
import { ScriptTarget } from "typescript/ast"
import { createFileSystemWithLib } from "typescript/fs"
import { API } from "typescript/sync"

export const elaborate = (entry: string, source: string) => {
  const file = resolve(entry)
  using native = new API()
  using revision = native.createSnapshot({
    createPrograms: [{
      rootFiles: [file],
      compilerOptions: {
        target: ScriptTarget.ES2026,
        declaration: true,
        emitDeclarationOnly: true,
        isolatedDeclarations: true,
      },
    }],
    fileSystem: createFileSystemWithLib([[file, source]]),
  })
  using program = revision.operation.createdPrograms[0]
  return program.emitToString()
}
```

For a source exporting `const multiplier: number = 3`, the generated declaration exposes the numeric contract and drops the initialization. The virtual file system supplies standard libraries and the generated input. Dependencies outside that view require a deliberate mount or layering policy. A language service uses the same architecture with persistent snapshots and explicit file changes. Bind native objects before their derived views and dispose them in reverse order.

**Performance** has three distinct resources. Native concurrency can reduce wall time while allocating more checker state at once. `isolatedDeclarations` enables emit independently of full graph inference, while it can require explicit public return and field contracts. Incremental program reuse pays only when project boundaries and edit patterns preserve useful signatures. A large conditional exposed in every declaration reimposes its cost on consumers. Hoist expensive computations to named reusable types or generate outputs once where the compute is a function of finite input data. TypeScript 7.1’s documented work includes dependency-depth scheduling, denser checker metadata, cache reuse for conditional and mapped instantiations, and parallel dependent signatures. [TypeScript 7.1 performance changes](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#optimizations) · [Checker performance](https://github.com/microsoft/TypeScript/wiki/Performance).

## Module systems and staged instantiation

ESM **resolution**, **linking**, and **evaluation** are separable. Importers observe live bindings, including initialization order through cycles. Top-level `await` makes evaluation of a dependency graph asynchronous. A CommonJS `require` path capable of loading synchronous ESM still cannot generally synchronously evaluate a graph containing top-level `await`. A dynamic import’s callback style promises evaluation completion. A source-phase import gives the module source representation at an earlier phase.

| Boundary | Consequence |
| --- | --- |
| `module: "nodenext"` | Model Node’s current per-file ESM/CJS inference and resolver. The mode evolves with compiler versions |
| `moduleResolution: "bundler"` | Accept supported bundler conventions such as extensionless relative paths. Such output needs its intended loader |
| `module: "preserve"` | Keep input module forms where supported by the bundler and source dependencies |
| `exports` | Publish named entry points and conditions. Blocks customers from depending on undeclared internals |
| `imports` | Define package-local `#` specifiers consulted by the runtime resolver |
| `customConditions` | Extend checker condition resolution. A deployer or bundler must select corresponding conditions |
| `verbatimModuleSyntax` | Preserve value import structure and erase type-only positions explicitly |
| `rewriteRelativeImportExtensions` | Rewrite supported relative TypeScript extension specifiers at emit |
| `disableDynamicImportExtensionRewriting` | TypeScript 7.1 option to leave computed dynamic paths without the rewrite helper, preserving static rewriting |
| `paths` | Change compile-time lookup. Source and emitted specifiers stay as written unless another tool changes them |
| Resolution-mode attributes | Tell a type-only reference which ESM or CommonJS resolution mode to use |
| Import attributes | Carry host-directed meaning for a module request, such as JSON or text |
| Ambient module plus attributes | TypeScript 7.1 can distinguish declarations by attribute requirements. A host must still provide those semantics |
| `import source` | Obtain a source object, with a default import binding for the source phase |
| `import.source()` | Dynamic source-phase import |
| `AbstractModuleSource` | TypeScript 7.1’s generic source-phase module type from `esnext` |
| Deferred evaluation | Distinct proposal concerned with when module evaluation occurs after linking, rather than exposing source for the caller to instantiate |
| Potential dual package hazard | Separate CJS and ESM entry implementations can create two caches and distinct singleton identities |

TypeScript 7.1 accepts source syntax with suitable module mode and `esnext` declarations. Node 27 alpha can load WebAssembly source without instantiating it, giving a `WebAssembly.Module` suitable for repeated instantiation with different host imports. JavaScript source phase support remains a separate proposal and host question. A compiled Wasm module can be cached by identity. Each instance has its own state unless explicitly supplied shared memory or other imported mutable objects. Source imports differ from ordinary Wasm evaluation-phase imports, where the loader links and instantiates. [TypeScript 7.1 source phase](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#source-phase-imports) · [Node 27 alpha ESM source](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md) · [TC39 source phase proposal](https://github.com/tc39/proposal-source-phase-imports).

A numeric kernel and its TypeScript declaration can therefore be specialized together from a finite algebra. Define the ABI in terms of memory views, element counts, and explicit offset units. Instantiate once per host or worker with the required imports. If memory grows or is transferred, do not assume a cached view still covers the intended bytes. A source import can avoid repeated compilation in the same module graph. Per-call copies still follow the ABI’s memory strategy.

## Node 27 alpha and ECMAScript capability

**Node 27.0.0-alpha.0.4.0**, released December 17, 2026, reported **V8 15.6.75.60-node.15**, **libuv 1.52.1**, **SQLite 3.55.0**, **module ABI 153**, and **Node-API 10** on the official macOS arm64 binary. Node 27’s release policy allows native module ABI changes during Alpha and Current. Distinguish a classic V8/C++ addon’s module ABI from the supported Node-API contract, and both from the C ABI of a library loaded through FFI. Node’s V8 15.6 transition also changes serialization format and the compile-cache version policy. Persisted application data needs its own versioned format. [Official Node 27 alpha release](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.4.0) · [Node 27 initial V8 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0) · [Node release policy](https://github.com/nodejs/node/blob/main/doc/contributing/releases.md).

### Erasure and loader APIs

| Node 27 mechanism | Capability and limit |
| --- | --- |
| Type stripping | Stable lightweight execution. Erase type syntax while preserving positions and execute the resulting JavaScript |
| `module.stripTypeScriptTypes` | Stable in alpha.0.4.0. Its ABI accepts `mode: "strip"`, and rejects `"transform"` |
| `--experimental-transform-types` | Removed in Node 26. A separate transform is required for value-bearing TypeScript syntax |
| `--experimental-strip-private-modules` | Experimental relaxation for private packages under `node_modules`. Published source dependencies face the default refusal |
| `.mts` and `.cts` | Force ESM or CJS interpretation respectively. `.ts` follows package and loader rules |
| Strip boundary | Namespaces with runtime code, enum declarations, parameter properties, JSX, and unsupported JavaScript proposals need a suitable transform |
| `tsconfig.json` | Guide a checker or emitter. The native Node loader does not consume it as a transform plan |
| `module.registerHooks` | Release-candidate synchronous resolver and loader registration, returns a handle with deregistration |
| `module.register` | Deprecated asynchronous loader hook registration as of the alpha API docs |
| `with { type: "text" }` | Node text-module support unflagged in alpha.0.3.0. Portable declarations belong to the target loader’s contract |
| `findPackageJSON` | Locate package metadata. Package type alone does not decide every loader or extension path |
| `enableCompileCache` | Cache compilation artifacts across startup. Compatibility depends on the Node/V8 build and cache settings |
| `--enable-source-maps` | Resolve emitted stack spans through maps. Stripping preserves locations without emitting a map |

Node’s type stripper never runs TypeScript’s Go checker. The Node JavaScript module hook or a build can transform new syntax, but an ambient declaration in a TypeScript program cannot supply the implementation. For libraries deployed to several hosts, the compiler’s `lib` list, the output `target`, the runtime load path, and actual host capabilities form four separate contracts. [Node 27 TypeScript documentation](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/typescript.md) · [Node 27 module documentation](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/module.md).

### Spec stage, declaration exposure, and executable support

The observations below are for stock alpha.0.4.0 on macOS arm64. TC39 publication year and proposal stage are independent of that binary. Compiler `lib.esnext` declarations can precede a host’s implementation. [TC39 finished proposals](https://github.com/tc39/proposals/blob/main/finished-proposals.md) · [TC39 active proposals](https://github.com/tc39/proposals) · [TypeScript 7.1 library additions](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#new-library-methods).

| Construct | Node 27 alpha and design implication |
| --- | --- |
| `Temporal` | Present. Use `Instant` for elapsed-time position and `ZonedDateTime` for calendar intent. Calendar days and fixed hours differ at offset transitions |
| `Iterator.zip` and `zipKeyed` | Present. Joint iteration sets a stop mode, padding policy, and iterator cleanup contract |
| `Iterator.concat` | Present. Concatenates sequentially with iteration deferred to consumption |
| `Iterator.prototype.join` and `includes` | Present. Terminal consumers. `includes` can stop as soon as a match is produced |
| `Iterator.prototype.chunks` and `windows` | Absent in this binary. Stage 4 and specification inclusion are separate from V8 exposure |
| `AsyncIterator` global | Absent. Asynchronous iteration and async generators exist without a global helper constructor |
| `Promise.allKeyed` and `allSettledKeyed` | Absent. Proposal declarations are available under `esnext`. Ordinary promises created as inputs remain eager |
| `Promise.try` | Present. Invokes a callback and adopts its result or thrown error into a promise. The callback itself starts synchronously |
| `Promise.withResolvers` | Present. Construct a promise and its explicit completion functions for a coordination boundary |
| `Map.prototype.getOrInsertComputed` | Present. Lazily compute a missing entry. Keys present with `undefined` still count as present |
| `Uint8Array.setFromBase64` and `fromHex` | Binary encoders and decoders. In-place decoding exposes read/write counts and can support incremental framing |
| `Math.sumPrecise` | Present. Accurate binary floating-point sum across an iterable. Exact decimal domain arithmetic needs a separate representation |
| `Error.isError` | Present. Built-in error branding across realms avoids constructor identity dependence |
| `RegExp.escape` | Present. Escape literal text intended for insertion into a pattern |
| `JSON.parse` source context | Access original primitive lexemes where available. Big integers should be interpreted from source or encoded explicitly to avoid prior rounding |
| `Float16Array` | Present. Dense half-precision storage with conversion and rounding on writes and `number` on reads |
| `DisposableStack` and `AsyncDisposableStack` | Present. Compose several release obligations using standard disposal protocols |
| `Math.clamp` and `ShadowRealm` | Absent. APIs appearing in proposal discussions require a supported host implementation |
| `Symbol.metadata` | Absent. Emitted decorator support and runtime metadata availability are separate |
| Pipeline syntax | TC39 Stage 2. Library `pipe` and data-last composition are ordinary JavaScript |
| Pattern matching | TC39 proposal. A tagged sum and an exhaustive interpreter work without new runtime syntax |
| Type annotations proposal | TC39 proposal independent of both Node’s stripping engine and TypeScript’s compiler |
| `Atomics.waitAsync` and `Atomics.pause` | Present. Distinguish asynchronous waiting on shared state from a spin-loop hint |

Joint iteration’s key policy is independent of its length policy. Zipping time-series by tuple position assumes corresponding samples were collected together. To align by timestamp, use an ordered merge or a bounded join with a watermark. Different semantic operations can all return the same tuple type. The distinction belongs in the producer contract. [TC39 joint iteration](https://github.com/tc39/proposal-joint-iteration) · [Pipeline operator proposal](https://github.com/tc39/proposal-pipeline-operator) · [Pattern matching proposal](https://github.com/tc39/proposal-pattern-matching).

### Flagged V8 semantics and observable changes

| Feature or exact flag | Effect in Node 27 |
| --- | --- |
| `--js-defer-import-eval` | Enable experimental `import defer * as ns from "module"`. Resolution and loading still occur. Namespace access initiates applicable deferred evaluation |
| `--js-immutable-arraybuffer` | Enable the experimental immutable-buffer proposal, including `transferToImmutable`. Its change is to backing storage semantics, so creating another view cannot restore ordinary writes |
| `--js-regexp-buffer-boundaries` | Enable experimental Unicode-mode input-boundary assertions, including `\A` and `\z`. Their scope is the full input even under multiline matching |
| `--max-old-space-size` | V8 sizing override. The alpha release revised default heap sizing and counts Buffer and ArrayBuffer memory against heap pressure |
| `v8.cachedDataVersionTag` | Cache compatibility identity includes Node’s V8 patch revisions. Store emitted code separately from cached compilation state |
| `--wasm-<name>` | V8 15.6 renamed the earlier `--experimental-wasm-<name>` flag family |
| `Intl.Locale.prototype.variants` | Enabled with V8 15.6. Locale identifier variants are separate from the maximized language, region, and script |
| PowerSort | V8 uses this stable sorting strategy for large arrays. The comparator contract remains pure, consistent ordering |
| Await scheduling | V8 15.6 can spend fewer microtasks on `await`. Observable ordering dependent on counting incidental microtask turns is brittle |

Deferred evaluation, dynamic import, and source-phase import represent three useful module policies. A large dependency with costly top-level work may benefit from deferral if it is loaded eagerly and used rarely. A dependency that should incur neither module loading nor execution before selection can be loaded with a dynamic import. A Wasm module whose imports must be injected by the caller requires source instantiation. Node documents the three V8 flags in its initial alpha. TypeScript accepts supported `import defer` syntax without lowering it for engines that lack the feature. [Node 27 V8 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0) · [TypeScript defer import support](https://devblogs.microsoft.com/typescript/announcing-typescript-5-9/#support-for-import-defer) · [Immutable ArrayBuffer](https://github.com/tc39/proposal-immutable-arraybuffer) · [RegExp buffer boundaries](https://github.com/tc39/proposal-regexp-buffer-boundaries).

## Node 27 native boundaries

| Facility | Structural use |
| --- | --- |
| `node:ffi` | Experimental C ABI integration. Symbol signatures describe calling convention and representation at the foreign boundary |
| `DynamicLibrary`, `dlopen`, `dlsym`, `dlclose` | Keep the library and its code addresses under one owner. Symbols and callbacks cannot be used after their owning library or registration is released |
| `ffi.toBuffer` | Interpret native memory as bytes. A noncopying view needs a lifetime, bounds, alignment, and mutation contract |
| `ffi.exportArrayBufferView` | Copy a JS view into native memory according to the documented pointer and length contract |
| Node-API external memory | Model native ownership independently of V8 heap references and notify the engine of external allocation where appropriate |
| `node:sqlite` | Stable in this release. `Database` and `Statement` expose synchronous work, with compatibility aliases |
| `Statement.setReadBigInts` | Preserve SQLite 64-bit integer results through JS `bigint` when values exceed safe-integer range |
| `Statement.iterate` | Consume result rows incrementally. The statement and connection remain live for the cursor |
| `Database.createSession` | Capture SQLite changesets under connection and session lifetime |
| `Database.applyChangeset` | Interpret changes and conflict policy against a target database |
| `sqlite.backup` | Asynchronous backup API, separate from synchronous queries |
| `node:vfs` | Experimental virtual filesystem mounts with provider substitution |
| `MemoryProvider` and `RealFSProvider` | Supply files from memory or a physical tree under the VFS interface |
| `ComposableProvider` and `ZipProvider` | Compose providers or expose archive-backed content |
| `--vfs-load` | Mount a configured filesystem or archive for process startup, subject to its loader contract |
| `--build-sea` | Build a single executable. Embedded assets, module loading, compile cache, and executable portability remain distinct |
| `node:sea` | Access embedded assets by name and choose owned or raw memory according to the API |
| `node:zlib` ZIP APIs | Experimental ZIP archive and entry abstractions alongside stream codecs for gzip, Brotli, and Zstandard |
| `node:bench` | Early-development benchmark module requires `--experimental-bench` |
| `--process-timeout` | Stable in the 27 alpha series. Bound a process externally rather than assuming every operation cooperates with an internal abort |
| `node inspect --probe` | A point probe can capture expression values at chosen source positions without interactive stepping |

[Node 27 FFI API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/ffi.md) · [SQLite API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/sqlite.md) · [VFS API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/vfs.md) · [Single executable API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/single-executable-applications.md) · [ZIP API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/zlib.md) · [Bench API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/bench.md) · [Node 27 changelog](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/changelogs/CHANGELOG_V27.md).

A worker-owned database gives a useful **serialization domain**. The worker retains its connection, prepared statements, transaction boundary, and statement cache. Callers send a closed request union with correlation IDs and a typed result union. The parent can bound pending messages, recover from a worker exit, and fail all requests that received no observation. A message cancellation before the worker begins can retract a queued request. Once a synchronous statement runs, the worker cannot handle another cancellation message until the statement yields control. A timeout therefore bounds waiting while a commit can remain ambiguous. An operation replayed after ambiguous commit needs a domain idempotency strategy.

### Ownership and execution domains

| Construct | Consequence |
| --- | --- |
| `worker_threads.Worker` | Own a V8 isolate and loop. CPU-bound JavaScript can execute concurrently with its parent |
| `AsyncResource` | Attribute pooled worker completion and callbacks to the initiating async context |
| `AsyncLocalStorage.snapshot` | Capture current execution context for later callback entry |
| Transfer list | Move transferable backing storage and detach the sender’s ArrayBuffer where supported |
| `SharedArrayBuffer` | Share backing memory. Coordination and publication follow the Atomics memory model |
| `markAsUntransferable` | Keep specific objects out of transfer lists, useful for shared allocation pools |
| `Buffer.subarray` | View the same backing bytes. A small retained slice can keep a large source allocation alive |
| `Buffer.from(arrayBuffer, offset, length)` | Wrap backing bytes without copying. Passing a typed array to the other overload has different copy semantics |
| Structured clone | Copy supported structured state. Class prototypes, functions, and many runtime handles have distinct transfer or rejection behavior |
| `diagnostics_channel.tracingChannel` | Expose structured instrumentation without coupling domain operations to a particular telemetry backend |
| `perf_hooks.monitorEventLoopDelay` | Observe delay under load independently of throughput |
| `performance.eventLoopUtilization` | Measure time spent active versus idle. A busy worker or external native job can consume resources without raising the parent’s utilization |
| `process.memoryUsage` | Distinguish heap, RSS, external, and ArrayBuffer use |
| `--cpu-prof`, `--heap-prof` | Sample runtime CPU or allocations. Native compiler timing uses different tools |
| `stream.pipeline` | Coordinate backpressure and teardown across aware streams |
| `Readable.toWeb` and `fromWeb` | Adapt stream families. Strategy units, cancellation, and reader ownership remain visible design choices |

[Node 27 workers](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/worker_threads.md) · [Async context](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/async_context.md) · [Performance hooks](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/perf_hooks.md) · [Stream interoperability](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/stream.md).

A Node **worker pool**, a libuv **thread pool**, an Effect **fiber**, and a V8 **microtask** are separate schedulers. A fiber can express resource ownership and interruptible waiting. A synchronous CPU loop in a fiber still occupies the isolate. Worker transfer can avoid copying an owned backing store; repeated small transfers can instead lose to copying due to message overhead. Streaming with chunked typed views can bound allocation, but a queue retaining references to slices can keep their entire source buffers alive. Distinguish own byte budget, referenced backing-store budget, transfer boundaries, and concurrency limits when designing high-throughput pipelines.

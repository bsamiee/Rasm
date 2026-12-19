# TypeScript

## Correlated protocols and total interpreters

### Partial application at the schema boundary

This routing scheme for `n` operations creates `3n + 1` bindings for decoding, encoding, wrappers and dispatch. The independent choices are the request codec, the implementation and the reply codec for each operation. Here the codecs and receiver-independent service functions are already supplied.

```ts
const decodeReservation = Schema.decodeUnknownEffect(reservationRequest)
const encodeReservation = Schema.encodeEffect(reservationReply)
const reserve = (input: unknown) =>
  decodeReservation(input).pipe(Effect.flatMap(store.reserve), Effect.flatMap(encodeReservation))

const decodeFreeze = Schema.decodeUnknownEffect(freezeRequest)
const encodeFreeze = Schema.encodeEffect(freezeReply)
const freeze = (input: unknown) =>
  decodeFreeze(input).pipe(Effect.flatMap(store.freeze), Effect.flatMap(encodeFreeze))

const routes = { reserve, freeze }
```

Specialize the composition once per entry. `NoInfer` gives the two codecs authority over the domain types. The implementation supplies the additional failures and service requirements.

```ts
import { Effect, Schema, flow } from "effect"

const expose = <A, B, O, E, R, RD, RE>(
  input: Schema.Decoder<A, RD>,
  run: (request: NoInfer<A>) => Effect.Effect<NoInfer<B>, E, R>,
  output: Schema.Codec<B, O, unknown, RE>,
) => flow(
  Schema.decodeUnknownEffect(input),
  Effect.flatMap(run),
  Effect.flatMap(Schema.encodeEffect(output)),
)

const routes = {
  reserve: expose(reservationRequest, store.reserve, reservationReply),
  freeze: expose(freezeRequest, store.freeze, freezeReply),
}
```

Seven bindings become two. The composed functions still exist, allocated once per registration. Each accepts `unknown` plus optional parse options and returns `Effect<O, E | Schema.SchemaError, RD | R | RE>`. `Schema.Decoder` forgets the input’s encoded type. The output retains its decoded type because `run` must produce an admissible value. A plain `Schema.Encoder` would forget that constraint. Extracting a method that relies on `this` would lose its receiver in both versions. Pass a receiver-preserving closure at that entry. [Function composition](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Function.ts) · [Codec operations](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [Inference control](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#the-noinfer-utility-type)

### Preserving the key through two interpreters

The closed functions above discard the relation between each decoded request and its reply. A replay log that stores decoded commands needs that relation. An in-process interpreter should return the domain reply while a transport interpreter encodes it. Register each codec pair once, then project the operation family in the direction each interpreter needs. [Indexed access on mapped types](https://github.com/microsoft/TypeScript/pull/47109) · [Effect Schema](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts)

```ts
import { Context, Effect, Schema } from "effect"

const endpoint = <A, I, B, O>(
  request: Schema.Codec<A, I>,
  reply: Schema.Codec<B, O>,
) => ({
  request,
  reply,
  decode: Schema.decodeUnknownEffect(request),
  encode: Schema.encodeEffect(reply),
})

const inventory = {
  reserve: endpoint(
    Schema.Struct({
      bin: Schema.NonEmptyString,
      count: Schema.NumberFromString.check(Schema.isInt(), Schema.isGreaterThan(0)),
    }),
    Schema.Struct({ remaining: Schema.NumberFromString.check(Schema.isInt()) }),
  ),
  freeze: endpoint(
    Schema.Struct({ bin: Schema.NonEmptyString, reason: Schema.NonEmptyString }),
    Schema.Struct({ frozen: Schema.Literal(true) }),
  ),
}

type Operation = keyof typeof inventory
type Request<K extends Operation> = (typeof inventory)[K]["request"]["Type"]
type Encoded<K extends Operation> = (typeof inventory)[K]["request"]["Encoded"]
type Reply<K extends Operation> = (typeof inventory)[K]["reply"]["Type"]
type EncodedReply<K extends Operation> = (typeof inventory)[K]["reply"]["Encoded"]

type Command<K extends Operation = Operation> = {
  [P in K]: { readonly kind: P; readonly request: Request<P> }
}[K]

type Rejection =
  | { readonly _tag: "Frozen"; readonly bin: string }
  | { readonly _tag: "RevisionConflict"; readonly actual: bigint }

type Service = {
  readonly [K in Operation]: (request: Request<K>) => Effect.Effect<Reply<K>, Rejection>
}

class Inventory extends Context.Service<Inventory, Service>()("Inventory") {}

const protocol: {
  [K in Operation]: {
    readonly decode: (wire: unknown) => Effect.Effect<Request<K>, Schema.SchemaError>
    readonly encode: (reply: Reply<K>) => Effect.Effect<EncodedReply<K>, Schema.SchemaError>
  }
} = inventory

const invoke = <K extends Operation>(kind: K) =>
  (request: Request<K>) => Inventory.use((store) => store[kind](request))

const execute = <K extends Operation>(command: Command<K>) =>
  invoke(command.kind)(command.request)

const serve = <K extends Operation>(kind: K, wire: unknown) =>
  protocol[kind].decode(wire).pipe(
    Effect.flatMap(invoke(kind)),
    Effect.flatMap(protocol[kind].encode),
  )
```

With `serve("reserve", { bin: "B4", count: "3" })`, the service receives a numeric count and returns a numeric remaining quantity, which the response encoder serializes to a string. The same command through `execute` keeps the number. `Encoded<K>` can describe a typed client generated from the same relation, while the receiving server accepts `unknown`. Adding an operation adds one registry entry and one domain implementation to the supplied service. It reuses both interpretations without adding route-specific bindings, handler wrappers, or another dispatch table. The `protocol` annotation projects the inferred catalog to a mapped family for lookup. This version specializes codecs with no service requirements of their own. Carry `DecodingServices` and `EncodingServices` through that projection for effectful codecs with dependencies. It supplies checker evidence without duplicating runtime tables or moving work into nested expressions. Different transport policies, such as alternative status mapping or request-scoped tracing, can interpret the shared result independently.

A caller can instantiate `K` with the full operation union. Exposing the private `invoke` independently would allow such a caller to bind a union-typed key and later pass a request for a different key in that union. Its two callers hold the relation. `serve` selects both codecs and the service operation with the same captured runtime key. `execute` receives `Command<K>`, where mapping binds `P` to one key at a time before indexing makes the union. A positional API can express the equivalent relation with a union of labeled rest tuples. Calling a union of unrelated functions otherwise requires a parameter acceptable to every member, sometimes reducing to `never`. [Dependent rest parameter analysis](https://github.com/microsoft/TypeScript/pull/47190) · [Correlated properties and callbacks](https://github.com/microsoft/TypeScript/pull/47109).

A closed registry lets a server, documentation generator, and replay interpreter agree on all cases. Open extension changes the contract. A typed builder can return a registry whose type grows with the installation calls that created it. Module augmentation can instead establish a key family across independently compiled packages. Declaration merging updates the checker as soon as the augmentation enters its program. Only runtime installation puts the handler in the process. Multi-instance plug-ins also need a host policy for key identity, duplicate installation, and unloading while jobs still hold references. [Module augmentation](https://www.typescriptlang.org/docs/handbook/declaration-merging.html#module-augmentation).

The command’s shape can guarantee that freezing has a reason. Stored state determines whether a particular reservation is admissible, and a concurrent write can invalidate that decision between read and commit. Model the stored state as a sum, specify a pure transition over the state and command, then give the interpreter an atomic commit operation with expected revision and a typed conflict. Replaying the pure transition against a new revision can change the answer. Replaying an external side effect needs its own idempotency contract.

## Direction of inference

A generic call signature decides which participant supplies evidence. A declaration can infer a row from independent column definitions, project the same row into a consumer, and constrain secondary arguments without letting them renegotiate that row. Reverse mapped inference works particularly well with a homomorphic target. Each property supplies candidates for its own indexed position. The checker can then use those candidates for contextual typing. A key-remapped façade can obscure the evidence the checker needs to reverse the mapping. Accept the inferable representation and derive the façade afterward. [Checker inference notes](https://github.com/microsoft/TypeScript/wiki/Reference-Checker-Inference#reverse-mapped-types) · [Context-sensitive functions in objects and arrays](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-7.html#improved-function-inference-in-objects-and-methods).

```ts
type Columns<Row> = {
  [K in keyof Row]: {
    decode: (input: string) => Row[K]
    format: (value: Row[K]) => string
  }
}

const defineColumns = <Row,>(columns: Columns<Row>) => columns

const columns = defineColumns({
  amount: {
    decode: (input: string) => BigInt(input),
    format: (value) => value.toString(10),
  },
  recorded: {
    decode: (input: string) => new Date(input),
    format: (value) => value.toISOString(),
  },
})
```

Here the decoders have explicit input types. Their return types supply candidates without waiting for contextual typing, and `format` receives a contextual parameter type for its own column. Removing both annotations can leave the reverse-mapped properties without an inference source because the initializers become context-sensitive. A schema value with a concrete output type also supplies independent evidence. Currying can split the choice of a caller-supplied type argument from a later inference problem. Generic defaults fill omitted arguments when a call supplies explicit arguments. They offer no placeholder for partial inference. [Type parameter defaults](https://www.typescriptlang.org/docs/handbook/2/generics.html#generic-parameter-defaults) · [Partial type argument inference proposal](https://github.com/microsoft/TypeScript/issues/26242).

| Syntax | Effect on inference or assignment |
| --- | --- |
| `<const T extends readonly string[]>` | Preserves literal tuple candidates from inline expressions. A mutable constraint can force a widened fallback |
| `NoInfer<T>` | Removes a candidate source while preserving the assignability obligation |
| `value satisfies Contract` | Contextually checks the initializer and retains the resulting expression type |
| `value as const satisfies Contract` | Preserves component literals and readonly tuple structure before checking the contract |
| `fn<T>` as an expression | Instantiates compatible call or construct signatures. Runtime value remains the original function |
| `[context: C, ...args: A, signal: AbortSignal]` | Variadic tuple retains positional meaning across higher-order binding |
| `fn(this: Receiver, ...args: A): R` | Exposes and checks the receiver relation. The `this` parameter erases |
| `abstract new (...args: A) => T` | Accepts abstract constructors for inspection or subclassing. Constructing requires a concrete signature |
| `<T,>(value: T) => value` | Disambiguates a generic arrow from JSX in a TSX grammar |
| `in T`, `out T`, `in out T` | Documents and checks variance annotations for relevant instantiation-based comparisons |

A `const` binding prevents rebinding, `as const` preserves literal structure in an expression, and a `const` type parameter chooses how inline arguments contribute candidates. None freezes an existing object at runtime. `<const K extends string>(choices: readonly K[], preferred: NoInfer<K>)` infers the union from the literal choices and checks the preferred key against it. A caller passing previously widened `string[]` supplies only `string`. Preserving the literals upstream or decoding dynamic membership produces distinct evidence. A rest adapter `<Head, Tail extends unknown[], Out>(fn: (head: Head, ...tail: Tail) => Out, head: Head) => (...tail: Tail) => Out` preserves the remaining argument relation. An overloaded function's implementation signature remains private to callers. Conditional extraction with `Parameters` or `ReturnType` sees the last overload signature. Expose a mapped family if consumers need to transform all input/output pairings. [Const type parameters](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#const-type-parameters) · [`NoInfer`](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#noinfert) · [Instantiation expressions](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-7.html#instantiation-expressions) · [Variadic tuple types](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-0.html#variadic-tuple-types).

Under `strictFunctionTypes`, a function-valued property receiving every member of a union can substitute for one receiving a particular member. Method parameter comparison retains bivariance. A public write capability declared with method syntax can therefore accept a narrower implementation than callers can safely use. A read-only producer is covariant. A capability exposing both reads and writes usually needs invariance. Variance annotations influence comparisons of instantiations of the same generic declaration. Structural comparisons with other declarations still follow their member shapes. [Strict function types](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-2-6.html#strict-function-types) · [Variance annotations](https://www.typescriptlang.org/docs/handbook/2/generics.html#variance-annotations).

## Evidence, refinement, and quantification

Control-flow analysis attaches evidence to a use site. TypeScript can preserve correlation when destructuring a discriminated union into unassigned bindings, propagate an aliased condition, and retain some captured-variable narrowings after a last assignment. Mutation through a callback or another reference can outlive the evidence. Across a suspension, capture the independent field value needed by the operation or obtain a new fact from its owner. Capturing an object reference preserves only that reference. `readonly` limits writes through an access path, including readonly tuple operations. It grants neither transitive immutability nor exclusive ownership. [Aliased conditions and discriminants](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-4.html#control-flow-analysis-of-aliased-conditions-and-discriminants) · [Destructured unions](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-6.html#control-flow-analysis-for-destructured-discriminated-unions) · [Preserved narrowing in closures](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#preserved-narrowing-in-closures-following-last-assignments).

Inferred predicates require a single explicit boolean-returning path without parameter mutation, among other conditions. A predicate partitions the input in both directions. `value !== undefined` can characterize present numbers. `!!value` also rejects zero or `NaN`. An explicit `x is T` or `asserts x is T` is a promise made by the implementation. In an exhaustive eliminator, bind an uncovered variant to `never` or supply every key in a mapped eliminator. A fresh object literal can get an excess-property diagnostic under a contextual contract while a bound value with extra members remains structurally assignable. An exact wire shape requires a codec policy. A generic equality trick involving nested conditional assignability gives implementation-dependent results for some structural forms. [Inferred type predicates](https://devblogs.microsoft.com/typescript/announcing-typescript-5-5/#inferred-type-predicates) · [TypeScript FAQ on type equality](https://github.com/microsoft/TypeScript/wiki/FAQ#the-operator-doesnt-give-the-result-i-expect).

| Evidence boundary | Static result |
| --- | --- |
| `unknown` | Operations require narrowing or decoding after entry from external data |
| `any` | Assignment and inference can propagate unchecked claims through ordinary generic code |
| `exactOptionalPropertyTypes` | `key?: A` allows absence on writes. Present `undefined` requires an explicit value type. Reads can still yield `undefined` |
| `noUncheckedIndexedAccess` | A lookup through an index signature or arbitrary array index can yield `undefined` |
| `strictBuiltinIteratorReturn` | Completion types of standard iterators avoid the historical `any` in `next().value` |
| `unique symbol` brand | Distinct static units can share representation. Construction and conversion establish the nominal claim |
| `#field in value` | Runtime check for the declaring class's private brand, including a receiver reached through an alias |

A type parameter can be existential at one boundary and universal at another. A heterogeneous collection can seal each hidden value together with an operation accepting exactly that value type. Its consumer can open the package through a generic visitor. Storing each side independently as `unknown` loses the relation, and a consumer with a narrow parameter type cannot substitute for a universally quantified visitor.

```ts
type PackedMeasurement = {
  use: <Out>(visit: <A>(value: A, encode: (value: A) => Uint8Array) => Out) => Out
}

const pack = <A,>(
  value: A,
  encode: (value: A) => Uint8Array,
): PackedMeasurement => ({
  use: (visit) => visit(value, encode),
})

const encodeBatch = (items: Iterable<PackedMeasurement>) =>
  Iterator.from(items).map((item) => item.use((value, encode) => encode(value)))
```

The producer chooses the hidden `A`. The consumer chooses `Out`, and its visitor works for every `A`. Defining the visitor as `(value: unknown, encode: (value: unknown) => Uint8Array) => Out` would let it hand anything to the encoder. The generic quantifier confines operations to their type relationship. It provides no linear guarantee about a resource hidden inside the closure. A callback scope can control which operations are available while a resource is live, while runtime disposal still owns the lifetime. [Generic call signatures](https://www.typescriptlang.org/docs/handbook/2/generics.html#generic-types) · [Type compatibility and soundness](https://www.typescriptlang.org/docs/handbook/type-compatibility.html#a-note-on-soundness) · [Iterator helpers](https://tc39.es/ecma262/#sec-iterator-objects).

## Type-level projection, distribution, and termination

A homomorphic mapped type of the form `{ [K in keyof T]: U }` preserves the key structure of `T`, including tuple handling. `-` and `+` alter optional or readonly modifiers, and a remapping clause can remove a key by resolving to `never`. Remapping a homomorphic tuple's keys via `as` loses the ordinary tuple transformation path. Remapping several properties to one output name combines their value contributions. Treat event name generation and field projection as separate operations when reversibility matters. [Mapped types and key remapping](https://www.typescriptlang.org/docs/handbook/2/mapped-types.html) · [Mapped types on tuples and arrays](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-3-1.html#mapped-types-on-tuples-and-arrays).

A conditional with a naked type parameter on the left of `extends` iterates union constituents. `[T] extends [U]` asks whether the entire union is assignable. A distributive conditional on `never` has zero inputs. `[T] extends [never]` explicitly checks for an empty input. Bound `infer R extends string` inside the matching pattern when the extracted value must satisfy a constraint. Multiple inference sites can yield unions from covariant positions or intersections from contravariant positions. Intersection-producing tricks can erase information when cases conflict. [Conditional types](https://www.typescriptlang.org/docs/handbook/2/conditional-types.html) · [Constraints on `infer`](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-7.html#extends-constraints-on-infer-type-variables) · [Conditional inference rules](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-2-8.html#type-inference-in-conditional-types).

TypeScript 7.1 distinguishes a distributed constituent from the original type parameter in constraint solving. Given `T = "read" | "write"` and `Allowed = "read"`, the caller supplies evidence that `Allowed extends T`. Inside a branch distributing over `T`, the current constituent can be `"write"`. A helper demanding that `Allowed` be assignable to that constituent now needs an additional proof. Invert the relation when the semantics are per-case membership. Suppress distribution when the contract concerns the union as a whole. [7.1 distributive type parameter checks](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#stronger-checks-when-using-distributive-type-parameters).

```ts
type PermittedCase<All extends string, Allowed extends All> =
  All extends Allowed ? { operation: All; access: "allowed" } : never

type Permission = PermittedCase<"read" | "write", "read">

type Capture<S extends string> = S extends `:${infer Name}`
  ? Name extends "" ? never : Name
  : never

type Captures<Path extends string, Seen extends string = never> =
  Path extends `${infer Head}/${infer Tail}`
    ? Captures<Tail, Seen | Capture<Head>>
    : Seen | Capture<Path>

type RouteArguments<Path extends string> =
  string extends Path ? ReadonlyMap<string, string> :
  Path extends string ? Readonly<Record<Captures<Path>, string>> : never

type Routes = RouteArguments<"/bins/:bin" | "/lots/:lot/revisions/:revision">
```

The outer distributive form preserves each route's distinct parameter object. Moving the distribution to `Captures` alone would gather names from both routes into one required object. Widened `string` yields a map with potentially missing entries and delegates grammar to runtime. The static grammar recognizes segment prefixes. A runtime grammar allowing escaped separators, duplicate capture names, or optional segments needs a source that defines those semantics once. A generated declaration is appropriate when a grammar grows enough that downstream instantiation repeats work better performed during generation. [Template literal types](https://www.typescriptlang.org/docs/handbook/2/template-literal-types.html) · [Recursive conditional types and tail recursion](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-5.html#tail-recursion-elimination-on-conditional-types).

Tail recursion removes some intermediate type instantiations when a branch directly returns the next conditional computation. It cannot eliminate the cost of multiplying unions inside a template or of expanding a distinct accumulator state at each step. Keep interpolation cardinality and recursive branching bounded. TypeScript imposes resource limits on instantiation and comparison, independent of runtime stack safety. A named public contract can avoid recreating large anonymous inferred structures in declarations. A named reusable type can also give the checker a stable relation to cache. `--extendedDiagnostics` estimates aggregate cost, `--generateTrace` attributes it to operations, and native `--pprofDir` profiles compiler processes. Compare the same roots and options across toolchains. [Compiler performance guidance](https://github.com/microsoft/TypeScript/wiki/Performance) · [Native command options](https://github.com/microsoft/typescript-go/issues/3054) · [7.1 optimizations](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#optimizations).

## Algebra representation, specialization, and fusion

A predicate implemented directly as a closure composes with functions and hides its structure. A first-order expression tree exposes constructors to inspection, normalization, serialization, and compilation. A **fold algebra** defines the interpretation of each constructor while traversal owns recursion. A final encoding gives the program a generic algebra and lets each interpreter choose its representation. A **hylomorphism** combines unfolding a seed and consuming each generated layer to avoid retaining the intermediate tree when the producer and consumer can fuse. None of these structures chooses a stack or allocation policy by itself.

A typed final encoding can specialize the same program to a column scan, a parameterized query, or a symbolic explanation. One constructor creates a reusable reference to a field. The interpreter chooses how a reference becomes a closure, offset, or expression node. TypeScript lacks direct quantification over type constructors. Effect's `HKT.TypeLambda` and `HKT.Kind` encode the parameter slot used in this example. Additional slots can carry required services, failure, and output in a richer interpreter. [Effect HKT implementation](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/HKT.ts).

```ts
import type { HKT } from "effect"

type Column = "mass" | "limit"

type Term<F extends HKT.TypeLambda, A> = HKT.Kind<F, never, never, never, A>

interface Comparison<F extends HKT.TypeLambda> {
  column: (field: Column) => Term<F, number>
  literal: (value: number) => Term<F, number>
  add: (left: Term<F, number>, right: Term<F, number>) => Term<F, number>
  gte: (left: Term<F, number>, right: Term<F, number>) => Term<F, boolean>
}

const exceedsWithAllowance = <F extends HKT.TypeLambda>(
  algebra: Comparison<F>,
  allowance: number,
) =>
  algebra.gte(
    algebra.add(algebra.column("mass"), algebra.literal(allowance)),
    algebra.column("limit"),
  )

type Read<A> = (index: number) => A

interface ColumnScan extends HKT.TypeLambda {
  readonly type: Read<this["Target"]>
}

const scan = (fields: Record<Column, Read<number>>): Comparison<ColumnScan> => ({
  column: (field) => fields[field],
  literal: (value) => () => value,
  add: (left, right) => (i) => left(i) + right(i),
  gte: (left, right) => (i) => left(i) >= right(i),
})
```

A scan chooses readers once when specializing the expression. It can use a row lookup, a typed column, or a decoded binary view under the same concrete interpreter interface. A query interpreter can lower `column` through a fixed identifier map and `literal` to a bound parameter. Pushing `gte` through another operation requires preserving the relevant semantics. SQL's null comparisons and arithmetic domain can differ from JavaScript's `NaN`, infinities, and binary64 operations. A rewrite valid for total finite numbers can discard a case that the public algebra accepts. Move the admissible numeric domain into the representation or make interpretation differences explicit. A serializable syntax tree is often preferable for persisting plans, reporting a precise failing subexpression, and applying optimizer passes.

A second interpretation gives **abstract interpretation** over a finite powerset. It computes the columns the reader must acquire. Literal nodes require no input. Both binary operators use set union.

```ts
interface Dependencies extends HKT.TypeLambda {
  readonly type: ReadonlySet<Column>
}

const dependencies: Comparison<Dependencies> = {
  column: field => new Set([field]),
  literal: () => new Set(),
  add: (left, right) => left.union(right),
  gte: (left, right) => left.union(right),
}
```

`exceedsWithAllowance<Dependencies>(dependencies, 0)` returns the set containing `mass` and `limit`. The same field occurring twice contributes one dependency because union is idempotent. That fact permits loading a column once. It gives no license to discard a numeric operand in the evaluator. With a conditional constructor, union over both branches would conservatively approximate reads. A more precise planner could specialize a branch whose condition is known at binding time. [Set operations](https://tc39.es/ecma262/#sec-set.prototype.union)

A **transducer** transforms a consumer while leaving its accumulator type universally quantified. A reducer's private state remains independent of filtering, projection, and early termination. Compared with a pipeline of eager arrays, traversal can consume one item at a time without materializing each transformation's output. The source interpreter owns traversal and iterator closure.

```ts
type Reduced<S> =
  | { readonly done: false; readonly state: S }
  | { readonly done: true; readonly state: S }

type Step<S, A> = (state: S, value: A) => Reduced<S>
type Transducer<A, B> = <S>(step: Step<S, B>) => Step<S, A>

const select = <A,>(accept: (value: A) => boolean): Transducer<A, A> =>
  (step) => (state, value) => accept(value) ? step(state, value) : { done: false, state }

const project = <A, B>(read: (value: A) => B): Transducer<A, B> =>
  (step) => (state, value) => step(state, read(value))

const compose = <A, B, C>(
  first: Transducer<A, B>,
  second: Transducer<B, C>,
): Transducer<A, C> => (step) => first(second(step))

const scanLimitViolations = (fields: Record<Column, Read<number>>, allowance: number) =>
  compose(select(exceedsWithAllowance(scan(fields), allowance)), project(fields.mass))
```

For an accepted row, `scanLimitViolations` calls `fields.mass` twice, once in the predicate and once in the projection. This is observationally sound for a stable column load. With a destructive cursor or costly conversion, project the row to `{ mass, limit }` once, then filter and project the retained value. Fusing traversals does not perform common subexpression elimination. A sink taking the first violation can terminate the scan and close its source. A fold computing statistics sees every violation. Windowing, framing, or decoding a final partial record needs initialization and a separate completion operation, since no final item may arrive to trigger a flush. Allocating a `Reduced` object for each passed row can dominate a hot numeric kernel. Specialize and profile at the adapter boundary. Native iterator helpers already express common lazy composition, and their terminal operations implement iterator cleanup. A custom consumer algebra earns its complexity when it shares a policy across sources, retains a stateful sink protocol, or can be lowered to a different execution representation. [Iterator helpers specification](https://tc39.es/ecma262/#sec-iterator-objects).

## Codecs, version boundaries, and patch algebra

A codec defines both the values a boundary accepts and the canonical form it emits. `decode(encode(domain))` can preserve domain meaning even when `encode(decode(wire))` normalizes spelling, order, or precision. Encode and decode environments can differ. Effect 4.2.1 exposes them in `Schema.Codec<A, I, RD, RE>`. `Schema.Schema<A>` expresses the decoded information needed by a consumer indifferent to representation. A schema AST can support inspection, JSON Schema projection, or generating samples within the supported nodes. A custom transformation remains an executable interpretation with its own assumptions. JSON Schema projection and `toStandardSchemaV1` expose narrower contracts than the full codec. [Schema source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [Schema transformations](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/SchemaTransformation.ts) · [Standard Schema specification](https://standardschema.dev/).

```ts
import { Schema } from "effect"

const Grams = Schema.NumberFromString
  .check(Schema.isInt(), Schema.isGreaterThan(0))
  .pipe(Schema.brand("Grams"))

const Measurement = Schema.TaggedUnion({
  Weigh: { grams: Grams },
  Archive: {},
})

const MeasurementJson = Schema.fromJsonString(Measurement)
const decodeMeasurement = Schema.decodeUnknownResult(MeasurementJson)
const encodeMeasurement = Schema.encodeResult(MeasurementJson)

type Reading = typeof Measurement.Type
type WireReading = typeof Measurement.Encoded
```

The encoded string can contain a numeric spelling the decoder normalizes, while the decoded value is a branded number. A decimal-preserving protocol can instead use scaled integers or a decimal domain with a specified scale. Brands distinguish units but confer no precision. `Schema.toCodecJson` derives a JSON-compatible codec. `Schema.toJsonSchemaDocument` describes the supported wire structure. `Schema.check` refines the value where it occurs in the schema composition. `Schema.decodeTo` and `SchemaTransformation` make directional composition explicit. `Schema.Opaque` can bound what clients retain about a codec's inferred structure. `Schema.suspend` defers recursive schema construction. Unbounded or cyclic runtime input still needs an explicit traversal policy. `Schema.TemplateLiteralParser` makes parsed segments part of the decoded value when the grammar fits. `TaggedClass` and `TaggedError` are appropriate when construction and class identity are part of that value. `toTaggedUnion` derives operations on an existing discriminated union. [Effect schema source](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts).

A PATCH shape with `label?: string | null` supports keep, clear, and replace. `patch.label ?? previous.label` collapses clear into keep. Decode one layer into a sum `Keep | Clear | Replace<A>`, then interpret that sum over the current value. When composing two patches on the same field, a later explicit operation supersedes an earlier one, and `Keep` is the identity. Composing across fields is a product of those decisions. A dependent invariant spanning fields belongs to the resulting state transition.

| Encoded input | Schema choice |
| --- | --- |
| Missing key distinct from explicit undefined | `optionalKey` plus a value schema that excludes undefined |
| Either missing or undefined | `optional`, with normalization only if the protocol defines it |
| Required key with undefined or null | `UndefinedOr` or `NullOr` with ordinary required-key semantics |
| Absence represented in the domain | `OptionFromOptionalKey` to decode omission into `Option` |
| Defaults on ingress | `withDecodingDefaultKey` for omission, `withDecodingDefault` for omission or undefined |
| Defaults on construction | `withConstructorDefault`, independent of ingress decoding |

JSON drops undefined object properties and represents undefined array entries as null. No TypeScript option changes that wire behavior. Schema parsing can omit, preserve, or reject surplus fields through `onExcessProperty`. Surplus preservation can enable a read-modify-write proxy to round-trip fields it does not interpret. Rejecting surplus is useful when a misspelled field changes meaning, particularly under merge semantics. `errors: "all"` can collect independent issues and still needs the input to each dependent decoding stage. An effectful decoder preserves its requirements and typed failure. A synchronous one can return a `Result` when the boundary has no effects to supply. [ECMAScript JSON serialization](https://tc39.es/ecma262/#sec-json.stringify) · [Effect schema parsing options](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/SchemaAST.ts).

## Effect, layer, and scope as separate graphs

### Let elimination, sharing and applicative composition

A chain of `const snapshot = await pin(id)`, `const cr = await credits(snapshot)`, `const dr = await debits(snapshot)`, `const net = cr - dr` imposes a total order. Its data dependencies form a fork and a join. Both reads require the same snapshot. Neither computes the input to the other.

```ts
import { Effect, flow } from "effect"

interface Snapshot {
  readonly account: string
  readonly revision: bigint
}

interface Ledger<E, R> {
  readonly pin: (account: string) => Effect.Effect<Snapshot, E, R>
  readonly credits: (at: Snapshot) => Effect.Effect<bigint, E, R>
  readonly debits: (at: Snapshot) => Effect.Effect<bigint, E, R>
}

const balance = <E, R>({ pin, credits, debits }: Ledger<E, R>) => flow(
  pin,
  Effect.flatMap(at => Effect.zipWith(
    credits(at),
    debits(at),
    (credit, debit) => ({ at, net: credit - debit }),
    { concurrent: true },
  )),
)
```

**Let elimination** inlines a pure single-use projection into its consumer. **Let insertion** gives a shared computation exactly one evaluation point. Here `flatMap` binds the result of pinning once per execution. Binding `const pinned = pin(id)` and running `pinned` twice can acquire two revisions. Sharing an effect description and sharing its result have different observable behavior.

**Applicative composition** expresses independent inputs to a combining function. `zipWith` accepts a separate scheduling decision. Concurrent reads require a snapshot that survives both operations and a store that permits simultaneous reads. They can change which errors are observed and whether a losing operation starts. Omit the concurrency option for sequential access to a single session. When later operations need most earlier fields, `Effect.bindTo` and `Effect.bind` build a named product incrementally. When only the combined result escapes, the continuation above avoids allocating that intermediate record. [Composition and concurrency](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts)

### Interruption and error channels

`Effect<A, E, R>` tracks success, expected failure and required services independently. `Effect.all` preserves the shape of a tuple or record. `Effect.forEach` traverses an iterable under its concurrency policy. `validate` and `partition` retain different information about multiple failures and successes. `Effect.gen` uses the JavaScript generator's `yield*` delegation as an Effect composition form. The interpreter resumes successful yields and handles failure, interruption, and environment. `Effect.fn` gives the composed function a named tracing operation, while `fnUntraced` avoids that named span. `Cause<E>` records expected failure, defects, and interruption. `Exit<A, E>` exposes the entire observed outcome as data. `catchTag` and `catchTags` eliminate selected expected errors. `catchCause` has a broader recovery contract. `orDie` moves an expected failure into the defect channel, changing what downstream handlers can observe by type. [Effect](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts) · [Cause](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Cause.ts) · [Exit](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Exit.ts).

A promise can already be running by the time it becomes an argument. `Effect.tryPromise` takes a thunk and maps rejection or a synchronous throw at that boundary. It also supplies an interruption signal. `Effect.promise` reports a rejection as a defect. The parallel synchronous distinction is `Effect.try` versus `Effect.sync`. Use `Effect.suspend` when even constructing the next effect needs to be delayed. Callback registration may return an interruption cleanup through `Effect.callback`. Delaying a promise adapter gives the interpreter control over when it starts. Capability for interruption comes from the producer.

In an HTTP adapter, response status belongs to the result of receiving headers. Decoding starts only after choosing a status policy. A request can fail before headers, during body consumption, or while interpreting the decoded value. Treating every rejection as invalid JSON confuses retryable transport failures with stable data. The following adapter passes the signal to fetch and consumes the body in the same promise scope. Cancelling that signal can abort body consumption after the response's headers have arrived.

```ts
import { Data, Effect } from "effect"

class RequestFailed extends Data.TaggedError("RequestFailed")<{
  readonly cause: unknown
}> {}

class UnexpectedStatus extends Data.TaggedError("UnexpectedStatus")<{
  readonly status: number
}> {}

const readBody = (url: URL) =>
  Effect.tryPromise({
    try: async (signal) => {
      const response = await fetch(url, { signal })
      if (response.ok) return { kind: "body", text: await response.text() } as const
      await response.body?.cancel()
      return { kind: "status", status: response.status } as const
    },
    catch: (cause) => new RequestFailed({ cause }),
  }).pipe(
    Effect.flatMap((outcome) =>
      outcome.kind === "body"
        ? Effect.succeed(outcome.text)
        : Effect.fail(new UnexpectedStatus({ status: outcome.status })),
    ),
  )
```

A decoder can then distinguish malformed JSON from schema failures. On an unexpected status the example cancels the body, allowing Node's Undici fetch to release associated resources. A cleanup rejection currently becomes `RequestFailed`. Preserve the status and cleanup cause together if both need to remain visible. If the error includes diagnostic text, cap consumption before decoding to bound bytes. [Fetch body consumption and abort](https://fetch.spec.whatwg.org/#concept-body-consume-body) · [Undici resource implications](https://github.com/nodejs/undici#garbage-collection).

### Service construction and finalization

`Layer.merge` combines outputs from independent layers. `Context.Service` defines a runtime key and a static service contract. `Context.Reference` supplies a default under an absent override. `Layer.effect` constructs a service with scoped ownership. `Layer.provide` supplies a construction dependency and exposes the receiving layer's outputs. `Layer.provideMerge` also exposes the dependency's outputs. A service can require a context when invoked even after all its construction dependencies have been supplied. A `Layer.MemoMap` memoizes shared construction nodes, and `Layer.fresh` opts the node out of sharing. Keep request-specific context out of a long-lived memoized constructor. Reuse the graph across independent host calls with `ManagedRuntime.make` and give that runtime a deliberate owner. [Context](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Context.ts) · [Layer](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Layer.ts) · [ManagedRuntime](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/ManagedRuntime.ts).

Lexical resource management releases registrations in reverse order through `Symbol.dispose` or `Symbol.asyncDispose`. `await using` handles asynchronous cleanup, including `AsyncDisposableStack`, and accepts synchronous disposables. If a resource disposer throws while another exception is active, `SuppressedError` retains both exceptions. `DisposableStack.adopt` attaches cleanup to a foreign value, `defer` registers cleanup without a value, and `move` transfers the registered obligations. Moving the stack supplies no new guarantee about aliases to any registered object. A borrowed view or handle can still escape an owner if the API reveals it. [Explicit resource management semantics](https://tc39.es/ecma262/#sec-disposablestack-objects) · [TypeScript 5.2 resource management](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-2.html#using-declarations-and-explicit-resource-management).

Effect `acquireRelease` brackets acquisition and finalizer registration under a scope, with uninterruptible acquisition by default. `acquireUseRelease` expresses the resource use directly, and `acquireDisposable` bridges ECMAScript disposal. An interruptible foreign acquire that reports a resource after the waiter has cancelled must still arrange release. A scope ends owned work, but a foreign producer can continue if it ignores the interruption signal. `forkChild` ties work to a parent fiber. `forkScoped` and `forkIn` use the surrounding or supplied scope, while `forkDetach` gives execution an independent lifetime. `Fiber.join` observes the success or failure and inherits fiber state according to its contract. `Fiber.await` returns an `Exit`. `Fiber.interrupt` sends an interruption and awaits completion. `uninterruptibleMask` can protect an acquire-to-register interval while allowing an inner region to restore its prior interruptibility. [Scope](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Scope.ts) · [Fiber](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Fiber.ts) · [Interruption operations](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts).

`Effect.race` selects a success, while `Effect.raceFirst` selects the first completion, including failure. `timeout` adds a deadline to the operation's contract. Interruption and finalizer completion can outlast the deadline, so a waiting deadline and a cleanup deadline need distinct handling. An `AbortSignal.any` composition lets a host producer stop for ownership cancellation or a deadline and retains the winning abort reason. `retry` schedules failed executions. `repeat` schedules successful ones. Effect's `Schedule.max` selects the larger delay and stops when either constituent stops. `Schedule.min` uses the earlier available delay and continues while either constituent continues. Combining `Schedule.exponential` with `Schedule.recurs` using `max` caps the recurrence count. `Schedule.jittered` randomizes the delay without supplying an attempt limit. A retry budget also needs time remaining, error classification, and an operation safe to repeat after a partial write. [Schedule composition](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schedule.ts) · [Abort signals](https://dom.spec.whatwg.org/#interface-AbortSignal).

## Demand, ordering, and replay

A stream defines how work starts and where pressure is absorbed. It can be pull-based and still allocate an entire page before its first record becomes observable. Budget bytes across transport, parser, output reorder storage, and retained backing buffers. An item count bounds only a queue whose item sizes are already bounded. In an ordered concurrent map, a slow early item can retain completed later results. Unordered output releases that storage sooner while moving ordering and correlation obligations downstream.

```ts
import { Effect, Option, Schema, Stream } from "effect"

type Cursor = string | undefined

const decodeReading = Schema.decodeUnknownEffect(Measurement)

const firstArchive = <E, R>(
  read: (cursor: Cursor) => Effect.Effect<{
    readonly records: readonly unknown[]
    readonly next: Cursor
  }, E, R>,
) =>
  Stream.paginate<Cursor, unknown, E, R>(undefined, (cursor) =>
    Effect.map(read(cursor), ({ records, next }) =>
      [records, Option.fromUndefinedOr(next)] as const,
    ),
  ).pipe(
    Stream.mapEffect((value) => decodeReading(value)),
    Stream.filter((value) => value._tag === "Archive"),
    Stream.runHead,
  )
```

The terminal consumer can stop at the first archive without requesting a later page. A malformed record encountered before that archive fails the interpretation. Filtering before decoding would change when errors become visible and can bypass checks on nonmatching data. A bounded concurrency option can start work for records after the first desired result. A cursor implementation that eagerly fetches its successor changes the demand contract even with a sequential consumer. A `Sink` can interpret one prefix and leave data. `Stream.peel` exposes that remainder under the original pull's scope. `Channel` is appropriate when input, output, failure, and completion all participate in a reusable protocol. [Effect Stream](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Stream.ts) · [Sink](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Sink.ts) · [Channel](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Channel.ts).

A hot push source without a pause API forces a policy at the adapter. `Stream.callback` exposes a producer queue, while `Stream.share` makes upstream work, replay, and subscriber lag part of one contract. Dropping the newest event preserves older pending work, sliding drops the oldest, and suspension requires a cooperative producer. `Stream.switchMap` gives a new inner stream precedence over the previous one. `FiberMap.run` scopes work by key where concurrent keys stay independent. A shared result represented by `Deferred` needs a policy for which owner cancels the producer when multiple waiters leave. `PubSub` fans out to subscribers. Queue capacity limits waiting elements, while `Semaphore.withPermits` can constrain the work already in flight. A partitioned permit budget can allocate service among keys. Effect 4.2.1 marks `PartitionedSemaphore` unstable. [Queue](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Queue.ts) · [FiberMap](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/FiberMap.ts) · [PartitionedSemaphore](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/PartitionedSemaphore.ts).

A `SynchronizedRef` serializes competing effectful state modifications. A `SubscriptionRef` also exposes state as a stream of observations. A `TxRef` participates in a transaction across cells, and `Effect.txRetry` can suspend until a value read by the transaction changes. Transaction retries rerun decisions and can duplicate an external write performed before commit. Keep the transaction over local transactional state or put an external effect behind durable commit and idempotency. `RequestResolver` batches independent calls, which changes failure attribution. A shared transport failure affects the batch, while each key can still resolve to its own typed domain result. `ExecutionPlan` chooses across ordered policies or resources after outcomes, with stability defined by its module. [TxRef](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/TxRef.ts) · [RequestResolver](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/RequestResolver.ts) · [ExecutionPlan](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/ExecutionPlan.ts).

## Runtime layout, copy policy, and native ownership

A discriminated row object keeps semantic variants beside their fields. A structure of arrays gives a scan access to only its required columns, with one row index establishing correspondence. A dictionary-encoded string column can use integer dictionary IDs during comparison. Variable-width values can use a contiguous byte store and monotonic offsets. A validity bitmap allows missingness to differ from every representable data value, including the numeric zero and `NaN`. Group fields accessed together when a scan touches most columns. Sparse per-variant data can instead use dense case-local arrays plus an index. A brand on a row ID distinguishes domains in signatures, while the runtime layout still owns index bounds and which revision an index refers to.

```ts
type Frame = {
  readonly bytes: Uint8Array
  readonly view: DataView
}

const borrowFrame = (bytes: Uint8Array): Frame => ({
  bytes,
  view: new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength),
})

const readSample = ({ view }: Frame, offset: number) => ({
  timeNanos: view.getBigInt64(offset, true),
  flags: view.getUint16(offset + BigInt64Array.BYTES_PER_ELEMENT, true),
})
```

The `DataView` respects the selected byte range and supplies explicit little-endian interpretation. A typed view alone uses platform byte order for multibyte values. JS `bigint` supports exact integer arithmetic, while `BigInt64Array` has signed 64-bit storage and folds out-of-range values to its width. `Float16Array` saves space with rounding on writes and returns `number` on reads. `number` can exactly represent some larger integers, but only the safe-integer interval guarantees adjacency and reliable integer arithmetic. Hold wire offsets, element indices, and domain quantities in different API positions. A typed array's stride and a framing format's record size can diverge. [ECMAScript structured data and typed arrays](https://tc39.es/ecma262/#sec-structured-data) · [Node Buffer view semantics](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/buffer.md).

Modern typed-array declarations carry the backing buffer family as a generic parameter. They can distinguish `ArrayBuffer` from `SharedArrayBuffer` at host boundaries. Detachment, view range, ownership, and lifetime remain runtime state. On a resizable buffer, length-tracking views follow accessible storage. A fixed-length view that falls outside the current bounds loses access until it fits again. `ArrayBuffer.transferToFixedLength` makes a nonresizable buffer and detaches the source. Transfer does not promise that V8 can avoid every physical copy. `Buffer.subarray` and `Buffer.from(arrayBuffer, offset, length)` share backing bytes. The overload taking a typed array copies its elements into byte values. A view of a small retained record can keep an entire allocation alive. Copying at the retention boundary or sending a dedicated transferable buffer gives a predictable ownership contract. [Generic typed arrays](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-7.html#support-for---target-es2024-and---lib-es2024) · [ArrayBuffer transfer semantics](https://tc39.es/ecma262/#sec-arraybuffer.prototype.transfertofixedlength) · [Buffer constructors](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/buffer.md).

Persistent collections share structure between revisions. A retained root keeps the reachable shared nodes alive. An optic separates traversal or focus from edit intent. A total lens has a focus in every source value. A prism selects a constructor of a sum, and a failed match leaves a residual source. Updating an optional field may mean editing only where present or inserting on absence. Put insertion into its own operation when the original focus is partial. An indexed reader, persistent map, and mutable column store can all interpret a domain operation while offering different guarantees about snapshots and aliasing. [Effect optics](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Optic.ts).

Node worker messages apply structured cloning or transfer under the host's rules. A transferred dedicated `ArrayBuffer` detaches the sender's other views of the same backing store. Pooled Buffers can share an allocation with unrelated slices. `markAsUntransferable` distinguishes allocations explicitly barred from transfer. Structured cloning preserves compatible structured values and has different behavior for prototypes, functions, Buffers, and native handles. `SharedArrayBuffer` permits simultaneous access. Define a publication protocol with Atomics instead of relying on object-level readonly syntax. `Atomics.waitAsync` can represent an asynchronously awaited state change. `Atomics.pause` is a spin-loop hint with no synchronization or yielding guarantee. [Worker transfer and structured clone](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/worker_threads.md) · [ECMAScript memory model](https://tc39.es/ecma262/#sec-memory-model) · [Atomics](https://tc39.es/ecma262/#sec-atomics-object).

## Class evaluation and runtime metaprogramming

TC39-style decorators are a Stage 3 proposal with a TypeScript emitter. A decorator receives an element value and a context. The permitted replacement shape and initializer timing depend on the element kind. `ClassFieldDecoratorContext` accompanies a field decorator that can return an initializer transformation. `ClassAccessorDecoratorContext` accompanies an auto-accessor decorator supporting replacement of `get`, `set`, and `init`. Its hidden backing slot is distinct from accessors visible on the prototype. A method decorator can replace a callable. `context.addInitializer` registers class or instance initialization at the phase defined for that kind of member. Decorator expressions evaluate in source order and decorators apply to the same element in reverse. `context.access` provides element access functions, including for supported private elements. `context.metadata` depends on the separate metadata mechanism and `Symbol.metadata` availability. Legacy `experimentalDecorators` uses a different calling convention, supports parameter decorators, and can emit legacy `emitDecoratorMetadata`. That metadata is limited runtime design information. Generic and structural TypeScript types remain erased. [TypeScript decorator emit and typing](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#decorators) · [TC39 decorator mechanics](https://github.com/tc39/proposal-decorators) · [Decorator metadata](https://github.com/tc39/proposal-decorator-metadata).

```ts
const observeCall =
  (record: (method: string | symbol, elapsed: number) => void) =>
  <This, Args extends unknown[], Out>(
    original: (this: This, ...args: Args) => Out,
    context: ClassMethodDecoratorContext<This, (this: This, ...args: Args) => Out>,
  ) =>
    function (this: This, ...args: Args): Out {
      const start = performance.now()
      try {
        return original.apply(this, args)
      } finally {
        record(context.name, performance.now() - start)
      }
    }
```

Applied as `@observeCall(record)`, the replacement preserves the receiver and parameter tuple for a monomorphic method. A promise result measures only synchronous initiation. Awaiting the promise in the replacement changes the returned value and can change promise identity, subclass behavior, and timing. A recorder that throws in the `finally` block can replace either the original failure or return. A method with generic input/output relations or arbitrary overloads requires a stronger callback contract than the single captured `Args` and `Out` above. An explicit caller-supplied algebra or specialized wrapper is often preferable when instrumentation crosses those relationships.

A proxy does not acquire a target's private brand. `Reflect.get(target, property, receiver)` correctly forwards the receiver for inherited accessor behavior, which can still reject the proxy when it accesses a private slot. Binding every method to the original receiver creates another tradeoff since it changes identity and method extraction behavior. Reflection traps must honor configurability and extensibility invariants. `Symbol.hasInstance` can customize a constructor's `instanceof` relation independently of private branding. Static initialization blocks can initialize private class state. A WeakMap side table tracks metadata by object identity and gives different entries to a proxy and target unless the adapter explicitly joins them. [ECMAScript proxy invariants](https://tc39.es/ecma262/#sec-proxy-object-internal-methods-and-internal-slots) · [Private brand checks](https://tc39.es/ecma262/#sec-privateelementfind).

## Native compiler, semantic snapshots, and declaration staging

On 19 December 2026, npm reported TypeScript **7.1.2** as `latest` and **7.2.0-dev.20261217.1** as `next`. TypeScript 7 uses the Go implementation of `tsc` and an LSP-based editor service. The npm package is `typescript`, following the former `@typescript/native-preview` distribution. The TypeScript 7.1 public API differs from the classic JavaScript compiler API available through `@typescript/typescript6`. Existing integrations that used `createProgram`, a classic transform, or tsserver plug-in internals need to select an actual equivalent at the new boundary. [npm distribution tags](https://registry.npmjs.org/-/package/typescript/dist-tags) · [TypeScript 7.0 release](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/) · [TypeScript 7.1 API](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#typescript-71-api).

The named 7.2 nightly includes changes to nullish-coalescing control flow, generic signature comparison, and the compiler client's symbol-flag inspection. The generic-signature change preserves target type parameters during relation checking. The signature inference change can skip return-type inference after parameters already establish all the type arguments. The control-flow change keeps a false path for a falsy, non-nullish left side of `??`. A zero on that side never triggers the fallback. [Nightly source revision](https://github.com/microsoft/TypeScript/commit/b7dbe4cb744bcc727f304952257b598c750c3970) · [Nullish-coalescing flow](https://github.com/microsoft/TypeScript/pull/65409) · [Signature comparison](https://github.com/microsoft/TypeScript/pull/65777) · [Signature inference](https://github.com/microsoft/TypeScript/pull/65776) · [Native symbol inspection](https://github.com/microsoft/TypeScript/pull/65930).

Order-independent checking and dynamic `--checkers` are 7.2 roadmap work. In the draft determinism implementation, a relation result can record the computation cost behind a cache hit so the sequence of earlier queries does not decide whether a comparison exceeds its budget. Type resolution cycles consequently need an explicit policy for when to retain provisional facts. With order-independent results, a work-stealing scheduler can let an idle checker claim another's work without changing diagnostics merely by changing which query ran first. Fixed checker counts and project scheduling are existing controls. The draft work-stealing implementation has a separate status from the published nightly. [7.2 iteration plan](https://github.com/microsoft/TypeScript/issues/65969) · [Deterministic checker draft](https://github.com/microsoft/TypeScript/pull/65293) · [Dynamic checker experiment](https://github.com/microsoft/TypeScript/pull/65367).

### Checker and emitter boundaries

| Option | Boundary affected |
| --- | --- |
| `isolatedModules` | Rejects source requiring cross-file knowledge for an isolated transform |
| `isolatedDeclarations` | Requires sufficient public annotations for independent declaration emit |
| `noCheck` | Skips full semantic checking. Declaration emit can still compute types where annotations are insufficient |
| `emitDeclarationOnly` | Publishes the declaration projection while another component produces JavaScript |
| `composite`, `references`, `tsc -b` | Define and build a graph of projects with distinct declaration and incremental state boundaries |
| `--checkers` | Sets checker concurrency inside one project |
| `--builders` | Sets project-level build concurrency and can multiply the number of active checkers |
| `--singleThreaded` | Serializes broader compiler execution, including parse and emit work |
| `--showConfig`, `--explainFiles`, `--traceResolution` | Expose effective options, inclusion provenance, and resolver decisions respectively |

An annotation that makes the exported type independently emit-able lets dependents begin from declarations while the current project's semantic work proceeds separately. That trades some inference at a public boundary for a smaller dependency on the implementation. The package still needs a semantic check of each declaration against its implementation. Concurrent builds multiply CPU and memory demand across projects and checker workers. The reference graph's critical path limits what concurrency buys. TypeScript 7.1 schedules builds by dependency depth and uses more compact checker metadata and additional instantiation caches. Increasing workers can still duplicate checking state and increase peak memory. [Isolated declarations](https://www.typescriptlang.org/tsconfig/#isolatedDeclarations) · [Project references](https://www.typescriptlang.org/docs/handbook/project-references.html) · [Native checker and builder concurrency](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/#project-reference-builder-parallelization) · [7.1 optimizations](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#optimizations).

### Virtual compilation and mapped provenance

`typescript/sync` and `typescript/async` are native compiler clients. Choose the async client when requests need to coexist with unrelated work on an event loop. Batching can matter more than async call syntax when crossing the process boundary repeatedly. `typescript/ast`, `typescript/ast/is`, and `typescript/ast/factory` expose syntax types, node refinements, and immutable construction and update operations. Resolving aliases or overloads still needs semantic handles. `typescript/fs` supplies full and layered file systems. `typescript/wasm` with `@typescript/typescript-wasip1-wasm` runs the compiler through an experimental WASI preview 1 transport. The compiler build target and the emitted program's JavaScript target are independent. [Native API entry points](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#typescript-71-api) · [WASI transport](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#experimental-webassembly-wasip1-support).

```ts
import { resolve } from "node:path"
import { ScriptTarget } from "typescript/ast"
import { createFileSystemWithLib } from "typescript/fs"
import { API } from "typescript/sync"

export const declarationProjection = (entry: string, source: string) => {
  const file = resolve(entry)
  using api = new API()
  using snapshot = api.createSnapshot({
    fileSystem: createFileSystemWithLib([[file, source]]),
    createPrograms: [{
      rootFiles: [file],
      compilerOptions: {
        strict: true,
        target: ScriptTarget.ES2026,
        declaration: true,
        emitDeclarationOnly: true,
        isolatedDeclarations: true,
        noEmitOnError: true,
      },
    }],
  })
  using program = snapshot.operation.createdPrograms[0]
  return program.emitToString()
}
```

This form makes one virtual program with explicit roots and options and returns its declaration emit result. Invoking `tsc -p` would also discover project configuration and references. `createFileSystemWithLib` supplies the isolated inputs and standard declarations. A layered file system can supply additional dependencies. `Snapshot.update` forks a new revision, and `ensurePrograms` requests resolution of selected program IDs in that revision. `createFileSystemFromSnapshot` can carry file state forward. The earlier snapshot stays queryable. Types, symbols, and nodes from different snapshots belong to different semantic worlds even when a program ID persists. A cross-revision UI can compare canonical file and exported symbol names under an explicit rename policy. Dispose dependent program handles before their snapshot and API. [Native snapshots and file systems](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#snapshots) · [Native API documentation](https://github.com/microsoft/TypeScript/pull/65981).

A content mapper registered under `contentMappers` gives embedded TypeScript a virtual program and regions mapping back to its authored file. A DSL declaration containing `mass >= limit` can produce a generic algebra call whose synthetic imports and punctuation have no authored span. Each source token needs its own mapping and capabilities for completion, diagnostics, rename, or edits. Automatic edits must be expressible in the original document's grammar and ranges. Generated wrappers have different positions across revisions, and line/column adjustments alone cannot recover arbitrary lowering. Preserve mapping records alongside the virtual file in the same snapshot. TypeScript's CLI executes configured content mappers with `--runExternalCode`. If a mapper changes output extensions, computed dynamic imports can need host-specific handling. TypeScript 7.1's `disableDynamicImportExtensionRewriting` suppresses the helper for computed paths while keeping static supported relative rewrites. [Content mapper implementation](https://www.typescriptlang.org/docs/handbook/content-mappers/implementation.html) · [Dynamic import extension rewriting](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#--disabledynamicimportextensionrewriting).

## Package resolution, erasure, and module phases

Resolution selects a file and a format. Linking creates bindings and connects dependencies. Evaluation runs the linked modules. ESM's live bindings can expose a cycle before a binding's initializer runs. A top-level `await` can make the entire dependency graph asynchronous. Node's `require(esm)` requires a synchronous graph. The `module-sync` exports condition selects an ESM target for both import and require, as long as its dependency graph remains synchronous under require. Independently implemented ESM and CJS targets can load distinct singleton state and constructor identities. Condition object key order affects selection. A `types` branch describes the implementation selected by its parent condition. Preserve the module kind of the declaration, since `.d.mts` and `.d.cts` establish different interop interpretations. [TypeScript module resolution reference](https://www.typescriptlang.org/docs/handbook/modules/reference.html#packagejson-exports) · [Node package conditions](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/packages.md#conditional-exports).

| Decision | TypeScript and Node consequences |
| --- | --- |
| `module: "nodenext"` | Models Node's evolving module interpretation and resolver, with per-file ESM or CJS |
| `module: "preserve"` and `moduleResolution: "bundler"` | Retain supported input forms and model bundler resolution, including supported extensionless relative paths |
| Package `exports` and `imports` | Establish public subpaths and internal `#` specifiers at the package boundary |
| `customConditions` and Node `--conditions` | Configure the checker and runtime condition sets separately |
| `paths` | Changes checker lookup. The emitted or directly executed specifier requires separate host support |
| `verbatimModuleSyntax` | Retains value import syntax and uses explicit type-only markers for erasure |
| `rewriteRelativeImportExtensions` | Rewrites supported relative TypeScript specifiers to JavaScript extensions on emit |
| `erasableSyntaxOnly` | Diagnoses TypeScript syntax that requires a value transformation, independently of host support for ECMAScript syntax |
| Type-only `with { "resolution-mode": "require" }` | Chooses the CommonJS resolution branch for a type request in another module format |
| Node `--experimental-package-map=<path>` | Configures alpha runtime resolution of bare specifiers independently of the physical dependency tree |

In a dual publication, use type-only resolution mode if the shape being referred to belongs to a specific condition. The syntax `import type { Codec } from "example" with { "resolution-mode": "require" }` requests types from the require branch even in an ESM source. A value import attribute instead informs the loader about the module request. TypeScript 7.1 supports ambient declarations of the form `declare module "*" with { type: "text" }`, with `export default` typed as `string` inside its body. The declaration describes the loader's meaning and can mask absent files. Node's text module support became enabled by default in alpha.0.3.0 and remains release candidate in the pinned docs. Package maps and loaders give separate ways to choose or transform files. The runtime starts its resolver without consulting `tsconfig.json`. [TypeScript import attributes](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#support-for-import-attributes-in-ambient-modules) · [Node package maps](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/packages.md#package-maps) · [Node text modules](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md#text-modules).

| Syntax | Work observable at import |
| --- | --- |
| `import * as namespace from "./graph.js"` | Statically resolves, links, and evaluates the dependency graph before the importer can use it |
| `await import(specifier)` | Starts a dynamically selected import and fulfills after evaluation |
| `import defer * as namespace from "./graph.js"` | Statically loads and links while deferring synchronous evaluation where the proposal permits |
| `import source kernel from "./kernel.wasm"` | Requests the compiled module source object, with instantiation under caller control |
| `await import.source(specifier)` | Dynamically requests the source phase |
TypeScript supports `import defer` syntax with suitable module settings. It leaves the feature for the host, and Node 27 Alpha exposes it through `--js-defer-import-eval`. The proposal accounts for async dependencies separately. Deferring evaluation does not defer reading or linking all files, and use of the namespace can trigger evaluation. Source-phase imports are a different proposal. TypeScript 7.1 provides the syntax and `AbstractModuleSource` under the appropriate library declarations. The pinned Node build supports the Wasm integration. Ordinary Wasm imports yield a linked instance. Source imports yield a `WebAssembly.Module` that can be instantiated repeatedly with different imports. JavaScript source modules are a separate support question. [TypeScript defer imports](https://devblogs.microsoft.com/typescript/announcing-typescript-5-9/#support-for-import-defer) · [TC39 deferred imports](https://github.com/tc39/proposal-defer-import-eval) · [TypeScript source-phase imports](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#source-phase-imports) · [Node Wasm source imports](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md#wasm-source-phase-imports).

A Wasm numeric kernel can be specialized with different imported memory and host functions without recompiling its bytes at each call. Design the ABI around explicit byte and element units, bounds, and ownership. Instances have separate state except where imports deliberately share it. Refresh cached views after memory growth according to the actual buffer and view contracts. A source-level export type describes the interface callers expect, while instance construction determines whether the supplied imports and binary satisfy the ABI. [WebAssembly JS interface](https://webassembly.github.io/spec/js-api/) · [Node WebAssembly integration](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md#wasm-modules).

Node's native TypeScript loader strips erasable syntax and preserves source positions. It does not run TypeScript's checker or consult compiler path mappings. `.mts` and `.cts` fix the module format, while `.ts` follows runtime package and loader rules. Enums, parameter properties, runtime namespaces, TSX, and unsupported ECMAScript proposals need a separate transform. Node 26 removed `--experimental-transform-types`. `module.stripTypeScriptTypes` is stable in the December alpha and accepts strip mode. By default Node rejects stripping under `node_modules`. `--experimental-strip-private-modules` relaxes this restriction for packages with `"private": true`. For transformations, `module.registerHooks` exposes synchronous resolve and load hooks with a deregistration handle and has release-candidate status in the pinned docs. The older asynchronous `module.register` is deprecated there. `module.enableCompileCache()` can cache compiled code across launches. `--enable-source-maps` affects stack reporting. Neither alters specifier resolution. `findPackageJSON` locates package metadata. Loader hooks and per-file syntax can still change module interpretation. [Node type stripping](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/typescript.md) · [Node module hooks](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/module.md).

## Node 27 alpha and ECMAScript contracts

Node **27.0.0-alpha.0.4.0** was published on 17 December 2026. The official macOS arm64 build reports V8 15.6.75.60-node.15, libuv 1.52.1, SQLite 3.55.0, module ABI 153, and Node-API 10. The platform and point release matter for addon ABI and compile-cache compatibility. TypeScript's `target` controls emit, and `lib` controls the available declaration sets. A global can exist in `lib.esnext` before V8 exposes it. A runtime can also expose a host feature the configured declarations omit. TC39 stage, publication, TypeScript support, and executable support each answer a different question. [Pinned Node release and binary](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.4.0) · [V8 15.6 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156) · [TypeScript 7.1 library additions](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#new-library-methods).

### Pull, aggregation, and time semantics

`Iterator.zip` and `zipKeyed` advance sources together by position. `shortest` ends at the first exhausted source, `strict` demands equal lengths, and `longest` pads exhausted sources. These policies determine iterator closure and can consume an extra item from another source when discovering a length mismatch. Positional zip with `strict` can detect a corrupt dense batch whose columns disagree about row count. It cannot align independent series by timestamp. A time merge requires an ordering relation and, for out-of-order producers, a watermark or bound. `Iterator.concat` delays obtaining successive iterators until needed. `includes` can close after a match. `join` consumes its input. The November V8 additions are available in the December alpha. Stage 4 iterator `chunks` and `windows` and the `AsyncIterator` helper global are absent in the pinned stock macOS arm64 binary. Async iteration and async generators exist independently of that helper proposal. [Joint iteration](https://github.com/tc39/proposal-joint-iteration) · [Iterator chunking](https://github.com/tc39/proposal-iterator-chunking) · [Async iterator helpers](https://github.com/tc39/proposal-async-iterator-helpers) · [V8 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156).

`Promise.allKeyed` and `allSettledKeyed` have TypeScript 7.1 declarations under `esnext` for the Stage 3 proposal. They are absent in the same alpha binary. Their record-shaped results preserve key relationships but do not add lazy start, bounded concurrency, or linked cancellation to promises. `Promise.try` calls its callback synchronously and adopts its result or thrown exception. `Promise.withResolvers` couples a promise with its completion functions for an explicit coordination boundary. A timeout raced against an already running promise affects what the waiter observes. The producer needs its own abort operation. [Keyed promise proposal](https://github.com/tc39/proposal-await-dictionary) · [ECMAScript promises](https://tc39.es/ecma262/#sec-promise-objects).

`Temporal.Instant` represents a point on the timeline. A `ZonedDateTime` establishes named-zone calendar semantics, so adding a local calendar day and adding exactly 24 hours can reach different instants. Identify whether a recurrence preserves wall time or elapsed time before storing its rule. `Math.sumPrecise` improves binary floating-point summation over an iterable. It preserves the IEEE domain, which cannot guarantee exact decimal accounting. `JSON.parse` reviver source context can recover a primitive's original numeric text before reconstructing a `bigint`. The already-parsed number may have rounded it. `JSON.rawJSON` can serialize a chosen numeric lexeme, while interoperability still depends on recipients retaining that precision. [Temporal specification](https://tc39.es/proposal-temporal/) · [Precise summation](https://tc39.es/ecma262/#sec-math.sumprecise) · [JSON parse with source](https://tc39.es/proposal-json-parse-with-source/).

`Uint8Array.setFromBase64` reports how many encoded characters it consumed and how many decoded bytes it wrote. That distinction lets an incremental decoder retain a partial quartet without advancing the output cursor prematurely. Final strictness and alphabet choice depend on the framing format. `Map.prototype.getOrInsertComputed` and its WeakMap analogue run the computation for absence. A key storing `undefined` remains present. A cache whose asynchronous value is a promise needs an explicit policy for retaining failures and invalidating stale in-progress entries. `Error.isError` recognizes the built-in error brand across realms. `RegExp.escape` supplies literal text for interpolation into a regex, including cases where neighboring escape syntax would otherwise absorb the first character. [Uint8Array base64 and hex](https://tc39.es/proposal-arraybuffer-base64/spec/) · [Map upsert](https://tc39.es/proposal-upsert/) · [Error branding](https://tc39.es/proposal-is-error/) · [RegExp.escape](https://tc39.es/ecma262/#sec-regexp.escape).

### Experimental V8 and loader behavior

| Node 27 Alpha capability | Status and effect |
| --- | --- |
| `--js-immutable-arraybuffer` | Experimental. `transferToImmutable` changes backing store semantics so another view cannot restore writes |
| `--js-regexp-buffer-boundaries` | Experimental. `\A` and `\z` assert full input boundaries in supported Unicode modes even with multiline enabled |
| `--wasm-<name>` | V8 15.6 flag family replaces the earlier `--experimental-wasm-<name>` spellings |
| `Intl.Locale.prototype.variants` | Enabled in V8 15.6. Locale identifier variants differ from maximized script and region |
| `v8.cachedDataVersionTag()` | Node's patched V8 builds can differ in cached compilation compatibility |
| `--max-old-space-size` | Overrides the revised heap sizing policy. ArrayBuffer and Buffer memory also contribute to pressure in this release |

The engine update changes V8 serialization and can alter microtask counts used by `await`. Persist application format and identity independently of `v8.serialize`. Define temporal guarantees using actual program dependencies rather than incidental microtask turns. PowerSort changes the sorting implementation for large arrays while the stable sort and comparator contracts remain. ECMAScript pipeline syntax is Stage 2. Pattern matching and type annotations are Stage 1. Their independent syntax and execution contracts cannot be inferred from TypeScript's current erasure, Effect's expression combinators, or native iterator methods. The pinned stock binary also lacks `Symbol.metadata`, `Math.clamp`, and `ShadowRealm`. A TypeScript declaration or transform for one capability supplies neither its engine semantics nor its global objects. [Node V8 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156) · [Immutable ArrayBuffer](https://github.com/tc39/proposal-immutable-arraybuffer) · [RegExp buffer boundaries](https://github.com/tc39/proposal-regexp-buffer-boundaries) · [Pipeline operator](https://github.com/tc39/proposal-pipeline-operator) · [Pattern matching](https://github.com/tc39/proposal-pattern-matching) · [Type annotations](https://github.com/tc39/proposal-type-annotations).

## Node isolates, native interfaces, and distribution

Each `worker_threads.Worker` owns a V8 isolate and event loop. A libuv thread pool handles selected native work. An Effect fiber schedules cooperative computation inside a runtime. A microtask is a JavaScript execution queue entry. A CPU loop running inside a fiber can still occupy its isolate. A worker can run independently and needs an explicit message protocol for requests and their results. For a pool, `AsyncResource` preserves correlation with the initiating async operation, and `AsyncLocalStorage.snapshot` preserves current async context for a later callback. A worker's transfer list and async context are independent of that logical request protocol. [Node worker pool context](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/worker_threads.md) · [Async context](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/async_context.md).

A worker-owned SQLite connection is a serialization domain with prepared statement lifetime, transaction ownership, and bounded queued requests. The pinned Node release lists `node:sqlite` stable and names the synchronous handles `Database` and `Statement`. `Statement.iterate` can fetch incrementally while retaining statement and connection state. `Statement.setReadBigInts` preserves 64-bit integer columns. A changeset from `Database.createSession` can be applied through `Database.applyChangeset` with explicit conflict policy. `sqlite.backup` has a separate asynchronous contract. If a synchronous statement is already executing in the worker, another message cannot immediately cancel it. A timed-out caller therefore cannot infer that a transaction rolled back. An operation ID can support a durable observation or safe repetition after an ambiguous commit. [Pinned SQLite API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/sqlite.md).

Experimental `node:ffi` describes the C ABI at a symbol boundary, including widths, return types, and pointers. Build and platform support depend on libffi. A symbol obtained through `dlopen`, `dlsym`, or `DynamicLibrary` remains associated with the library's lifetime. Call `ffi.dlclose(handle)` only after all pointer and callback use ends. `ffi.toBuffer(pointer, length)` copies by default. Passing `false` borrows mutable foreign memory and gives the returned view no ability to keep the allocation alive. `ffi.exportArrayBufferView` copies into caller-owned writable storage. Callback pointers must be invoked on their registration thread, must return synchronously, and cannot release themselves while running. Model callback registration and release separately from symbol lookup. Node-API addon stability follows the Node-API version, while a V8 C++ addon follows Node's module ABI and a foreign shared library follows its own platform C ABI. All three have independent release and resource contracts. [Node 27 FFI API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/ffi.md) · [Node-API ABI and external memory](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/n-api.md) · [Node release policy](https://github.com/nodejs/node/blob/main/doc/contributing/releases.md).

Experimental `node:vfs` lets the same loader or file consumer select `MemoryProvider`, `RealFSProvider`, `ZipProvider` or a `ComposableProvider` over several backends. `--vfs-load` chooses a startup source. A single executable built with `--build-sea` has its own entry point and can enable a distinct VFS with `useVfs` and optional `vfsArchive`. The VFS is available to its workers under documented loader rules. Build-time V8 code cache can cover mounted assets when enabled, but generation across platforms requires disabling platform-bound code cache and startup snapshots. `node:sea` includes different asset access APIs for copied and raw backing storage. Packaging assets in an executable does not give every loader a normal filesystem path. Experimental `node:zlib` ZIP assembly and entry APIs address archive construction and reading, with resource ownership distinct from mount lifetime. [Node VFS](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/vfs.md) · [Single executable assets and VFS](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/single-executable-applications.md) · [Node ZIP API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/zlib.md).

`Readable.toWeb` and `Readable.fromWeb` bridge independent buffering and cancellation protocols. `Readable.toWeb` can take a queuing strategy, which determines whether high-water marks correspond to chunks or bytes. `stream.pipeline` connects stream teardown and backpressure. A shared stream can still retain upstream allocations outside the adapter. Compare `perf_hooks.monitorEventLoopDelay()` with `performance.eventLoopUtilization()` for each worker. `process.memoryUsage()` separates heap, external and ArrayBuffer memory. The last category is included in external memory, so the two are unsafe to sum. High memory in queued slices can coexist with low JavaScript heap use. `--cpu-prof` and `--heap-prof` profile runtime work and allocation. `--process-timeout` is a process deadline with diagnostic output in the alpha line. `--process-timeout-worker-stacks` extends observation to workers. `node inspect --probe` samples selected source expressions without interactive stepping. The early-development `node:bench` API is exposed by `--experimental-bench`. [Streams and adapters](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/stream.md) · [Performance hooks](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/perf_hooks.md) · [Process and profiler flags](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/cli.md) · [Inspector command](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/debugger.md) · [Bench API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/bench.md).

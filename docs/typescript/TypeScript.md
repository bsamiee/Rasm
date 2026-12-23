# [TYPESCRIPT]

## [01]-[CORRELATED_PROTOCOLS]

A reservation protocol needs one declaration per operation. A request codec owns the transition from a wire value to a domain command. A reply codec owns the reverse transition. Register the handler while those types are still specific. Each row then exposes a narrow domain operation and a uniform ingress accepting `unknown`.

A layout with a named decoder, encoder, transport adapter and publisher for each of `n` operations needs `4n` bindings plus a router. The representation below holds at five module bindings as `n` grows. A third operation contributes its two codecs and its behavior in one row. Its tag, registration, replay case and client signature follow from that row.

Here `binByAlias` resolves a wire alias via `BinDirectory`. The receiver-independent `store.reserve` requires `Inventory` and can fail with `Frozen` or `RevisionConflict`. The freeze operation requires a reason and returns `{ frozen: true }`.

```ts
import { Effect, Record, Schema, flow } from "effect"

const operation = <Input extends Schema.Constraint, Output extends Schema.Constraint, E, R>(
  request: Input,
  reply: Output,
  run: (request: NoInfer<Input["Type"]>) => Effect.Effect<NoInfer<Output["Type"]>, E, R>,
) => ({
  request,
  reply,
  run,
  receive: flow(
    Schema.decodeUnknownEffect(request),
    Effect.flatMap(run),
    Effect.flatMap(Schema.encodeEffect(reply)),
  ),
})

const inventory = {
  reserve: operation(
    Schema.Struct({
      bin: binByAlias,
      count: Schema.BigIntFromString.check(Schema.isGreaterThanBigInt(0n)),
    }),
    Schema.Struct({ remaining: Schema.BigIntFromString }),
    store.reserve,
  ),
  freeze: operation(
    Schema.Struct({ bin: Schema.NonEmptyString, reason: Schema.NonEmptyString }),
    Schema.Struct({ frozen: Schema.Literal(true) }),
    store.freeze,
  ),
}

const decodeEnvelope = Schema.decodeUnknownEffect(
  Schema.Tuple([Schema.Literals(Record.keys(inventory)), Schema.Unknown]),
)

const receive = Effect.fnUntraced(function* (wire: unknown) {
  const [key, body] = yield* decodeEnvelope(wire)
  return yield* inventory[key].receive(body)
})

type Invocation<View extends "Type" | "Encoded"> = {
  [K in keyof typeof inventory]: readonly [
    operation: K, request: (typeof inventory)[K]["request"][View],
  ]
}[keyof typeof inventory]
const publish = (...command: Invocation<"Encoded">) => JSON.stringify(command)

publish("reserve", { bin: "front", count: "3" })
inventory.reserve.run({ bin: "B4", count: 3n })
```

A successful reservation can return `{ remaining: 8n }` inside the process and `{ remaining: "8" }` on the wire. For the selected reserve entry, ingress returns `Effect<{ readonly remaining: string }, Schema.SchemaError | Frozen | RevisionConflict, BinDirectory | Inventory>`. The environment is `Input["DecodingServices"] | R | Output["EncodingServices"]`. It excludes the inverse directions, which ingress never executes. The outer `receive` has the union of both successful reply shapes, errors and requirements because its raw input supplies no static operation key. The shared envelope decoder is a case for let insertion. Constructing it inside `receive` would rebuild the same schema on each call. The transport adapters are a case for let elimination. Neither intermediate effect has a second consumer or an independent lifetime. [Effect 4.2.1 codec operations](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [Indexed access on mapped types](https://github.com/microsoft/TypeScript/pull/47109)

Store `Invocation<"Encoded">` in a replay log and feed each stored tuple back through ingress. `Invocation<"Type">` describes the corresponding domain tuples for an already-decoded audit stream. This distributive object type binds one key at a time, then indexed access joins the results. A tuple with independent union-typed slots would allow a freeze key with a reserve body. A public curried `invoke(key)(request)` has the same hole when inference first widens the key. In `publish(...command)` each rest-tuple member still carries its literal tag. A body that passes structural checking can still violate the positive-count refinement. Only decoding establishes it. The individual `run` on each entry keeps its actual argument contract, and ingress captures a single runtime key before it erases the body type. Receiver-dependent methods need a closure to preserve `this` at the registration site.

The representation requires a reason for freezing. It cannot encode whether a bin is currently frozen. That fact belongs to stored state at the commit revision. An interpreter can evaluate a pure decision against a revision and atomically compare that revision when writing. Re-evaluation after conflict can change the decision. Replaying a stored event and retrying an externally visible command require different contracts. Module augmentation can extend a static key family across packages, while a runtime registration owns the handler and its lifetime. [Declaration merging](https://www.typescriptlang.org/docs/handbook/declaration-merging.html#module-augmentation)

## [02]-[INFERENCE_DIRECTION]

A formatter for replies needs the type of each field and a caller-selected column order. A reverse mapped parameter derives the row from the codecs and contextually types the formatter at the same key. The order selects which wire keys must exist and which decoders run. The client needs no parallel row type.

```ts
const format = <Row, Key extends keyof Row>(
  fields: { [K in keyof Row]: {
    codec: Schema.ConstraintDecoder<Row[K]>
    print: (value: NoInfer<Row[K]>) => string
  } },
  order: readonly Key[],
) => {
  const steps = order.map(key =>
    [key, flow(Schema.decodeUnknownSync(fields[key].codec), fields[key].print)] as const)
  return (wire: { readonly [K in Key]: unknown }) =>
    steps.map(([key, render]) => render(wire[key]))
}

inventory.reserve.receive({ bin: "front", count: "3" }).pipe(
  Effect.map(format({
    remaining: { codec: inventory.reserve.reply.fields.remaining, print: value => value.toString(10) },
    recorded: { codec: Schema.DateFromString, print: value => value.toISOString() },
  }, ["remaining"])),
)
```

The binder constructs one decoder per selected position when it receives the order. The resulting closure can render an entire stream without rebuilding any decoder. The reply carries a decimal string. `remaining.print` receives a `bigint`, while `recorded.print` receives a `Date`. Selecting only `remaining` excludes both a read and a decode of `recorded`. Synchronous decoding assumes trusted codec output here. A malformed reply thrown inside `Effect.map` becomes a defect. For untrusted wire data use `Schema.decodeUnknownEffect` under `Effect.forEach` to retain the typed error. `NoInfer` retains an assignability obligation without letting a secondary position supply candidates. Here `Key` only needs the union of selected keys because every renderer produces a string. For heterogeneous output, `const Keys extends readonly (keyof Row)[]` preserves the inline tuple and `{ [I in keyof Keys]: Row[Keys[I]] }` projects each slot. A previously widened argument supplies its existing type. `satisfies` checks against a contract while retaining the contextually inferred expression type. For example, `["remaining"] as const satisfies readonly (keyof typeof inventory.reserve.reply.Type)[]` preserves a reusable tuple and checks its column names. A mutable constraint can force a widened candidate instead. The prepared steps capture their order and functions even if the caller later mutates the input array. `as const` alone leaves the array mutable at runtime. A homomorphic target gives the compiler a property-by-property path for reverse mapping. Apply key remapping after inference when the external names differ from the row. [Reverse mapped inference](https://github.com/microsoft/TypeScript/wiki/Reference-Checker-Inference#reverse-mapped-types) · [Literal inference](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#const-type-parameters) · [NoInfer](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#noinfer)

In `7.2.0-dev.20261217.1` the checker looks through `NoInfer` when computing the awaited type of a promise or union and reinstates the inference barrier around the result. For `resolveOr<T>(primary: T, fallback: () => NoInfer<T>): T`, a primary of type `number | PromiseLike<number>` fixes the result before an `async () => 3` fallback is checked. The async context still needs the fulfilled type. Blocking a candidate must preserve that information. [Awaited computation](https://github.com/microsoft/TypeScript/pull/65836)

| [INDEX] | [FORM]                                          | [INFORMATION_PRESERVED]                                                                    |
| :-----: | :---------------------------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `fn<T>` as an expression                        | Instantiation selects compatible call or construct signatures without allocating a wrapper |
|  [02]   | `[context: C, ...args: A, signal: AbortSignal]` | Variadic tuple preserves a heterogeneous argument list through higher-order binding        |
|  [03]   | `fn(this: Receiver, ...args: A): R`             | The erased receiver parameter checks extraction and invocation                             |
|  [04]   | `abstract new (...args: A) => T`                | Abstract constructors can provide a shape for subclassing and reflection                   |
|  [05]   | `<T,>(value: T) => value`                       | Trailing comma distinguishes a generic arrow from JSX in TSX                               |

Generic defaults fill omitted type arguments after explicit ones. Currying can keep one explicit choice separate from inference over a later call. A generic rest adapter preserves the relationships already present in a tuple. `Parameters` and `ReturnType` see the last signature of an overloaded function, so an overload family loses information when transformed that way. A mapped relation keeps each member available to higher-order consumers. [Type parameter defaults](https://www.typescriptlang.org/docs/handbook/2/generics.html#generic-parameter-defaults) · [Instantiation expressions](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-7.html#instantiation-expressions) · [Variadic tuples](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-0.html#variadic-tuple-types)

A function-valued property that accepts every command can substitute for one accepting reservations under `strictFunctionTypes`. Method parameter comparison retains bivariance. An implementation declared with method syntax can therefore accept a narrower input than the caller is entitled to send. A read-only producer is covariant, and a capability that both accepts and produces the same type generally needs invariance. `in`, `out` and `in out` annotate variance for relevant same-declaration instantiation comparisons. Structural comparisons with other declarations still follow member shapes. [Strict function types](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-2-6.html#strict-function-types) · [Variance annotations](https://www.typescriptlang.org/docs/handbook/2/generics.html#variance-annotations)

## [03]-[EVIDENCE_AND_REFINEMENT]

An envelope carries evidence across a boundary only while its fields remain related. Destructuring a discriminated union into unassigned bindings can preserve that relationship. TypeScript also propagates some aliased conditions and captured-variable narrowings after a last assignment. A mutable aliased object can change across callbacks or suspension. A captured field value can preserve the exact revision being used, while a captured object reference retains access to the same object. The writer still compares against the stored revision at commit. [Aliased conditions](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-4.html#control-flow-analysis-of-aliased-conditions-and-discriminants) · [Destructured unions](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-6.html#control-flow-analysis-for-destructured-discriminated-unions) · [Preserved narrowings](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-4.html#preserved-narrowing-in-closures-following-last-assignments)

An inferred predicate partitions the input in both directions. `value !== undefined` distinguishes present numbers, including zero and `NaN`. `!!value` loses both and leaves the false branch with possible numbers. Inference also requires an eligible body, including one explicit return path and no parameter mutation. An explicit `x is T` or `asserts x is T` promises a narrower interpretation than the checker can establish on its own. An exhaustive eliminator binds an uncovered variant to `never` or requires every key in a mapped handler product. Excess-property diagnostics apply to particular fresh literals, while existing values can remain structurally assignable with extra fields. Decoder policy determines wire exactness. [Inferred type predicates](https://devblogs.microsoft.com/typescript/announcing-typescript-5-5/#inferred-type-predicates) · [TypeScript FAQ on type equality](https://github.com/microsoft/TypeScript/wiki/FAQ#the-operator-doesnt-give-the-result-i-expect)

| [INDEX] | [BOUNDARY]                                  | [EVIDENCE]                                                                                          |
| :-----: | :------------------------------------------ | :-------------------------------------------------------------------------------------------------- |
|  [01]   | `unknown` and `any`                         | `unknown` requires evidence at use, while `any` can propagate unchecked claims through inference    |
|  [02]   | `exactOptionalPropertyTypes`                | An optional key permits absence on writes. Explicit `undefined` needs a value type that includes it |
|  [03]   | `noUncheckedIndexedAccess`                  | An arbitrary array or index-signature access can yield `undefined`                                  |
|  [04]   | `strictBuiltinIteratorReturn`               | Built-in iterator completion retains a type instead of introducing `any` through `next().value`     |
|  [05]   | `readonly`                                  | Limits writes through an access path, including tuple mutation                                      |
|  [06]   | `unique symbol` brand and `#field in value` | Erased nominal evidence and a runtime check for the declaring private brand, respectively           |

A queue of decoded replies can retain differing domain types for later comparison with their originals. Each producer seals its value with a codec and an equivalence. The visitor chooses the result type and sees the value and both operations at a universally quantified type. With only encode, each row could close over the bytes operation. Round-trip comparison needs to connect the decoded value to the original under the same hidden type.

```ts
const pack = <A, Wire>(
  value: A,
  codec: Schema.Codec<NoInfer<A>, Wire>,
  equivalent: (left: NoInfer<A>, right: NoInfer<A>) => boolean,
) => <Out,>(visit: <T, I>(
  value: T, codec: Schema.Codec<T, I>, equivalent: (left: T, right: T) => boolean,
) => Out): Out => visit(value, codec, equivalent)

const unequalAfterEncoding = (items: Iterable<ReturnType<typeof pack>>) =>
  Iterator.from(items).filter(item => item((value, codec, equivalent) =>
    !equivalent(value, Schema.decodeSync(codec)(Schema.encodeSync(codec)(value))),
  ))
```

The codecs here are synchronous and can throw for invalid inputs. A fallible consumer can choose `Result` or `Effect` for its output, with codec environments represented in the visitor contract when those environments vary by item. Widening the encode side to accept `unknown` promises it accepts any value. Rank-two quantification preserves correspondence without that promise. A closure can still let a foreign handle escape. Disposal enforces a runtime lifetime independently of this type encoding. [Generic call signatures](https://www.typescriptlang.org/docs/handbook/2/generics.html#generic-types) · [Type compatibility](https://www.typescriptlang.org/docs/handbook/type-compatibility.html#a-note-on-soundness)

## [04]-[TYPE_PROJECTION]

Compute route arguments from one route descriptor, then preserve the association between a path and its captures at the call boundary. A capture occupies a whole segment beginning with `:`. A nonempty set of captures requires one argument object. A capture-free literal consumes no argument there, avoiding the permissive `{}` object type. The conditional types below compute tuple slots and disappear during emit.

```ts
type Segments<Path extends string, Seen extends string = never> =
  Path extends `${infer Head}/${infer Tail}` ? Segments<Tail, Seen | Head> : Seen | Path

type Captures<Path extends string> = {
  readonly [S in Segments<Path> as S extends `:${infer Name}` ? Exclude<Name, ""> : never]: string
}

type RouteCall<Path extends string> =
  string extends Path ? readonly [path: Path, captures: ReadonlyMap<string, string>, body: unknown] :
  Path extends string ? readonly [path: Path, ...(
    [keyof Captures<Path>] extends [never] ? [] : [captures: Captures<Path>]
  ), ...(
    Path extends `/bins/:bin/${infer Action extends keyof typeof inventory}`
      ? [body: Omit<(typeof inventory)[Action]["request"]["Encoded"], keyof Captures<Path>>]
      : []
  )] : never

declare function request(...args: RouteCall<`/bins/:bin/${keyof typeof inventory}` | "/health">): void

request("/bins/:bin/reserve", { bin: "front" }, { count: "3" })
request("/health")
```

`Path extends string` distributes over paths. The remapped keys of `Captures` discard static segments and empty names. `[keyof Captures<Path>] extends [never]` tests the complete capture set for one path. A distributive test with an empty input has zero results, so it cannot provide the capture-free argument list. The constrained `infer Action` retrieves a particular request codec, and `Omit` removes fields already supplied by captures. Substituting `freeze` changes `count` to `reason` without rewriting a signature. Parsing all paths before distributing would require aggregate names wherever captures differ. A union of bare parameter objects accepts some objects holding keys from both arms. The tuple identifies the route, while each object still follows structural assignability. A wire decoder owns surplus fields. Widened `string` leaves key lookup and body interpretation to the runtime adapter. Escaped slashes, duplicate names and optional captures need an explicit shared grammar. A generated declaration can publish richer grammar results without repeating the parser in downstream consumers. [Conditional types](https://www.typescriptlang.org/docs/handbook/2/conditional-types.html) · [Template literal types](https://www.typescriptlang.org/docs/handbook/2/template-literal-types.html)

A homomorphic mapped type over `keyof T` preserves tuple structure and optional or readonly modifiers unless explicitly changed. A remapping clause using `as` can remove a key by returning `never`. Multiple input keys remapped to one output key combine their value contributions, and remapping tuple keys loses ordinary tuple mapping. Constrained inference such as `infer Segment extends string` supplies a bound at the extraction site. Covariant inference candidates can combine as a union and contravariant candidates as an intersection. An intersection can become uninhabitable when constraints disagree. [Mapped types](https://www.typescriptlang.org/docs/handbook/2/mapped-types.html) · [Tuple mapping](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-3-1.html#mapped-types-on-tuples-and-arrays) · [Conditional inference](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-2-8.html#type-inference-in-conditional-types)

TypeScript 7.1 checks a distributed constituent as distinct from the original type parameter. Suppose `Allowed extends All` and `All` can be `"reserve" | "freeze"`. After distributing, the current `All` can be just `"freeze"`, even when `Allowed` is `"reserve"`. Code requiring `Allowed` to fit the current constituent needs a fresh proof. Test `All extends Allowed` for per-case membership, and bracket the parameters for a whole-union relation. [7.1 constituent checks](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#stronger-checks-when-using-distributive-type-parameters)

The accumulator gives segment extraction a tail call in the recursive branch. Tail recursion can save intermediate instantiations. Union multiplication inside template interpolation and distinct accumulator states still consume checker resources. Named contracts can reduce declaration size and give reusable relations a stable cache identity. `--extendedDiagnostics` measures aggregate cost, `--generateTrace` attributes operations, and native `--pprofDir` profiles the compiler. Compare the same sources and settings. [Conditional tail recursion](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-4-5.html#tail-recursion-elimination-on-conditional-types) · [Compiler performance guidance](https://github.com/microsoft/TypeScript/wiki/Performance) · [Native profiling flags](https://github.com/microsoft/typescript-go/issues/3054)

## [05]-[ALGEBRA_FUSION]

A projection can have two simultaneous interpretations. Its abstract interpretation computes a set of required fields. Its concrete interpreter computes a value from those fields. Represent their product so the reader and the read set are constructed together. `K` tracks the dependencies of one expression. The two branches of `zipWith` can demand different sets and produce unrelated values.

```ts
import { Option } from "effect"

type Projection<K extends string, A> = {
  readonly fields: ReadonlySet<K>
  readonly read: (row: { readonly [P in K]: bigint }) => A
}

const column = <K extends string>(name: K): Projection<K, bigint> => ({
  fields: new Set([name]), read: row => row[name],
})

const zipWith = <L extends string, R extends string, A, B, C>(
  left: Projection<L, A>, right: Projection<R, B>, combine: (a: A, b: B) => C,
): Projection<L | R, C> => ({
  fields: left.fields.union(right.fields),
  read: row => combine(left.read(row), right.read(row)),
})

const allocated = zipWith(column("reserved"), column("released"), (a, b) => a - b)
const exposure = zipWith(allocated, column("capacity"),
  (used, limit) => ({ used, excess: used - limit }))

declare function openRevision<K extends string>(
  fields: ReadonlySet<K>,
): Promise<{ readonly [P in K]: Iterable<bigint> }>

const firstOverdraw = async () => Option.fromIterable(
  Iterator.zipKeyed(await openRevision(exposure.fields), { mode: "strict" })
    .map(exposure.read)
    .filter(row => row.excess > 0n),
)
```

For `reserved=13n`, `released=3n` and `capacity=8n` the row gives `{ used: 10n, excess: 2n }`. A consumer of `allocated` alone opens two columns and can reduce its mapped rows with `(sum, used) => sum + used` and seed `0n`. The third field enters the plan only at the extension. In `zipWith(allocated, allocated, compare)` each physical column advances once per row but the subtraction runs twice. Idempotent union removes duplicate acquisition. An evaluation cache would separately require pure reads and a row identity. [Set union](https://tc39.es/ecma262/#sec-set.prototype.union) · [Keyed joint iteration](https://github.com/tc39/proposal-joint-iteration)

The field constructors must stay authoritative. A `ReadonlySet<"reserved" | "released">` can contain only one key, and a widened `string` destroys the finite-key evidence. Here `openRevision` is used with sets built solely by literal leaves and union. For an arbitrary public set return a partial mapping. Another option is to accept a complete keyed record of column readers and derive acquisition by traversing its actual keys. `satisfies` cannot prove that a set contains every member of its element type. Every acquired column must use the same revision and row order. Strict zip detects a length mismatch only when reached, while `Option.fromIterable` closes the iterator at the first match. Indexed readers admit the equivalent `Iterator.from(indices).map(i => Record.map(readers, read => read(i)))` with Effect's `Record`. The accepted row retains the values even after the source closes. [Iterator declarations](https://github.com/microsoft/TypeScript/blob/b7dbe4cb744bcc727f304952257b598c750c3970/tsc/internal/bundled/libs/lib.esnext.iterator.d.ts) · [Effect Option](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Option.ts#L571-L576)

A first-order tree permits serialization and algebraic rewrites. A fold algebra assigns meaning to its constructors. A hylomorphism consumes each layer as it is generated. In a tagless-final version a caller passes field and arithmetic operations, polymorphic in a type constructor. For Effect, `interface Row<K extends string> extends HKT.TypeLambda { readonly type: Projection<K, this["Target"]> }` gives `HKT.Kind<Row<"reserved">, never, never, never, bigint>` the concrete type `Projection<"reserved", bigint>`. Fixing `K` at the whole program would hide the dependency growth that `L | R` exposes above. [Effect HKT](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/HKT.ts)

A transducer changes a consumer while leaving its accumulator universally quantified. The type `<S, Z>(sink: Step<S, B, Z>) => Step<S, A, Z>` can keep a final result `Z` distinct from the internal state `S`. A framing sink may retain a partial record, stop with an owned answer, or flush on exhaustion. A terminal iterator helper suffices for `firstOverdraw` because it has no deferred flush.

A query interpretation has to preserve comparison behavior. SQL null propagation, binary64 `NaN`, infinities and integer overflow rules can differ from JavaScript arithmetic. A rewrite that moves terms across a comparison is sound under a suitable representation and arithmetic domain. Exact `bigint` comparison may lower to a fixed-width database comparison only when the codec restricts the stored range. Inspectable syntax trees can retain source spans and the numeric domain needed to justify such a rewrite.

## [06]-[CODECS_AND_PATCHES]

In a label patch, absence means keep, explicit `null` means clear and a string means replace. A single codec separates missingness from the selected value. The domain is `Option<string | null>`, so choosing the latest supplied field composes patches. Applying a patch uses the same distinction with the previous value in place of the earlier patch.

```ts
import { Option, Schema } from "effect"

const LabelPatch = Schema.fromJsonString(Schema.Struct({
  label: Schema.OptionFromOptionalKey(Schema.NullOr(Schema.NonEmptyString)),
}))

const composeLabel = (earlier: typeof LabelPatch.Type, later: typeof LabelPatch.Type) => ({
  label: Option.orElse(later.label, () => earlier.label),
})

const applyLabel = (before: string | null, { label }: typeof LabelPatch.Type) =>
  Option.getOrElse(label, () => before)
```

Decoding `{}`, `{"label":null}`, and `{"label":"cold"}` yields `None`, `Some(null)` and `Some("cold")` at the field. Encoding recovers omission, clear and replacement. Spelling such as `{ "label": "\u0063old" }` normalizes to `{"label":"cold"}`. Composing clear followed by replace gives replacement. Reversing them gives clear. Keep is the two-sided identity, and grouping a chain differently leaves its last present edit unchanged. Product composition applies this relation fieldwise. A cross-field invariant belongs to the transition that applies the completed product. `patch.label ?? previous.label` would discard clear. JSON serialization discards `undefined` object properties and replaces `undefined` array positions with null. [Option from a missing key](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [JSON serialization](https://tc39.es/ecma262/#sec-json.stringify)

A brand for integer inventory quantities distinguishes units. It cannot recover precision after decoding through binary64. `Number("9007199254740993")` produces `9007199254740992`, while `BigIntFromString` can decode the original digits exactly and encode a decimal string. `decode(encode(domain))` should preserve domain meaning. `encode(decode(wire))` can canonicalize spelling, field order and other equivalent representations. The codec service parameters can make that normalization depend on a particular configured environment. [Effect schema transformations](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/SchemaTransformation.ts)

| [INDEX] | [BOUNDARY]                                                | [SCHEMA_FORM]                                                               |
| :-----: | :-------------------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Missing key with a supplied value that excludes undefined | `optionalKey`                                                               |
|  [02]   | Missing or undefined                                      | `optional`                                                                  |
|  [03]   | Required key whose value can be undefined or null         | `UndefinedOr` or `NullOr`                                                   |
|  [04]   | Default at ingestion or construction                      | `withDecodingDefaultKey`, `withDecodingDefault` or `withConstructorDefault` |
|  [05]   | Recursive codec or named opaque boundary                  | `suspend` or `Opaque`                                                       |
|  [06]   | Capture parsing or directional conversion                 | `TemplateLiteralParser` or `decodeTo` with `SchemaTransformation`           |
|  [07]   | Class construction or an existing sum                     | `TaggedClass`, `TaggedError` or `toTaggedUnion`                             |

`Schema.Schema<A>` retains the decoded information needed by a representation-independent consumer. `Codec<A, I, RD, RE>` relates the encoded value and separate service requirements. `toCodecJson`, `toJsonSchemaDocument` and `toStandardSchemaV1` project supported parts of the schema AST. A projection can omit the executable semantics of a custom transformation. Parsing options control preservation or rejection of surplus fields. A forwarding consumer can retain uninterpreted fields for a round trip, while a patch decoder can reject unknown names that would silently leave state unchanged. `errors: "all"` can accumulate independent issues. A dependent stage still requires a successful input. Recursive codec construction via `suspend` leaves recursion and cyclic input costs to the traversal. [Effect schema and projections](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [Parsing options](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/SchemaAST.ts) · [Standard Schema](https://standardschema.dev/)

## [07]-[EFFECT_GRAPHS]

### [07.1]-[DATA_DEPENDENCIES]

Read reservations and releases against one pinned revision. The ledger supplies receiver-independent operations. Its pin acquires a lease and release closes it. A sequential await chain would order both reads, and inlining the pin twice would give them independent revisions. A single dependent binding owns acquisition, then a concurrent product computes both reads from that binding.

```ts
const allocatedAt = (bin: string) => Effect.scoped(
  Effect.acquireRelease(ledger.pin(bin), ledger.release).pipe(
    Effect.flatMap(at => Effect.zipWith(
      ledger.reservations(at), ledger.releases(at),
      (reserved, released) => ({ revision: at.revision, allocated: reserved - released }),
      { concurrent: true },
    )),
  ),
)
```

A pure single-use name can move directly to its consumer. The revision name establishes sharing, and the scope gives the lease one live interval per execution. A constant holding the effect still describes a fresh pin on each independent execution. Sharing a running computation or memoizing its result requires an execution owner. Applicative composition expresses the independence of the reads after acquisition. `Effect.bindTo` and `Effect.bind` can name several dependent values when the continuation needs all of them. A fresh `bind` used only by the following stage can usually collapse into `flatMap`. The concurrency option requires a lease that permits simultaneous use. Removing it makes access sequential to support a single session. Parallel execution also changes which failure is observed first and whether sibling work starts. `Effect.all` preserves tuple or record structure, `Effect.forEach` traverses an iterable, and `validate` and `partition` expose different multi-result contracts. `Effect.gen` delegates effects via `yield*`. `Effect.fn` associates a name and tracing span, while `fnUntraced` supplies the function composition without the named span. [Effect composition](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts)

### [07.2]-[RELEASE_OUTCOMES]

The unit of ownership is one page request, including any redirects, retries and body reads. Give that unit a scope. Status failure, malformed JSON and an invalid cursor share one release operation. The successful return contains decoded values. A status error can still carry a response whose open body the scope has closed.

```ts
import { Effect, Schema } from "effect"
import { HttpClient, HttpClientResponse } from "effect/http"

const decodePage = HttpClientResponse.schemaBodyJson(Schema.Struct({
  events: Schema.Array(Schema.Unknown),
  next: Schema.OptionFromNullOr(Schema.URLFromString),
}))

const readPage = (url: URL) => HttpClient.HttpClient.use(client =>
  HttpClient.withScope(client).get(url),
).pipe(
  Effect.flatMap(HttpClientResponse.filterStatusOk),
  Effect.flatMap(decodePage),
  Effect.map(({ events, next }) => [events, next] as const),
  Effect.scoped,
)
```

The service key's `use` introduces the client dependency. The experimental `withScope` attaches transport resources to the current scope. `filterStatusOk` rejects a non-2xx response with the response attached to the status error. Closing the scope aborts open bodies, even on the branch that never consumes one. A protocol requiring a special `304` can use `HttpClientResponse.matchStatus`, where an exact code takes precedence over its status family. `schemaBodyJson` validates the page envelope and leaves event elements unknown. A malformed JSON document fails before the first event. A malformed event in valid JSON can remain unobserved. [Request scope](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/http/HttpClient.ts#L3025-L3066) · [Status interpretation](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/http/HttpClientResponse.ts#L231-L347) · [Body codec](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/http/HttpIncomingMessage.ts#L74-L98)

Aborting a request and recording the outcome of a cooperative cancellation are different contracts. An adapter that owns a raw Web `Response` can preserve `{ status: response.status, release: (await Promise.allSettled([response.body?.cancel()]))[0] }` for a rejected status. That retains a cancellation rejection alongside the status. A null body contributes a fulfilled `undefined`. `Effect.tryPromise` supplies an abort signal and maps promise rejection to a typed failure. The fiber can finish interruption before the producer finishes cleanup. `Effect.promise` treats rejection as a defect. `Effect.try` and `Effect.sync` make the corresponding synchronous distinction. `Effect.suspend` defers effect construction and `Effect.callback` can return interruption cleanup for a registration. [Promise adapters](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Effect.ts) · [Fetch body ownership](https://fetch.spec.whatwg.org/#concept-body-consume-body)

`Effect<A, E, R>` tracks success, expected failure and required services. `Cause<E>` represents expected failure, defect and interruption. `Exit<A, E>` exposes completion as data, and `catchTag` or `catchTags` selects expected failure constructors. `catchCause` observes the broader cause. `orDie` moves an expected failure into defects and removes it from the typed failure channel. A finalizer that fails can contribute its own cause. Represent a release result as data when both primary and release outcomes must fit an expected error contract. [Cause](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Cause.ts) · [Exit](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Exit.ts)

### [07.3]-[LAYER_CONSTRUCTION]

`Context.Service` associates a service contract with a runtime key, and `Context.Reference` supplies a default for an absent override. `Layer.effect` owns effectful service construction. `Layer.merge` combines outputs. `Layer.provide` supplies construction dependencies, while `provideMerge` also exposes those dependencies. A service method can have additional invocation requirements. A `Layer.MemoMap` makes shared nodes construct once per graph owner, and `Layer.fresh` opts a node out. A shared ledger pool can outlive many reservations, while the pin belongs to one execution. `ManagedRuntime.make` gives repeated host calls an explicit graph owner with disposal. [Context](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Context.ts) · [Layer](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Layer.ts) · [ManagedRuntime](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/ManagedRuntime.ts)

`acquireRelease` registers its release under a scope, protecting acquisition from interruption by default. `acquireUseRelease` associates release directly with the use outcome. `acquireDisposable` bridges ECMAScript disposal. A foreign producer reporting a handle after cancellation still needs to arrange release. `uninterruptibleMask` protects an acquire-to-register interval while allowing a region to restore its prior interruptibility. In JavaScript, `using` and `await using` close registrations in reverse order through `Symbol.dispose` or `Symbol.asyncDispose`. `SuppressedError` preserves an active exception when a disposer throws. `DisposableStack.adopt` registers a foreign value, `defer` registers cleanup alone and `move` transfers the obligations. `AsyncDisposableStack` can retain asynchronous finalizers. Escaped aliases remain subject to the owner's actual lifetime. [Effect Scope](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Scope.ts) · [Explicit resource management](https://tc39.es/ecma262/#sec-disposablestack-objects)

`forkChild` follows the parent fiber, `forkScoped` and `forkIn` follow a scope, and `forkDetach` gives work an independent lifetime. `Fiber.join` observes completion and inherits the defined fiber state. `Fiber.await` returns an `Exit`, and `Fiber.interrupt` interrupts and awaits completion. `race` selects a success, while `raceFirst` selects the first completion. A timeout can outlast its nominal deadline while finalizers run. `AbortSignal.any` passes the winning reason to a cooperating producer. Retry schedules failures, while repeat schedules successes. `Schedule.max` selects the larger delay and stops when either schedule stops. `Schedule.min` uses the earlier available delay and continues while either schedule continues. Compose `exponential` and `recurs` with `max` to cap recurrences. `jittered` changes delays. A retry after an ambiguous write also needs an operation whose repetition is defined. [Fiber](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Fiber.ts) · [Schedule](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schedule.ts) · [Abort signals](https://dom.spec.whatwg.org/#interface-AbortSignal)

## [08]-[DEMAND_AND_REPLAY]

A cursor request can allocate a page before delivering its first event. The pipeline decodes on demand, keeps one registered refresh per bin, and stops at the first freeze. `firstPage` is a URL. `readPage` returns the events and a possible next URL. `refresh` is a best-effort cache update. The event codec yields a `_tag` and canonical `bin`, with decoded variants independent of the command replies.

```ts
import { Effect, FiberMap, Schema, Stream } from "effect"

const decodeEvent = Schema.decodeUnknownEffect(InventoryEvent)
const firstFreeze = Effect.scoped(Effect.gen(function* () {
  const updates = yield* FiberMap.make<string>()
  return yield* Stream.paginate(firstPage, readPage).pipe(
    Stream.mapEffect(value => decodeEvent(value)),
    Stream.tap(event => FiberMap.run(updates, event.bin, refresh(event.bin))),
    Stream.filter(event => event._tag === "Frozen"),
    Stream.runHead,
  )
}))
```

The lambda around `decodeEvent` deliberately exposes one argument. The decoder's optional second argument is parse options, whereas `mapEffect` supplies an index. Passing the decoder directly would couple incompatible call conventions. For the page `[Scan, Frozen, malformed]`, sequential `mapEffect` and `runHead` return `Frozen` without decoding the third event. Reversing the order fails on the malformed record. A page codec that also decoded each event would observe the entire page and could fail before returning any event. Concurrent mapping, page prefetch and decoding before the stream are independent sources of speculation. In the example, a successful pull starts a refresh before the predicate observes that event. Starting a newer refresh for the same bin interrupts the prior one. A replaced fiber can still be finalizing, and a foreign producer can continue until it observes cancellation. Returning the freeze or failing the stream closes the map scope and interrupts remaining refreshes. A refresh for the matching freeze can therefore be cancelled too. A mandatory update would need to complete in the main effect before the cutoff. [Stream implementation](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Stream.ts) · [FiberMap](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/FiberMap.ts)

A byte budget must cover transport, parser, ordered output buffers and retained backing allocations. Counting items bounds bytes only when item sizes are already bounded. Ordered concurrency can accumulate completed results behind one slow item. Unordered output releases completed items earlier and moves sequence reconstruction downstream. `Sink` interprets a prefix or fold, and `Stream.peel` exposes the remaining stream under the original pull's scope. A `Channel` can express input, output, completion and failure at the same level. [Sink](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Sink.ts) · [Channel](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Channel.ts)

A push source without a pause API forces a queue policy. `Stream.callback` exposes a producer queue. `Stream.share` chooses upstream lifetime, replay and lag. Dropping the newest event preserves older pending work, while sliding drops the oldest and suspension requires a cooperating producer. `switchMap` gives the newest stream precedence. A `Deferred` shares a result and leaves cancellation ownership to the enclosing design. `PubSub` fans out to subscribers. Queue capacity limits waiting items, while `Semaphore.withPermits` can bound work in flight. Effect 4.2.1 marks `PartitionedSemaphore` unstable. [Queue](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Queue.ts) · [PartitionedSemaphore](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/PartitionedSemaphore.ts)

`SynchronizedRef` serializes effectful state modifications. `SubscriptionRef` also exposes observations, and `TxRef` participates in a transaction across cells. `Effect.txRetry` can suspend until a read value changes. Retrying the local transaction reruns decisions, so move an external operation behind durable commit or supply idempotency for an ambiguous result. `RequestResolver` batches independent calls and can distribute per-key outcomes after a shared transport response. `ExecutionPlan` selects among ordered policies or resources after outcomes. [TxRef](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/TxRef.ts) · [RequestResolver](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/RequestResolver.ts) · [ExecutionPlan](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/ExecutionPlan.ts)

## [09]-[RUNTIME_LAYOUT]

A worker can receive a run of little-endian revisions inside a much larger binary batch. A `Uint8Array` view may be a pooled Node `Buffer`. Transferring its backing allocation can detach sibling views, send unrelated data or fail when the allocator marks the buffer untransferable. Copy only the selected run and transfer that dedicated allocation.

```ts
import type { MessagePort } from "node:worker_threads"

function sendRevisions(port: MessagePort, column: Uint8Array, start: number, end: number) {
  const width = BigUint64Array.BYTES_PER_ELEMENT
  const packet = Uint8Array.from(column.subarray(start * width, end * width))
  port.postMessage(packet, [packet.buffer])
}
```

The range is a known in-bounds half-open interval of whole records. `subarray` clamps and accepts negative offsets, so the operation cannot establish that invariant for an untrusted range. `Uint8Array.from` creates independent bytes even when `Buffer.slice` would retain a view. The sender loses the packet and keeps the batch. At the receiver, `new DataView(packet.buffer, packet.byteOffset, packet.byteLength).getBigUint64(0, true)` reads the first revision of a nonempty run, with explicit endianness and bounds relative to that run. `Buffer.from(arrayBuffer, offset, length)` shares storage, `Buffer.from(typedArray)` copies elements into byte values, and a retained subarray can keep a large slab live. `markAsUntransferable` marks allocations expressly barred from transfer. [Typed arrays and DataView](https://tc39.es/ecma262/#sec-structured-data) · [Node Buffer](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/buffer.md) · [Worker transfer](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/worker_threads.md)

Generic typed-array declarations distinguish backing families such as `ArrayBuffer` and `SharedArrayBuffer`. Detachment, access ranges and lifetime remain runtime state. Resizable buffers support length-tracking views, while a fixed-length view can become inaccessible until it fits again. `transferToFixedLength` transfers to nonresizable storage and detaches the source. Its observable contract allows a physical copy. Shared memory instead needs publication with Atomics. For example, publish the slot's sequence number after a producer writes the row, and let the consumer acquire that sequence before reading it. `Atomics.waitAsync` can wait on a state change without blocking the event loop. `Atomics.pause` supplies a spin-loop hint. [Typed-array type parameters](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-7.html#support-for---target-es2024-and---lib-es2024) · [Transfer semantics](https://tc39.es/ecma262/#sec-arraybuffer.prototype.transfertofixedlength) · [ECMAScript memory model](https://tc39.es/ecma262/#sec-memory-model)

Storage can use dictionary IDs for repeated labels, offsets for variable-width data and a validity bitmap for omission distinct from zero or `NaN`. `BigUint64Array` has fixed-width wrapping storage even when the corresponding domain `bigint` is unbounded. A `Float16Array` rounds on write and returns a `number` at read. Independent columns favor selective scans, while grouping fields favors repeated joint access. Persistent collections share nodes between revisions, and a retained root keeps its reachable allocation live. An optic separates an edit from its access path. A lens guarantees one focus, while a prism selects a variant and leaves a residual when it does not match. A partial focus can describe editing a present value. Insertion has a distinct contract. [Effect optics](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Optic.ts)

## [10]-[CLASSES_AND_DECORATORS]

A method used as a detached callback needs the instance that owns its private fields. A standard method decorator can install one bound method per instance when the instance is initialized. Its context constrains use to public instance methods with a receiver and one call signature. The operation's tuple and result stay coupled to the original function.

```ts
function bound<This extends object, Args extends unknown[], Out>(
  method: (this: This, ...args: Args) => Out,
  context: ClassMethodDecoratorContext<This, (this: This, ...args: Args) => Out> &
    { readonly private: false; readonly static: false },
) {
  context.addInitializer(function () {
    Object.defineProperty(this, context.name, {
      configurable: true, writable: true, value: method.bind(this),
    })
  })
}

class ReservationDesk {
  #bin: string
  constructor(bin: string) { this.#bin = bin }

  @bound reserve(count: bigint) {
    return inventory.reserve.run({ bin: this.#bin, count })
  }
}

Effect.forEach([1n, 2n], new ReservationDesk("B4").reserve)
```

The method initializer runs before instance fields. `Effect.forEach` receives the bound function once and sequences its returned effects when the traversal executes. Binding can happen then because private-field access occurs later at invocation. The decorator installs an own property with stable identity per instance and no extra call-site closure. Binding the received method deliberately selects that implementation. An inherited decorator that must honor overrides can read `context.access.get(this)` instead, with a corresponding change to lookup timing. A replacement preserving a single `Args` and `Out` cannot promise arbitrary generic or overloaded relationships. [TypeScript standard decorators](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-5-0.html#decorators) · [Decorator initializer mechanics](https://github.com/tc39/proposal-decorators)

Field decorators can transform the initial value, and auto-accessor decorators can replace `get`, `set` and `init` while the element owns a hidden backing slot. Decorator expressions evaluate in source order and apply in reverse on one element. `context.access` can expose functions for private elements. `context.metadata` relies on the separate metadata mechanism and host `Symbol.metadata`. Legacy `experimentalDecorators` uses a different call convention and has parameter decorators and `emitDecoratorMetadata`. Generic and structural types remain erased. [Decorator metadata](https://github.com/tc39/proposal-decorator-metadata)

A proxy has its own identity and does not acquire the target's private brand. `Reflect.get(target, property, receiver)` passes the specified receiver to inherited accessors, so receiver choice can change whether a private field access succeeds. Binding a method to the target changes its identity and extraction behavior. Traps obey configurability and extensibility invariants. `Symbol.hasInstance` customizes `instanceof` independently of private branding. Static blocks initialize private class state. A WeakMap tracks object identity and does not conflate proxies with targets. [Proxy invariants](https://tc39.es/ecma262/#sec-proxy-object-internal-methods-and-internal-slots) · [Private-brand algorithm](https://tc39.es/ecma262/#sec-privateelementfind)

## [11]-[NATIVE_COMPILER]

On 19 December 2026, the `typescript` npm tags identify 7.1.2 as `latest` and 7.2.0-dev.20261217.1 as `next`. TypeScript 7 uses a native Go compiler and an LSP-based editor service. The public 7.1 API uses native clients and snapshots. The classic JavaScript compiler API is distributed separately through `@typescript/typescript6`. A classic transformer or tsserver plug-in has a different contract from a native AST operation or a content mapper. [npm tags](https://registry.npmjs.org/-/package/typescript/dist-tags) · [TypeScript 7.0 release](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/) · [TypeScript 7.1 API](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#typescript-71-api)

The [published 7.2 nightly](https://registry.npmjs.org/typescript/7.2.0-dev.20261217.1) preserves target type-parameter identity through recursive signature comparison. For a changing view type, the next selection and the previous selection are distinct generic choices. The consumer signature below expects its second result to describe the current call's selected type, while the implementation supplies the previous call's type.

```ts
interface HistoryView<Previous> {
  select<Next>(next: Next, previous: Previous): readonly [HistoryView<Next>, Previous]
}

interface SelectedView<Previous> {
  select<Next>(next: Next, previous: Previous): readonly [SelectedView<Next>, Next | string]
}
```

Assigning `HistoryView<string>` to `SelectedView<string>` passes the first call's result check on the second slot because `string` fits `Next | string`. At the next call, let the previous selection be `bigint` and the next selection be `boolean`. The source now returns `bigint` where the target promises `boolean | string`. Substituting a reused declared type parameter for a fresh target parameter previously conflated the inner and outer choices. Keeping their identities rejects the assignment. The same fix preserves a sibling constraint like `B extends A` with both parameters from the target instantiation. [Nightly revision](https://github.com/microsoft/TypeScript/commit/b7dbe4cb744bcc727f304952257b598c750c3970) · [Signature comparison](https://github.com/microsoft/TypeScript/pull/65777)

The nightly can also skip inference from return types while relating signatures once every source type parameter has a higher-priority candidate. That removes a walk that could instantiate a recursive result alias even when an earlier incompatible result member already decides the relation. In control-flow analysis, a falsy, non-nullish left operand of `??` can reach the false exit without evaluating the fallback. For a count of `0`, a falsy expression result does not establish that the count was missing. The native client adds `checker.getSymbolFlags` and the source-file `commonJsModuleIndicator`, allowing a semantic consumer to observe the compiler's symbol and module classifications directly. [Signature inference](https://github.com/microsoft/TypeScript/pull/65776) · [Nullish control flow](https://github.com/microsoft/TypeScript/pull/65409) · [Native symbol inspection](https://github.com/microsoft/TypeScript/pull/65930)

Order-independent checking and a dynamic `--checkers` scheduler appear as 7.2 roadmap work. The determinism draft can record the relation cost behind a cache hit, so previous queries do not decide whether a later comparison overruns its budget. Cycles require a policy for provisional results. A work-stealing scheduler depends on a result that survives different checker orderings. Fixed checker counts and project-level scheduling already exist. A concrete source of order dependence was mutually recursive variance inference. [The fix](https://github.com/microsoft/TypeScript/pull/65950) merged after the named nightly’s source revision. [7.2 iteration plan](https://github.com/microsoft/TypeScript/issues/65969) · [Deterministic checker draft](https://github.com/microsoft/TypeScript/pull/65293) · [Dynamic checker experiment](https://github.com/microsoft/TypeScript/pull/65367)

### [11.1]-[EMITTER_BOUNDARIES]

| [INDEX] | [OPTION]                                              | [BOUNDARY]                                                                    |
| :-----: | :---------------------------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `isolatedModules`                                     | Diagnoses constructs requiring cross-file knowledge for an isolated transform |
|  [02]   | `isolatedDeclarations`                                | Requires exported declarations that an isolated emitter can produce           |
|  [03]   | `noCheck`                                             | Skips full semantic checking. Declarations can still require type computation |
|  [04]   | `emitDeclarationOnly`                                 | Emits the declaration projection independently of JavaScript                  |
|  [05]   | `composite`, `references`, `tsc -b`                   | Define and build projects with declaration and incremental state boundaries   |
|  [06]   | `--checkers` and `--builders`                         | Set within-project checker and across-project build concurrency               |
|  [07]   | `--singleThreaded`                                    | Serializes wider compiler work, including parse and emit                      |
|  [08]   | `--showConfig`, `--explainFiles`, `--traceResolution` | Show effective options, inclusion provenance and resolver decisions           |

A public annotation can remove a downstream dependency on the implementation body. Given an independently emittable contract, declaration consumers can begin from it while semantic checking proceeds. TypeScript 7.1 schedules builds by dependency depth and compacts checker metadata and instantiation caches. The dependency graph's critical path limits gains from extra builders. Builders and checkers can multiply peak CPU and memory demand. [Isolated declarations](https://www.typescriptlang.org/tsconfig/#isolatedDeclarations) · [Project references](https://www.typescriptlang.org/docs/handbook/project-references.html) · [Native parallelism](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/#project-reference-builder-parallelization) · [7.1 optimizations](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#optimizations)

Declaration emit writes an inferred type through names its consumers can import. With `class Row extends Schema.Opaque<Row>()(fields)` exported, `export const page = Schema.Array(Row)` in another module emits `Schema.$Array<typeof Row>`. A schema value has no type name of its own, so its `Schema.Struct` field types repeat in each declaration built from it. Suppose the module keeps `Row` private and exposes it as `static readonly Row = Row` on an exported `Owner`. The compiler cannot refer to `Row` from the consumer, so `Schema.Array(Owner.Row)` emits the constructor type member by member, including every inherited overload. A `unique symbol` brand in that private type fails with TS2527. A private interface in an inferred result fails with TS4023. Exporting the type under its own name gives the emitter a reference. An annotation naming a public type does the same for a dependency's internal module. [Opaque schemas](https://github.com/Effect-TS/effect/blob/effect%404.2.1/packages/effect/src/Schema.ts) · [Declaration emit](https://www.typescriptlang.org/tsconfig/#declaration)

### [11.2]-[VIRTUAL_COMPILATION]

A declaration generator can compare schema-derived API source revisions without writing generated intermediates to disk. One file-system layer describes the changed source. The updated snapshot supplies an independent semantic view that shares the unchanged file-system base with its predecessor.

```ts
import { resolve } from "node:path"
import { ScriptTarget } from "typescript/ast"
import { createFileSystemLayer, createFileSystemWithLib } from "typescript/fs"
import { API } from "typescript/sync"

const file = resolve("capacity.ts")
using api = new API()
using before = api.createSnapshot({
  fileSystem: createFileSystemWithLib([[file, "export const capacity = 8192;"]]),
  createPrograms: [{
    rootFiles: [file],
    compilerOptions: {
      target: ScriptTarget.ES2026, isolatedDeclarations: true,
      declaration: true, emitDeclarationOnly: true,
    },
  }],
})
using beforeProgram = before.operation.createdPrograms[0]
using after = before.update({
  fileSystem: createFileSystemLayer([[file, "export const capacity: number = 16384;"]]),
  ensurePrograms: [beforeProgram.id],
})
using afterProgram = after.getProgram(beforeProgram.id)

beforeProgram.emitToString().outputFiles.values().next().value?.text
afterProgram?.emitToString().outputFiles.values().next().value?.text
```

The first declaration says `export declare const capacity = 8192;`. The second says `export declare const capacity: number;`. Further changes to the initializer leave the second declaration's type stable. Program identifiers can persist across snapshots, while semantic nodes, symbols and types belong to one snapshot. Dispose program handles before their snapshot and API. `typescript/sync` and `typescript/async` serve different scheduling needs. Batching can reduce boundary crossings. `typescript/ast`, `typescript/ast/is` and `typescript/ast/factory` expose syntax, refinements and immutable construction. Symbol resolution requires semantic handles. `createFileSystemFromSnapshot` can carry file state forward. `typescript/wasm` and `@typescript/typescript-wasip1-wasm` provide an experimental WASI preview 1 transport independently of the JavaScript target. In the [pinned reactor transport](https://github.com/microsoft/TypeScript/pull/65973) a host exception escaping a reactor export renders that session unusable. Re-entering it from disposal could otherwise mask the original failure. [Native API snapshots](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#snapshots) · [Native API documentation](https://github.com/microsoft/TypeScript/pull/65981) · [WASI transport](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#experimental-webassembly-wasip1-support)

A `contentMappers` package can lower an authored expression `remaning >= 4` to `gte(read("remaning"), 4n)`. Constraining `read` to reply keys gives a diagnostic on the misspelling. Map the generated token back to authored range `[0, 8)`. The synthetic `read(` and the generated bigint suffix have no authored token. A rename requires an editable authored range and an edit legal in the source grammar. Generated punctuation cannot be mapped by a uniform offset. Keep the region records in the version that produced the virtual file. TypeScript's CLI loads registered mappers with `--runExternalCode`. In 7.1, `disableDynamicImportExtensionRewriting` suppresses rewriting for computed paths while retaining supported static relative rewrites. [Content mapper protocol](https://www.typescriptlang.org/docs/handbook/content-mappers/implementation.html) · [7.1 dynamic import rewriting](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#--disabledynamicimportextensionrewriting)

## [12]-[PACKAGE_RESOLUTION]

The loader chooses the package branch before its implementation runs. Each branch of a dual-published scan can select its declaration and JavaScript together. A CommonJS consumer of `inventory-columns/scan` then receives a `.d.cts` contract for the `.cjs` entry. The ESM branch pairs `.d.mts` with `.mjs`. The nested `types` entry precedes `default` because branch selection follows property order.

```json
{
  "name": "inventory-columns",
  "exports": {
    "./scan": {
      "import": { "types": "./scan.d.mts", "default": "./scan.mjs" },
      "require": { "types": "./scan.d.cts", "default": "./scan.cjs" }
    }
  }
}
```

An ESM module can describe a CommonJS client without changing its own runtime format. Its type import chooses `require` for that one request. The value import remains ESM and initializes the ESM implementation. Loading two implementations can produce distinct singleton state and incompatible class identities. A shared `module-sync` target can instead route both mechanisms to one ESM module. Node `require(esm)` needs the entire reachable graph to be synchronous. A transitive top-level `await` breaks that contract. [TypeScript module resolution](https://www.typescriptlang.org/docs/handbook/modules/reference.html#packagejson-exports) · [Node package conditions](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/packages.md#conditional-exports)

```ts
import type { Scan } from "inventory-columns/scan" with { "resolution-mode": "require" }
import { firstOverdraw } from "inventory-columns/scan"
```

| [INDEX] | [MECHANISM]                                              | [EFFECT]                                                                             |
| :-----: | :------------------------------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `module: "nodenext"`                                     | Models Node resolution and per-file ESM or CommonJS interpretation                   |
|  [02]   | `module: "preserve"` with `moduleResolution: "bundler"`  | Preserves supported input forms and models bundler lookup                            |
|  [03]   | Package `exports` and `imports`                          | Declare public subpaths and internal `#` specifiers                                  |
|  [04]   | `customConditions` and Node `--conditions`               | Supply checker and runtime condition sets independently                              |
|  [05]   | `paths`                                                  | Changes checker lookup. Executed specifiers still need corresponding host resolution |
|  [06]   | `verbatimModuleSyntax`                                   | Preserves value imports and erases explicitly type-only imports                      |
|  [07]   | `rewriteRelativeImportExtensions`                        | Rewrites supported relative TypeScript extensions on emit                            |
|  [08]   | `erasableSyntaxOnly`                                     | Diagnoses TypeScript syntax requiring a value transform                              |
|  [09]   | `with { "resolution-mode": "require" }` on a type import | Uses the require branch for the type request                                         |
|  [10]   | `--experimental-package-map=<path>`                      | Gives the alpha runtime an explicit mapping for bare specifiers                      |

A value import attribute communicates with the loader. TypeScript 7.1 can describe a matching ambient module via `declare module "*" with { type: "text" }`, with the body declaring a string default export. Node text modules are enabled by default from alpha.0.3.0 and retain release-candidate status in the pinned API. Node's TypeScript loader strips erasable syntax while preserving source positions. It follows runtime package rules for `.ts`, with `.mts` and `.cts` fixing the format. Enums, parameter properties, runtime namespaces and TSX require a transformer. A compiler path mapping, a successful semantic check and a host proposal implementation are separate dependencies. [7.1 ambient import attributes](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#support-for-import-attributes-in-ambient-modules) · [Node text modules](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md#text-modules) · [Node type stripping](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/typescript.md)

Node removed `--experimental-transform-types` in 26. Stable `module.stripTypeScriptTypes` accepts strip mode. The default loader rejects stripping under `node_modules`. `--experimental-strip-private-modules` relaxes that rule for packages with `"private": true`. Release-candidate `module.registerHooks` supplies synchronous resolve and load hooks and a deregistration handle. The older asynchronous `module.register` is deprecated in the pinned alpha. `module.enableCompileCache()` caches compiled code across launches, `--enable-source-maps` changes stack reporting and `findPackageJSON` locates package metadata. Resolver behavior still follows the host and its registered hooks. [Node package maps](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/packages.md#package-maps) · [Node module hooks](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/module.md)

### [12.1]-[MODULE_PHASES]

A source import gives one compiled kernel to multiple independently instantiated scans. Each revision has its own memory supplied by `memoryByRevision`. The Wasm binary imports that memory as `env.memory`. One module source resolves and compiles once. The instances can differ in host imports and state.

```ts
import source kernel from "./scan.wasm"

const scans = new Map(
  Array.from(memoryByRevision, ([revision, memory]) => [
    revision, new WebAssembly.Instance(kernel, { env: { memory } }),
  ]),
)
```

An ordinary Wasm import yields an evaluated instance in the module graph. The source-phase form and `await import.source(specifier)` yield a `WebAssembly.Module` on this Node version. TypeScript 7.1 exposes `AbstractModuleSource` with suitable module settings and ESNext library declarations. Support for importing JavaScript as a source object follows a separate host implementation. A Wasm ABI still needs explicit byte and element units and an ownership policy. Refresh cached views after memory growth according to the underlying buffer and view contracts. [7.1 source imports](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#source-phase-imports) · [Node Wasm source imports](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/esm.md#wasm-source-phase-imports) · [WebAssembly JS interface](https://webassembly.github.io/spec/js-api/)

A static value import normally links and evaluates dependencies before importer execution. `await import(specifier)` starts a dynamically selected request and fulfills after evaluation. `import defer * as namespace from "./graph.js"` loads and links statically, with synchronous evaluation deferred where the proposal permits. Namespace use can trigger evaluation. Async dependencies have their own timing rules. TypeScript preserves supported defer syntax under appropriate module settings. The pinned Node alpha enables it with `--js-defer-import-eval`. [TypeScript defer imports](https://devblogs.microsoft.com/typescript/announcing-typescript-5-9/#support-for-import-defer) · [TC39 deferred imports](https://github.com/tc39/proposal-defer-import-eval) · [Node V8 15.6 behavior](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156)

## [13]-[NODE_AND_ECMASCRIPT]

Node 27.0.0-alpha.0.4.0, published 17 December 2026, pins V8 15.6.75.60-node.15, libuv 1.52.1 and SQLite 3.55.0 in the official macOS arm64 build, with module ABI 153 and Node-API 10. `target` controls TypeScript emit and `lib` selects declarations. TypeScript 7.1 makes `es2026` a stable target and library choice and exposes further proposals under `esnext`. The engine build determines execution. A TC39 stage, a declaration's availability and a host flag each convey different evidence. [Node alpha release and binaries](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.4.0) · [V8 15.6 release changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156) · [TypeScript 7.1 libraries](https://devblogs.microsoft.com/typescript/announcing-typescript-7-1/#new-library-methods)

| [INDEX] | [OPERATION]                                     | [CONSEQUENCE_FOR_THE_SCAN]                                                                    |
| :-----: | :---------------------------------------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `Iterator.zip`, `zipKeyed`                      | Positional alignment with `shortest`, `strict` or padded `longest` exhaustion                 |
|  [02]   | `Iterator.concat`, `includes`, `join`           | Delay opening later inputs, close early on a match, or consume the whole source, respectively |
|  [03]   | `Promise.allKeyed`, `allSettledKeyed`           | Stage 3 keyed products with 7.1 ESNext types. Absent from the stock alpha binary              |
|  [04]   | `Promise.try`, `Promise.withResolvers`          | Synchronous callback initiation and an explicitly owned completion pair, respectively         |
|  [05]   | `Math.sumPrecise`                               | Accurate summation within binary64. Decimal accounting still needs its own representation     |
|  [06]   | `Temporal.Instant`, `ZonedDateTime`             | A timeline instant and a named-zone calendar representation                                   |
|  [07]   | `JSON.parse` reviver context and `JSON.rawJSON` | Original numeric source on decode and controlled numeric spelling on encode                   |
|  [08]   | `Uint8Array.setFromBase64`                      | Separate counts for encoded characters read and decoded bytes written                         |

A short or strict zip can consume an item while discovering another source's exhaustion. Independent event sequences need a timestamp or revision merge and, for out-of-order producers, a watermark or bound. Stage 4 iterator `chunks` and `windows`, and the separate `AsyncIterator` helper global, are absent from the pinned stock macOS arm64 binary. Async generators remain available. Native promises accept work that may already be active. Keyed aggregation preserves input keys but supplies neither a concurrency bound nor linked cancellation. A deadline raced against a promise only decides what the waiter observes. [Joint iteration](https://github.com/tc39/proposal-joint-iteration) · [Iterator chunking and windowing](https://github.com/tc39/proposal-iterator-chunking) · [Async iterator helpers](https://github.com/tc39/proposal-async-iterator-helpers) · [Keyed promises](https://github.com/tc39/proposal-await-dictionary)

A reservation expires at a point on the timeline. Recurring stocktake schedules can instead follow wall time in a zone, where adding one calendar day can span a duration other than 24 hours. Reviver `context.source` can reconstruct a bigint from numeric text even when the parsed value already rounded. A raw JSON number retains its chosen spelling through serialization but needs a compatible recipient. A streaming Base64 decoder retains the unread partial quartet and advances the output cursor by bytes written. Its boundary policy specifies alphabet and final strictness. [Temporal](https://tc39.es/proposal-temporal/) · [Precise summation](https://tc39.es/ecma262/#sec-math.sumprecise) · [JSON source access](https://tc39.es/proposal-json-parse-with-source/) · [Base64 and hex](https://tc39.es/proposal-arraybuffer-base64/spec/)

`Map.getOrInsertComputed` and its WeakMap counterpart run the computation for an absent key. A present key mapped to undefined remains present. A cache of promise values must decide how long to retain rejection and who invalidates a computation in progress. `Error.isError` observes the Error brand across realms. `RegExp.escape` protects a literal label embedded beside other regex syntax, including an escape that would absorb the label's first character. [Map upsert](https://tc39.es/proposal-upsert/) · [Error branding](https://tc39.es/proposal-is-error/) · [RegExp.escape](https://tc39.es/ecma262/#sec-regexp.escape)

| [INDEX] | [CAPABILITY]                     | [ALPHA_BEHAVIOR]                                                                   |
| :-----: | :------------------------------- | :--------------------------------------------------------------------------------- |
|  [01]   | `--js-immutable-arraybuffer`     | Experimental `transferToImmutable` changes backing storage semantics               |
|  [02]   | `--js-regexp-buffer-boundaries`  | Experimental `\A` and `\z` match whole-input boundaries in supported Unicode modes |
|  [03]   | `--wasm-<name>`                  | V8 15.6 spelling replaces `--experimental-wasm-<name>`                             |
|  [04]   | `Intl.Locale.prototype.variants` | Reads identifier variants independently of maximized script or region              |
|  [05]   | `v8.cachedDataVersionTag()`      | Tracks compilation compatibility across Node's patched V8 builds                   |
|  [06]   | `--max-old-space-size`           | Overrides heap sizing. ArrayBuffer and Buffer pressure also counts                 |

The updated `v8.serialize` format can change what earlier Node versions read. Store application revisions in an explicit format across worker or cache upgrades. V8 can also change the number of microtask turns in `await`. Actual data and ordering dependencies survive scheduling changes. PowerSort changes large-array sorting implementation and keeps the stable sort and comparator contracts. The pipeline proposal is Stage 2. Pattern matching and type annotations are Stage 1. The stock alpha lacks `Symbol.metadata`, `Math.clamp` and `ShadowRealm`. Standard decorator emit and Effect combinators supply their own semantics. [Node V8 changes](https://nodejs.org/en/blog/release/v27.0.0-alpha.0.0.0#v8-156) · [Immutable ArrayBuffer](https://github.com/tc39/proposal-immutable-arraybuffer) · [RegExp boundaries](https://github.com/tc39/proposal-regexp-buffer-boundaries) · [Pipeline](https://github.com/tc39/proposal-pipeline-operator) · [Pattern matching](https://github.com/tc39/proposal-pattern-matching) · [Type annotations](https://github.com/tc39/proposal-type-annotations)

## [14]-[NODE_ISOLATES]

A `worker_threads.Worker` owns a V8 isolate and event loop. Libuv's thread pool runs selected native work. An Effect fiber schedules cooperative computation inside a runtime, and a microtask is a queued JavaScript execution. CPU-bound code can occupy an isolate even when called from a fiber. Request IDs correlate worker messages independently of transfer ownership. `AsyncResource` can associate pool completions with originating operations, and `AsyncLocalStorage.snapshot` preserves current async context for a later callback. [Worker pool context](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/worker_threads.md) · [Async context](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/async_context.md)

A worker-owned SQLite connection bounds statement lifetime and serializes access within that worker. One update can combine expected revision, available inventory and mutability. The statement observes and changes the row atomically, so a separate JavaScript read, capacity branch and revision branch cannot open a gap before commit. The `database` below is the worker's open `node:sqlite` `Database`. The pinned alpha lists this module as stable. Its `bins` table stores signed 64-bit integer quantities and revisions.

```ts
const reserve = database.prepare(`
  UPDATE bins SET reserved = reserved + :count, revision = revision + 1
  WHERE id = :bin AND revision = :expected AND frozen = 0
    AND capacity - reserved >= :count
  RETURNING revision, capacity - reserved AS remaining
`)
reserve.setReadBigInts(true)

reserve.get({ bin: "B4", count: 3n, expected: 7n })
```

A returned row gives the committed revision and remaining capacity for an autocommit statement. No returned row identifies a failed precondition without distinguishing the cases. Preserving specific rejection reasons requires observing them at the same transaction boundary. The domain codec or schema constrains a positive quantity, and storage constrains integer bounds to avoid SQLite arithmetic promotion at the revision limit. `Statement.iterate` supports incremental reading while it retains its statement. `Database.createSession` and `applyChangeset` expose change sets and an explicit conflict policy. `sqlite.backup` is asynchronous with a separate lifetime. An already executing synchronous statement cannot read another worker message to cancel itself. A timed-out caller therefore needs a durable operation ID or another observation to resolve ambiguous commit. [Node 27 SQLite API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/sqlite.md)

Experimental `node:ffi` describes a C ABI at a symbol boundary, including field width, return values and pointers. Platform support depends on the build and libffi. `dlopen`, `dlsym` and `DynamicLibrary` associate symbols with the library owner's lifetime, and `dlclose` must follow the final pointer or callback use. `ffi.toBuffer(pointer, length)` copies by default. Passing `false` borrows mutable memory and depends on explicit foreign ownership. `ffi.exportArrayBufferView` copies into caller-owned storage. Callback pointers require their registration thread, synchronous return and release after any active invocation. Node-API addon compatibility follows Node-API versions. V8 C++ addons follow the module ABI, while a foreign library follows its platform C ABI. [Node FFI](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/ffi.md) · [Node-API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/n-api.md)

Experimental `node:vfs` can choose `MemoryProvider`, `RealFSProvider`, `ZipProvider` or `ComposableProvider` for the same loader consumer. `--vfs-load` selects a startup source. A single executable created with `--build-sea` can use its own VFS through `useVfs` and `vfsArchive`, subject to documented worker loader rules. Build-time code cache can cover mounted assets, while cross-platform preparation requires disabling platform-bound code cache and startup snapshots. `node:sea` supplies copied and raw assets. A mounted asset may have no ordinary filesystem path. Experimental `node:zlib` ZIP APIs construct or read archives, with archive and mount lifetimes independent. [Node VFS](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/vfs.md) · [Single executable applications](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/single-executable-applications.md) · [Node ZIP API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/zlib.md)

`Readable.toWeb` and `Readable.fromWeb` connect separate cancellation and buffering conventions. A `toWeb` queuing strategy can size chunks by bytes, and `stream.pipeline` joins backpressure and teardown. Retained slices can account for substantial memory outside the JavaScript heap despite a small visible queue. In `process.memoryUsage()`, ArrayBuffer memory already contributes to external memory. Use event-loop delay and utilization to distinguish occupied workers from waiting workers. `--cpu-prof` and `--heap-prof` report CPU work and allocation. The alpha's `--process-timeout` reports a process deadline, with `--process-timeout-worker-stacks` extending observation to workers. `node inspect --probe` observes selected expressions and `--experimental-bench` exposes the early-development `node:bench` API. [Stream adapters](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/stream.md) · [Performance hooks](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/perf_hooks.md) · [Runtime flags](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/cli.md) · [Inspector](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/debugger.md) · [Bench API](https://github.com/nodejs/node/blob/v27.0.0-alpha.0.4.0/doc/api/bench.md)

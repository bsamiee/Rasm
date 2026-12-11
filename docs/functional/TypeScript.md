# [TYPESCRIPT]

Functional TypeScript over `effect` under exact optional types, unchecked index access, and erasable syntax.

## [01]-[SHAPES]

Types take a declaration where construction enforces an invariant, consumers match cases, or a concept owns operations, and stay inferred elsewhere:

```ts
class Order extends Schema.Opaque<Order, { readonly Order: unique symbol }>()(
    Schema.Struct({
        lines: Schema.NonEmptyArray(
            Schema.Struct({ sku: Schema.NonEmptyString.pipe(Schema.brand('Sku')), quantity: Schema.Int.check(Schema.isGreaterThan(0)) }),
        ),
        status: Schema.TaggedUnion({ Draft: {}, Placed: { at: Schema.DateTimeUtc }, Cancelled: { reason: Schema.NonEmptyString } }),
        note: Schema.optionalKey(Schema.String),
    }),
) {
    static readonly Patch = Order.mapFields(Struct.map(Schema.optionalKey));
    static readonly reason = Optic.id<Order>().key('status').tag('Cancelled').key('reason');
}
```

- `Schema.Opaque` stays structural until its brand argument holds a `unique symbol` key, then only `make` and decoders produce `Order`
- Consumers index the owner (`Order['lines'][number]`, `Pick<Order, 'note'>`), and read a union as `typeof U.Type`, as no class instance is a union
- `TaggedUnion` derives `cases`, `guards`, `isAnyOf`, `match`, and `matchOrElse`, and `Schema.toTaggedUnion('kind')` derives them over another key
- `Option.none<A>()` and `HashSet.empty<A>()` type the empty slots of an initial value, so a fold or `Ref` infers its whole state from that value
- `Optic` paths cross keys, `.tag` cases, and `.forEach` elements, and `replace` copies the path alone, sharing untouched branches

## [02]-[FUNCTIONS]

Signatures take the subject first and one options record last, return a total value, and serve `pipe` and direct calls from one body:

```ts
class Policy extends Schema.Opaque<Policy>()(
    Schema.Struct({ rate: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), floor: Schema.optionalKey(Schema.Finite) }),
) {}
const discount = Function.dual<(policy: Policy) => (total: number) => number, (total: number, policy: Policy) => number>(
    2,
    (total, { rate, floor = 0 }) => Number.max(total * (1 - rate), floor),
);
const evaluate = flow(Number.sumAll, discount(Policy.make({ rate: 0.1 })), Number.round(2));
```

| [INDEX] | [INPUTS]                   | [SHAPE]                                                                                          |
| :-----: | :------------------------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | Subject and one argument   | `Function.dual<DataLast, DataFirst>(2, body)`, or a predicate over `args` for an optional tail   |
|  [02]   | Subject and further inputs | Owner or one record passed whole, destructured with defaults, as same-typed positions swap       |
|  [03]   | Literal argument           | `const` type parameter keeps it narrow, `NoInfer<K>` stops a later position widening it          |
|  [04]   | Test that narrows          | `Predicate.and` or `compose` of refinements, `Predicate.Struct`, `Array.findFirst` over literals |
|  [05]   | Same body across carriers  | `HKT.TypeLambda` parameter with `HKT.Kind` in the signature                                      |

## [03]-[BRANCHING]

Branches are values closed by type: a case match, a compiled matcher over predicate patterns, a filter, or a table:

```ts
const Rates = { visa: 0.029, amex: 0.035 };
const Payment = Schema.TaggedUnion({
    Card: { network: Schema.Literals(Struct.keys(Rates)), amount: Schema.Finite },
    Transfer: { amount: Schema.Finite },
});
const fee = Payment.match({
    Card: ({ network, amount }) => Number.max(amount * Rates[network], 0.3),
    Transfer: () => 0.25,
});
```

- `Match.type<A>()` and `Match.fn((a, b) => ({ a, b }))` over arguments test past the tag (`Match.when({ amount: Number.isLessThan(0) }, f)`)
- `Match.withReturnType<R>()` opens tuple or literal arms, and `tagsExhaustive` or `discriminatorsExhaustive('type')` closes a union by its key
- Object patterns over `unknown` and `Predicate.isTagged` accept any name, `Match.when(Schema.is(Payment), f)` and `payment._tag === 'Card'` check it

Conditionals fitting a row take its member, `Match` joins arms of different types, other choices stay ternaries, a guard around its whole `??` chain:

| [INDEX] | [NATIVE]                                   | [EXPRESSION]                                                                               |
| :-----: | :----------------------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `a > b ? a : b`, range clamps              | `Number.max`, `Number.clamp`, `Order.max(order)`, `Order.clamp(order)`                     |
|  [02]   | `xs.length === 0 ? z : f(xs)`              | `Array.match({ onEmpty, onNonEmpty })`, its arm typed non-empty                            |
|  [03]   | `x === undefined ? z : f(x)`               | `UndefinedOr.match`, `owner.f?.(x) ?? z`, or `Option.fromNullishOr` once a filter follows  |
|  [04]   | `x === undefined ? [] : [x]` or `{ x }`    | Spread `Array.fromNullishOr(x)`, `Struct.pick(owner, ['x'])`, or `Record.getSomes({ x })`  |
|  [05]   | `test(x) ? Option.some(x) : Option.none()` | `Option.liftPredicate(x, test)`, a ternary where the test reads another value              |
|  [06]   | `switch` on a literal, flag naming a mode  | Module-level table keyed by the case, `keyof typeof Table` its union, nested for key pairs |

Statements deciding whether work runs stay statements, as a combinator around one drops type narrowing and hides its condition:
- `if (test) { yield* run; }` runs on a plain condition, and `Effect.when` takes a condition that is itself an effect
- `if (Option.isSome(found)) { … }` runs effects over a present value, and `Option.match` joins arms returning one type
- `if (bad) { return yield* error; }` precedes a generator's main path, and `Effect.filterOrFail` tests a value inside a pipeline

## [04]-[ITERATION]

Each loop shape has one member naming it, threading state or stopping early without a mutable cell:

| [INDEX] | [SHAPE]                       | [MEMBER]                                                                                              |
| :-----: | :---------------------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | Running value, threaded state | `Array.scan`, `Array.mapAccum`, `Stream.scan`, `Stream.mapAccum`                                      |
|  [02]   | Generate to stop, fixed point | `Array.unfold`, `Stream.paginate`, `Iterable.unfold` until `Equal.equals`                             |
|  [03]   | Prefixes, runs, windows       | `Array.span`, `Array.chop`, `Array.groupWith`, `Array.chunksOf`, `Array.window`                       |
|  [04]   | Buckets, counts, splits       | `Array.groupBy`, `Array.countBy`, one `Array.partition` to a `Result` per item, passes first          |
|  [05]   | Stop at first hit or miss     | `Array.findFirst` with an `Option` mapper over thunks or `Iterable.makeBy`, `Iterable.filterMapWhile` |
|  [06]   | Lazy or lockstep pull         | `Iterator.zipKeyed`, `Iterator.concat`, then `.filter`, `.flatMap`, `.take`, `.toArray`               |
|  [07]   | Filter, map, and flatten      | `Array.filterMap` over a `Filter` (`fromPredicateOption`, `Result.fromNullishOr`), `flatMap` to `[]`  |
|  [08]   | One append per event          | `Chunk.append`, read once by `Chunk.toReadonlyArray`, as an array append copies the list              |
|  [09]   | Tokens of delimited text      | `text.replaceAll(Item, rewrite)` or `matchAll`, one pattern matching an item with its escapes         |

```ts
const extent = UndefinedOr.makeReducer(Struct.makeCombiner({ low: Number.ReducerMin, high: Number.ReducerMax, total: Number.ReducerSum }));
type Tree<A> = Data.TaggedEnum<{ Leaf: { readonly value: A }; Node: { readonly kids: ReadonlyArray<Tree<A>> } }>;
const fold = <A, B>(algebra: { readonly Leaf: (value: A) => B; readonly Node: (kids: ReadonlyArray<B>) => B }): ((tree: Tree<A>) => B) =>
    Match.typeTags<Tree<A>, B>()({ Leaf: ({ value }) => algebra.Leaf(value), Node: ({ kids }) => algebra.Node(kids.map(fold(algebra))) });
```

- `extent.combineAll` over one `{ low, high, total }` per entry folds once, and empty input yields `undefined` in place of `Infinity`
- `fold` holds the recursion once, so each tree operation is an algebra of `Leaf` and `Node` arms (`fold({ Leaf: identity, Node: Number.sumAll })`)
- Trees deeper than the call stack fold with the algebra lifted into `Effect` and children through `Effect.forEach`, as the fiber holds each level

## [05]-[FAILURE]

Absence and expected failure live in the return type, one tagged error per domain holds a `reason` union, and `load` returns an `AccountError`:

```ts
class AccountError extends Schema.TaggedError<AccountError>()('AccountError', {
    reason: Schema.TaggedUnion({ NotFound: { id: Schema.String }, Frozen: {}, Throttled: { retryAfter: Schema.Duration } }),
}) {}
const balance = load('a').pipe(
    Effect.catchReasons('AccountError', { NotFound: () => Effect.succeed(0), Throttled: ({ retryAfter }) => Effect.delay(load('a'), retryAfter) }),
);
```

- Short-circuit -> `Result.gen`, `Option.gen`, `Effect.forEach`, and each `all` over tuples or records stop at the first failure
- Accumulate -> `Effect.validate`, `Effect.partition`, `Effect.all` with `mode: 'result'`, and decoding with `{ errors: 'all' }` keep every failure
- Recover -> exhaustive `catchReasons` removes the error, a partial one keeps it, `catchReason` takes one, `Schema.catchDecoding` drops a bad key
- Convert -> `Effect.tryPromise` hands `try` an `AbortSignal`, `catch` maps the throw to a `Schema.Defect()` field, `Result.try` covers sync code
- Defect -> `Effect.die` and `Effect.orDie` mark broken invariants, and `Effect.matchCauseEffect` folds every outcome once at the entry point

## [06]-[EFFECTS]

Pure `decide` and `evolve` hold the domain, `page` returns commands with an `Option` of the next cursor, and the shell runs once at the entry point:

```ts
class Ledger extends Context.Service<Ledger>()('Ledger', {
    make: Effect.map(TxRef.make<Account>({ balance: 0 }), (state) => ({
        account: TxRef.get(state),
        handle: Effect.fn('Ledger.handle')(function* (command: Command) {
            const events = yield* Effect.fromResult(decide(yield* TxRef.get(state), command));
            yield* TxRef.update(state, (account) => Array.reduce(events, account, evolve));
            return events;
        }, Effect.tx),
    })),
}) {}
const replay = Stream.paginate(0, (cursor) =>
    Effect.retry(page(cursor), Schedule.max([Schedule.exponential('10 millis').pipe(Schedule.jittered), Schedule.recurs(5)])),
).pipe(
    Stream.runForEach((command) => Ledger.use(({ handle }) => handle(command))),
    Effect.andThen(Ledger.use(({ account }) => account)),
    Effect.provide(Layer.effect(Ledger, Ledger.make)),
);
```

Each family pairs its members with the fact that selects one:

| [INDEX] | [FAMILY]   | [MEMBERS]                                                  | [SELECTION]                                                    |
| :-----: | :--------- | :--------------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Define     | `fn`, `fnUntraced`                                         | Callbacks take `fnUntraced`, trailing steps get the arguments  |
|  [02]   | Chain      | `andThen`, `tap`                                           | Effect argument builds at once, function after the prior step  |
|  [03]   | Resource   | `acquireRelease`, `acquireDisposable`, `forkScoped`        | Finalizers and fibers end with their `Scope`, last added first |
|  [04]   | Transact   | `tx`, `txRetry`, `TxRef`, `TxHashMap`, `TxQueue`           | `tx` reruns on conflicting commits, `txRetry` on read changes  |
|  [05]   | Coordinate | `Semaphore.withPermits`, `Queue`, `PubSub`, `FiberMap.run` | `FiberMap.run` interrupts the fiber its key held               |
|  [06]   | Batch      | `Request.TaggedClass`, `RequestResolver.make`, `request`   | Concurrent requests reach one `runAll`                         |
|  [07]   | Repeat     | `max`, `min`, `jittered`, `upTo`, `during` of `Schedule`   | `max` ends with its first input to end, `min` with its last    |
|  [08]   | Run        | `NodeRuntime.runMain`, `NodeServices.layer`                | One call per process, interrupted by `SIGINT` or `SIGTERM`     |

## [07]-[DENSITY]

Siblings differing in one part collapse into one generic, sum with payloads, keyed table, or mapped or indexed type, so a variant adds one row:

```ts
const Formats = { number: Schema.NumberFromString, instant: Schema.DateTimeUtcFromString, span: Schema.DurationFromString };
const parse = <K extends keyof typeof Formats>(raw: string, format: K) => Schema.decodeUnknownResult(Formats[format])(raw);
```

- `(typeof Formats)[K]` types a result by its row, `as const satisfies Record<keyof typeof Row.fields, number>` fails to compile when a key lacks one
- Arms sharing a body become rows of what differs (value, optional step, function in place of flags), and `Record.map` makes each a handler or field
- Values a rule produces come from the rule (`Array.makeBy(steps, (step) => base * ratio ** step)`), never a list of its outputs
- Module-level schemas compile once and derive `toEquivalence`, `toFormatter`, `toJsonSchemaDocument`, `toCodecJson`, and `Arbitrary.schema`
- `Struct.makeOrder`, `Struct.makeCombiner`, and `Struct.evolve` lift per-key members to a record, and `Struct.Lambda` types keys of `Struct.map`
- `Struct.Record(keys, x)`, `Record.map`, `mapEntries` keep literal keys, `Record.filter`, `filterMap`, `getSomes`, `fromEntries` widen to `string`

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                               |
| :-----: | :------------------------------------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `readonly key?: T \| undefined` on a data record               | `Schema.optionalKey`, while option records accept forwarded `undefined` |
|  [02]   | Flag or discriminant beside fields it restates or governs      | One `TaggedUnion` case per state, or a test on the value it restates    |
|  [03]   | Type, schema, class for one concept, class around one field    | One `Schema.Opaque`, the field's own type, or a `Newtype` for an id     |
|  [04]   | `Raw` or `Patch` copy of an owner, fields copied one by one    | `mapFields` for schemas, `Struct.pick` or rest destructuring for values |
|  [05]   | String compared, split, or matched by regex to choose behavior | Literal union or `Schema.TemplateLiteralParser` decoded once            |
|  [06]   | Getter returning a fresh value on a data class                 | Method, or `Schema.extendTo` field, as `Equal` and `Hash` read getters  |
|  [07]   | `Option.isSome(o) ? f(o.value) : b`, nested `Option.match`     | One `Option.match` over `Option.all({ a, b })`, or `Option.gen`         |
|  [08]   | Readiness flag or `Deferred` tested in every handler           | Opening step run to its result before the loop starts                   |
|  [09]   | `find` or `includes` in a loop, `Schema.Literals` membership   | `ReadonlyMap` or `ReadonlySet`, `Array.difference`, `Function.memoize`  |
|  [10]   | `Match.type`, `Schema.is`, `decode*`, or `RegExp` per call     | Bind at module or init scope, outside loops, recursion, and callbacks   |
|  [11]   | `Option` match with `Function.constVoid` in `void` callbacks   | Pure fold reported once at boundary, or predicate on shared adapter     |

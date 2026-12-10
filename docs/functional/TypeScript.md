# [TYPESCRIPT]

Functional TypeScript over `effect` under exact optional types, unchecked index access, and erasable syntax.

## [01]-[SHAPES]

Declarations exist only where a decoder enforces an invariant, consumers match cases, or a concept owns operations, and other types index them:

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
- Consumers index the owner (`Order['status']`, `Order['lines'][number]`, `Pick<Order, 'note'>`), so no alias, mirror, or input record restates fields
- Variants derive through `mapFields` with `Struct.pick`, `Struct.omit`, or `Struct.map` over a schema lambda (`optionalKey`, `NullOr`, `toEncoded`)
- Sums with payloads replace a status beside the optional fields it gates, and `TaggedUnion` derives `cases`, `guards`, `isAnyOf`, and `match`
- `Optic` paths cross keys, `.tag` cases, and `.forEach` elements, and `replace` copies the path alone, sharing untouched branches

## [02]-[FUNCTIONS]

Signatures take the subject first and one options record last, return a total value, and serve `pipe` and direct calls from one body:

```ts
const discount = Function.dual<
    (policy: { readonly rate: number; readonly floor?: number }) => (total: number) => number,
    (total: number, policy: { readonly rate: number; readonly floor?: number }) => number
>(2, (total, { rate, floor = 0 }) => Number.max(total * (1 - rate), floor));
const settle = flow(Number.sumAll, discount({ rate: 0.1 }), Number.round(2));
```

| [INDEX] | [INPUTS]                   | [SHAPE]                                                                                        |
| :-----: | :------------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | Subject and one argument   | `Function.dual<DataLast, DataFirst>(2, body)`, or a predicate over `args` for an optional tail |
|  [02]   | Subject and further inputs | One destructured record with defaults in the pattern, as same-typed positions swap             |
|  [03]   | Input kind chosen by a key | Generic `K extends keyof Table` over a mapped-type table, in place of overloads                |
|  [04]   | Literal argument           | `const` type parameter keeps it narrow, `NoInfer<K>` stops a later position widening it        |
|  [05]   | Test that narrows          | `Refinement` joined by `Predicate.and`, `Predicate.compose`, `Predicate.Struct`                |
|  [06]   | Generic container type     | `in` and `out` on its type parameters, checked against each use                                |

## [03]-[BRANCHING]

Branches are values closed by type: a case match, a compiled matcher over predicate patterns, a filter, or a table:

```ts
const Rates = { visa: 0.029, amex: 0.035 } as const;
const Payment = Schema.TaggedUnion({
    Card: { network: Schema.Literals(Struct.keys(Rates)), amount: Schema.Finite },
    Transfer: { amount: Schema.Finite },
});
const fee = Match.type<typeof Payment.Type>().pipe(
    Match.when({ _tag: 'Transfer', amount: Number.isLessThan(0) }, () => 0),
    Match.tagsExhaustive({ Card: ({ network, amount }) => amount * Rates[network], Transfer: () => 0.25 }),
);
```

- `Struct.keys(Rates)` derives the network union from the table it keys, so a new row extends the schema and `fee` at once
- `Payment.match` covers branches on the tag alone, and `Schema.toTaggedUnion('kind')` derives `match` for another discriminant

Each native conditional has one member stating its rule:

| [INDEX] | [NATIVE]                                   | [EXPRESSION]                                                                   |
| :-----: | :----------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | `a > b ? a : b`, range clamps              | `Number.max`, `Number.clamp`, `Order.max(order)`, `Order.clamp(order)`         |
|  [02]   | `xs.length === 0 ? z : f(xs)`              | `Array.match({ onEmpty, onNonEmpty })`, its arm typed non-empty                |
|  [03]   | `x === undefined ? z : f(x)`               | `UndefinedOr.match`, `UndefinedOr.map`, `Option.fromNullishOr` at the boundary |
|  [04]   | `test(x) ? Option.some(x) : Option.none()` | `Option.liftPredicate(x, test)`, `Array.filterMap` over `Filter.map`           |
|  [05]   | `flag ? a : b` naming a mode               | Literal union keying a table, `Boolean.match` for a real boolean               |
|  [06]   | `if (test) yield* effect`                  | `Effect.when(effect, condition)`, the condition an effect                      |
|  [07]   | `Option.match` with `onNone` doing nothing | `Effect.transposeOption(Option.map(found, run))`                               |
|  [08]   | Guard clause and early return              | Schema check, `Result.filterOrFail`, `Effect.filterOrFail`                     |

## [04]-[ITERATION]

Each loop shape has one member naming it, threading state or stopping early without a mutable cell:

| [INDEX] | [SHAPE]                       | [MEMBER]                                                                                   |
| :-----: | :---------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Running value, threaded state | `Array.scan`, `Array.mapAccum`, `Stream.scan`, `Stream.mapAccum`                           |
|  [02]   | Generate until stop           | `Array.unfold`, `Iterable.unfold`, `Stream.paginate`                                       |
|  [03]   | Prefixes, runs, windows       | `Array.span`, `Array.chop`, `Array.groupWith`, `Array.chunksOf`, `Array.window`            |
|  [04]   | Buckets, counts, splits       | `Array.groupBy`, `Array.countBy`, `Array.partition` over `Filter.tagged`, `Array.separate` |
|  [05]   | Stop at first hit or miss     | `Array.findFirst` with an `Option` mapper, `Iterable.filterMapWhile`                       |
|  [06]   | Lazy or lockstep pull         | `Iterator.zipKeyed`, `Iterator.concat`, then `.filter`, `.flatMap`, `.take`, `.toArray`    |
|  [07]   | Fixed point                   | `Iterable.unfold` until `Equal.equals`, last state by `Iterable.reduce` with `Function.SK` |

```ts
const extent = Option.makeReducer(Struct.makeCombiner({ low: Number.ReducerMin, high: Number.ReducerMax, total: Number.ReducerSum }));
type Tree<A> = Data.TaggedEnum<{ Leaf: { readonly value: A }; Node: { readonly kids: ReadonlyArray<Tree<A>> } }>;
const fold = <A, B>(algebra: { readonly Leaf: (value: A) => B; readonly Node: (kids: ReadonlyArray<B>) => B }): ((tree: Tree<A>) => B) =>
    Match.typeTags<Tree<A>, B>()({ Leaf: ({ value }) => algebra.Leaf(value), Node: ({ kids }) => algebra.Node(kids.map(fold(algebra))) });
```

- `extent.combineAll` over one `Option.some({ low, high, total })` per entry folds once, and empty input yields `None` in place of `Infinity`
- `fold` holds the recursion once, so each tree operation is an algebra of `Leaf` and `Node` arms (`fold({ Leaf: identity, Node: Number.sumAll })`)
- Trees deeper than the call stack fold with the algebra lifted into `Effect` and children through `Effect.forEach`, as the fiber holds each level

## [05]-[FAILURE]

Absence and expected failure live in the return type, one tagged error per domain holds a `reason` union, and `load` returns an `AccountError`:

```ts
class AccountError extends Schema.TaggedError<AccountError>()('AccountError', {
    reason: Schema.TaggedUnion({ NotFound: { id: Schema.String }, Frozen: {}, Throttled: { retryAfter: Schema.Duration } }),
}) {}
const Transfer = Schema.Struct({ from: Schema.NonEmptyString, to: Schema.NonEmptyString, amount: Schema.Int.check(Schema.isGreaterThan(0)) }).check(
    Schema.makeFilter(({ from, to }) => from !== to || 'self transfer'),
);
const balance = load('a').pipe(
    Effect.catchReasons('AccountError', { NotFound: () => Effect.succeed(0), Throttled: ({ retryAfter }) => Effect.delay(load('a'), retryAfter) }),
);
```

- Short-circuit -> `Result.gen`, `Option.gen`, `Effect.forEach`, and each `all` over tuples or records stop at the first failure
- Accumulate -> `Effect.validate`, `Effect.partition`, `Effect.all` with `mode: 'result'`, and decoding with `{ errors: 'all' }` keep every failure
- Recover -> exhaustive `catchReasons` removes the error, a partial record keeps it, and `catchFilter` over `Filter.reason` takes one reason
- Convert -> `Effect.tryPromise` hands `try` an `AbortSignal`, `catch` maps the throw to a `Schema.Defect()` field, `Result.try` covers sync code
- Defect -> `Effect.die` and `Effect.orDie` mark broken invariants, `Effect.catchDefect` runs at the entry point alone

## [06]-[EFFECTS]

Pure `decide` and `evolve` hold the domain, and a service, a transaction, a schedule, and a stream form the shell run once at the entry point:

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
const replay = Stream.paginate(0, (cursor: number) =>
    Effect.retry(page(cursor), Schedule.max([Schedule.exponential('10 millis').pipe(Schedule.jittered), Schedule.recurs(5)])),
).pipe(
    Stream.runForEach((command) => Ledger.use(({ handle }) => handle(command))),
    Effect.andThen(Ledger.use(({ account }) => account)),
    Effect.provide(Layer.effect(Ledger, Ledger.make)),
);
```

`decide` returns a `Result` of events, `evolve` applies one event, `page` returns commands with the next cursor as an `Option`, and `Effect.tx` reruns `handle` when another commit changes a `TxRef` it read:

| [INDEX] | [FAMILY]   | [MEMBERS]                                                  | [SELECTION]                                                    |
| :-----: | :--------- | :--------------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Define     | `fn`, `fnUntraced`                                         | Trailing `fn` pipeables get the effect and arguments           |
|  [02]   | Chain      | `map`, `as`, `flatMap`, `andThen`, `tap`, `mapEager`       | `andThen` takes values, `mapEager` maps resolved input at once |
|  [03]   | Recover    | `catchTags`, `catchReasons`, `catchFilter`, `tapCause`     | `catchFilter` keeps a typed residual, `tapCause` observes      |
|  [04]   | Resource   | `acquireRelease`, `acquireDisposable`, `forkScoped`        | Finalizers and fibers end with their `Scope`                   |
|  [05]   | Fan out    | `forEach`, `all`, `raceAll`, `timeoutOption`               | `concurrency` bounds parallelism, losers interrupt             |
|  [06]   | Transact   | `tx`, `txRetry`, `TxRef`, `TxHashMap`, `TxQueue`           | `txRetry` blocks until a value the transaction read changes    |
|  [07]   | Coordinate | `Semaphore.withPermits`, `Queue`, `PubSub`, `FiberMap.run` | `FiberMap.run` interrupts the fiber its key held               |
|  [08]   | Batch      | `Request.TaggedClass`, `RequestResolver.make`, `request`   | Concurrent requests reach one `runAll`                         |
|  [09]   | Repeat     | `max`, `min`, `jittered`, `upTo`, `during` of `Schedule`   | `max` ends with its first input to end, `min` with its last    |

## [07]-[DENSITY]

Sibling declarations collapse into one generic, table, or derivation, so a new variant adds one argument or one row:

```ts
const Page = <A extends Schema.Top>(item: A) => Schema.Struct({ items: Schema.Array(item), next: Schema.OptionFromNullOr(Schema.String) });
```

- `Table satisfies Record<keyof typeof Row.fields, number>` fails compilation when a key lacks its row, and keeps each value's literal type
- Values a rule produces come from the rule (`Array.makeBy(steps, (step) => base * ratio ** step)`), never a list of its outputs
- Per-key transforms declare a `Struct.Lambda` with `~lambda.out` reading `this['~lambda.in']`, so `Struct.map` keeps each key's type
- One schema derives `toEquivalence`, `toFormatter`, `toJsonSchemaDocument`, `toDifferJsonPatch`, `toCodecJson`, and `Arbitrary.schema`
- `Struct.makeOrder`, `Struct.makeEquivalence`, `Struct.makeCombiner`, and `Struct.evolve` lift per-key members to the whole record

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                             |
| :-----: | :------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `readonly key?: T \| undefined` under exact optional types     | `Schema.optionalKey`, or a case when absence names a state            |
|  [02]   | Discriminant field beside optional siblings it governs         | One `TaggedUnion` case per state holding its own fields               |
|  [03]   | Type, schema, and class declared for one concept               | One `Schema.Opaque` or `Schema.Class`, its instance the only type     |
|  [04]   | Alias, interface, or input record restating an owner's fields  | `Owner['field']`, `Pick<Owner, 'a' \| 'b'>`, `Owner['items'][number]` |
|  [05]   | `Raw`, `Input`, or `Patch` copy of an owner's fields           | `mapFields` with `Struct.pick`, `Struct.omit`, or `Struct.map`        |
|  [06]   | Literal union typed out beside the table it keys               | `keyof typeof Table`, `Schema.Literals(Struct.keys(Table))`           |
|  [07]   | Wrapper class around one field without an invariant            | Field's own type, or `Schema.brand` with its check                    |
|  [08]   | String compared to choose behavior                             | Literal union decoded once, a table or `match` keyed by it            |
|  [09]   | Getter returning a fresh value on a data class                 | Method, as `Equal.equals` and `Hash` read getters                     |
|  [10]   | Flag parameters, `cond ? x : (() => { … })()` arms             | Case of the input sum, or one named operation per arm                 |
|  [11]   | `switch` or `if` chain on a primitive, `Match.value` on a pair | Table `satisfies Record<A, Record<B, Row>>` read by key               |
|  [12]   | `Option.isSome(o) ? f(o.value) : b`, nested `Option.match`     | One `Option.match` over `Option.all({ a, b })`, or `Option.gen`       |

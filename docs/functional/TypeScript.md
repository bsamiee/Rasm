# [TYPESCRIPT]

Functional, expression-oriented TypeScript over `effect` under exact optional types, unchecked index access, and erasable syntax.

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
- Consumers index the owner or callee (`Order['lines'][number]`, `Parameters<typeof f>[1]`)
- Unions read as `typeof U.Type`, as no class instance is a union
- `TaggedUnion` derives `cases`, `guards`, `isAnyOf`, `match`, and `matchOrElse`, and `Schema.toTaggedUnion('kind')` derives them over another key
- `Option.none<A>()` and `HashSet.empty<A>()` type a seed's empty slots, so a fold, `Ref`, or `Stream.paginate` step infers its state unannotated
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
|  [06]   | Decoded value or its text  | Operation over the value, `flow(Schema.decodeOption(S), Option.map(f))` for text callers         |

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

- `Match.type<A>()` and `Match.fn(select)` test past the tag with nested object patterns (`Match.when({ status: { _tag: 'Placed' } }, f)`)
- `Match.withReturnType<R>()` opens tuple or literal arms, and `tagsExhaustive` or `discriminatorsExhaustive('type')` closes a union by its key
- Object patterns over `unknown` and `Predicate.isTagged` accept any name, `Match.when(Schema.is(Payment), f)` and `payment._tag === 'Card'` check it

Conditionals fitting a row take its member, `Match` joins arms of different types, and every other choice is one ternary returning each value its test decides, a guard around its whole `??` chain:

| [INDEX] | [NATIVE]                                   | [EXPRESSION]                                                                               |
| :-----: | :----------------------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | `a > b ? a : b`, range clamps              | `Number.max`, `Number.clamp`, `Order.max(order)`, `Order.clamp(order)`                     |
|  [02]   | `xs.length === 0 ? z : f(xs)`              | `Array.match({ onEmpty, onNonEmpty })`, its arm typed non-empty                            |
|  [03]   | `x === undefined ? z : f(x)`               | `UndefinedOr.match`, `owner.f?.(x) ?? z`, or `Option.fromNullishOr` once a filter follows  |
|  [04]   | `x === undefined ? [] : [x]` or `{ x }`    | Spread `Array.fromNullishOr(x)`, `Struct.pick(owner, ['x'])`, or `Record.getSomes({ x })`  |
|  [05]   | `test(x) ? Option.some(x) : Option.none()` | `Option.liftPredicate(x, test)`, a ternary where the test takes no `x`                     |
|  [06]   | `x === y ? Option.none() : Option.some(x)` | `Option.liftPredicate(x, (v) => v !== y)`                                                  |
|  [07]   | `switch` on a literal, flag naming a mode  | Module-level table keyed by the case, `keyof typeof Table` its union, nested for key pairs |
|  [08]   | Literal or flag tested at a second site    | One row per case holding what each site reads (`const { a, b } = Table[key]`)              |
|  [09]   | Effect run or refused on a test            | `test ? run : Effect.void`, `Effect.when` for an effect test, `Effect.filterOrFail`        |

## [04]-[ITERATION]

Each loop shape has one member that threads its state or ends it:

| [INDEX] | [SHAPE]                       | [MEMBER]                                                                                              |
| :-----: | :---------------------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | Running value, threaded state | `Array.scan`, `Array.mapAccum`, `Stream.scan`, `Stream.mapAccum`                                      |
|  [02]   | Generate to stop, fixed point | `Array.unfold`, `Stream.paginate`, `Iterable.unfold` until `Equal.equals`                             |
|  [03]   | Prefixes, runs, windows       | `Array.span`, `Array.chop`, `Array.groupWith`, `Array.chunksOf`, `Array.window`                       |
|  [04]   | Buckets, counts, splits       | `Array.groupBy`, `Array.countBy`, one `Array.partition` to a `Result` per item, passes first          |
|  [05]   | Stop at first hit or miss     | `Array.findFirst` with an `Option` mapper over thunks or `Iterable.makeBy`, `Iterable.filterMapWhile` |
|  [06]   | Lazy, lockstep, or host pull  | `Iterator.from`, `concat`, `zipKeyed` off browsers, then `.filter`, `.flatMap`, `.take`, `.toArray`   |
|  [07]   | Plain test, then projection   | `xs.values().filter(test).map(project).toArray()`, or `flatMap` to `[]` for zero or more items        |
|  [08]   | Rule returning `Result`       | `Array.filterMap` over a `Filter` or `Result` step (`fromPredicateOption`, `Result.liftPredicate`)    |
|  [09]   | One append per event          | `Chunk.append`, read once by `Chunk.toReadonlyArray`, as an array append copies the list              |
|  [10]   | Tokens of delimited text      | `text.replaceAll(Item, rewrite)` or `matchAll`, one pattern matching an item with its escapes         |
|  [11]   | Effect per element            | `Effect.forEach`, `Stream.mapEffect`, each with `concurrency`                                         |
|  [12]   | Effect until a condition      | `Effect.repeat` with `until` or a `Schedule`                                                          |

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
|  [09]   | Register   | `MutableHashSet`, `MutableHashMap` made in `make`          | Set of attached host listener keys, map of their handles       |

## [07]-[DENSITY]

Siblings differing in one part collapse into one generic, sum with payloads, keyed table, or mapped or indexed type, so a variant adds one row:

```ts
const Formats = { number: Schema.NumberFromString, instant: Schema.DateTimeUtcFromString, span: Schema.DurationFromString };
const parse = <K extends keyof typeof Formats>(raw: string, format: K) => Schema.decodeUnknownResult(Formats[format])(raw);
```

- `(typeof Formats)[K]` types a result by its row, `as const satisfies Record<keyof typeof Row.fields, number>` fails to compile when a key lacks one
- Arms sharing a body become rows of what differs (value, step, function in place of a flag), and `Record.map` makes each row a handler or field
- Rows with nothing to add hold a no-op (`Function.identity`, `Function.constant({})`, `Function.constant(Effect.void)`) in place of an absent key
- Callers pass a row's key alone, and the callee reads each value the key decides (`parse(raw, 'span')` reads `Formats.span`)
- Values a rule produces come from the rule (`Array.makeBy(steps, (step) => base * ratio ** step)`), never a list of its outputs
- Initial states come from the reducer over an empty state and an opening action (`reduce(empty, Action.Opened(props))`)
- Module-level schemas compile once and derive `toEquivalence`, `toFormatter`, `toJsonSchemaDocument`, `toCodecJson`, and `Arbitrary.schema`
- `Struct.makeOrder`, `Struct.makeCombiner`, and `Struct.evolve` lift per-key members to a record, and `Struct.Lambda` types keys of `Struct.map`
- `Struct.Record(keys, x)`, `Record.map`, `mapEntries` keep literal keys, `Record.filter`, `filterMap`, `getSomes`, `fromEntries` widen to `string`

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                               |
| :-----: | :------------------------------------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `readonly key?: T \| undefined` on a data record               | `Schema.optionalKey`, while option records accept forwarded `undefined` |
|  [02]   | Flag or discriminant beside fields it restates or governs      | One `TaggedUnion` case per state, or a test on the value it restates    |
|  [03]   | Alias of a named type, class beside a schema or around a field | Named type at its use, one `Schema.Opaque`, or a `Newtype` for an id    |
|  [04]   | `Raw` or `Patch` copy of an owner, fields copied one by one    | `mapFields` on schemas, `Struct.pick`, rest, or `{ ...owner, key }`     |
|  [05]   | String compared, split, or reparsed to choose behavior         | Owner's union, `Schema.TemplateLiteralParser`, `exec` named groups      |
|  [06]   | Getter returning a fresh value on a data class                 | Method, or `Schema.extendTo` field, as `Equal` and `Hash` read getters  |
|  [07]   | `Option.isSome(o) ? f(o.value) : b`, nested `Option.match`     | One `Option.match` over `Option.all({ a, b })`, or `Option.gen`         |
|  [08]   | Readiness flag or `Deferred` tested in every handler           | Opening step run to its result before the loop starts                   |
|  [09]   | `find`, `indexOf`, `includes` per item, `Schema.Literals` test | `ReadonlyMap` or `ReadonlySet`, `Array.difference`, `Function.memoize`  |
|  [10]   | Matcher, `Schema.is`, `decode*`, `RegExp`, or set per call     | Bind at module or init scope, per-call values as `Match.fn` arguments   |
|  [11]   | `Option` match with `Function.constVoid` in `void` callbacks   | Pure fold reported once at boundary, or predicate on shared adapter     |
|  [12]   | `Option.filter(o, () => flag)`, predicate ignoring its input   | Ternary on the flag (`flag ? o : Option.none()`)                        |
|  [13]   | Case without fields or constant built again per arm or call    | One module value read by every arm                                      |
|  [14]   | Field computed for every caller and dropped by one             | Operation without the field, callers needing it composing its step      |

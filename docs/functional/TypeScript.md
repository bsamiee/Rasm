# [TYPESCRIPT]

Functional TypeScript over `effect` under exact optional types, unchecked index access, and erasable syntax.

## [01]-[SHAPES]

One declaration owns each concept, holding its type, codec, constructors, optics, and operations as data-last statics under one name:

```ts
type Quantity = Brand.Branded<number, 'Quantity'>;
const Quantity = Brand.check<Quantity>(Schema.isInt(), Schema.isGreaterThan(0));
interface Cents extends Newtype.Newtype<'Cents', number> {}
const Cents = Newtype.makeIso<Cents>();
const Status = Schema.TaggedUnion({ Draft: {}, Placed: { at: Schema.DateTimeUtc }, Cancelled: { reason: Schema.NonEmptyString } });
type Status = typeof Status.Type;
class Line extends Schema.Opaque<Line, { readonly Line: unique symbol }>()(Schema.Struct({ sku: Schema.NonEmptyString.pipe(Schema.brand('Sku')), quantity: Schema.Int.pipe(Schema.fromBrand('Quantity', Quantity)), price: Schema.Int })) {}
class Order extends Schema.Opaque<Order, { readonly Order: unique symbol }>()(Schema.Struct({ lines: Schema.NonEmptyArray(Line), status: Status, note: Schema.optionalKey(Schema.String) })) {
    static readonly Patch = Schema.Struct(Struct.map(Order.fields, Schema.optionalKey));
    static readonly status = Optic.id<Order>().key('status');
    static readonly reason = Order.status.tag('Cancelled').key('reason');
    static readonly total = (order: Order): Cents => Newtype.makeReducer<Cents>(Number.ReducerSum).combineAll(order.lines.map((line) => Cents.set(line.quantity * line.price)));
    static readonly place: { (at: DateTime.Utc): (order: Order) => Order; (order: Order, at: DateTime.Utc): Order } = Function.dual(2, (order: Order, at: DateTime.Utc) => Order.status.replace(Status.cases.Placed.make({ at }), order));
}
```

- `Schema.Opaque` stays structural until its brand argument holds a `unique symbol` key, then only `make` and decoders produce `Line`
- `Optic` paths cross keys, `.tag` cases, and `.forEach` over arrays, and `replace` copies the path alone, sharing untouched branches
- Unions take `typeof X.Type`, as a class instance type cannot be a union, and `Schema.toTaggedUnion('kind')` derives `match` on another key

## [02]-[FUNCTIONS]

Signatures take the subject first and one options record last, return a total value, and serve `pipe` and direct calls from one body:

```ts
const round = Function.dual<(digits: number) => (value: number) => number, (value: number, digits: number) => number>(2, (value, digits) => Math.round(value * 10 ** digits) / 10 ** digits);
const settle = flow(Order.total, Cents.get, round(2));
type Formats = { readonly json: unknown; readonly text: string; readonly bytes: Uint8Array };
const readers: { readonly [K in keyof Formats]: (raw: Uint8Array) => Formats[K] } = { json: (raw) => JSON.parse(new TextDecoder().decode(raw)), text: (raw) => new TextDecoder().decode(raw), bytes: Function.identity };
const read = <K extends keyof Formats>(raw: Uint8Array, format: K): Formats[K] => readers[format](raw);
const choose = <const K extends string>(raw: string, { keys, fallback }: { readonly keys: ReadonlyArray<K>; readonly fallback: NoInfer<K> }): K => Array.findFirst(keys, (key) => key === raw).pipe(Option.getOrElse(() => fallback));
type Covariant<F extends HKT.TypeLambda> = { readonly map: <A, B>(f: (a: A) => B) => <In, Out2, Out1>(self: HKT.Kind<F, In, Out2, Out1, A>) => HKT.Kind<F, In, Out2, Out1, B> };
const withTax = <F extends HKT.TypeLambda>(F: Covariant<F>) => F.map((price: number) => price * 1.2);
const taxed = [withTax<Option.OptionTypeLambda>({ map: Option.map }), withTax<Effect.EffectTypeLambda>({ map: Effect.map })] as const;
```

| [INDEX] | [INPUTS]                   | [SHAPE]                                                                                              |
| :-----: | :------------------------- | :--------------------------------------------------------------------------------------------------- |
|  [01]   | Subject and one argument   | `Function.dual<DataLast, DataFirst>(2, body)`, or a predicate over `args` for an optional last input |
|  [02]   | Subject and further inputs | One destructured record with defaults in the pattern, as same-typed positions swap                   |
|  [03]   | Input kind chosen by a key | Generic `K extends keyof Table` over a mapped-type table, in place of overloads                      |
|  [04]   | Test that narrows          | `Refinement` joined by `Predicate.and`, `Predicate.compose`, `Predicate.Struct`                      |
|  [05]   | Same body across carriers  | `HKT.TypeLambda` parameter with `HKT.Kind` in the signature                                          |
|  [06]   | Generic container type     | `in` and `out` on its type parameters, checked against each use                                      |

## [03]-[BRANCHING]

Branches are values closed by type: a case match, a compiled matcher over predicate patterns, a filter, or a table, over `payments` holding `Payment` values:

```ts
const Rates = { visa: 0.029, amex: 0.035 } as const;
const Payment = Schema.TaggedUnion({ Card: { network: Schema.Literals(Struct.keys(Rates)), amount: Schema.Finite }, Transfer: { iban: Schema.String, amount: Schema.Finite }, Credit: { amount: Schema.Finite } });
type Payment = typeof Payment.Type;
const fee = Payment.match({ Card: ({ network, amount }) => amount * Rates[network], Transfer: () => 0.25, Credit: () => 0 });
const review = Match.type<Payment>().pipe(
    Match.when({ _tag: 'Card', amount: Number.isGreaterThan(10_000) }, () => 'manual' as const),
    Match.whenOr({ _tag: 'Transfer' }, { _tag: 'Credit', amount: Number.isLessThan(0) }, () => 'hold' as const),
    Match.orElse(() => 'auto' as const),
);
const [amounts, others] = Array.partition(payments, Filter.map(Filter.tagged<Payment>()('Card'), Struct.get('amount')));
```

- `Filter.tagged<Payment>()` fixes the input type, so `partition` splits amounts from the `Exclude` residual in one typed pass
- Native forms stay final where no domain state decides: `??` on a foreign nullable, a ternary between plain values, `test ? effect : Effect.void`

## [04]-[ITERATION]

Each loop shape has one member naming it, threading state or stopping early without a mutable cell, over `entries` holding `{ amount }` records and `balances` numbers:

| [INDEX] | [SHAPE]                         | [MEMBER]                                                                                   |
| :-----: | :------------------------------ | :----------------------------------------------------------------------------------------- |
|  [01]   | Running value, threaded state   | `Array.scan`, `Array.mapAccum`, `Stream.scan`, `Stream.mapAccum`                           |
|  [02]   | Generate until stop             | `Array.unfold`, `Iterable.unfold`, `Stream.paginate`                                       |
|  [03]   | Prefix per step, adjacent runs  | `Array.chop`, `Array.span`, `Array.splitWhere`, `Array.groupWith`                          |
|  [04]   | Fixed groups, sliding neighbors | `Array.chunksOf`, `Array.window` typed as `TupleOf<N, A>`                                  |
|  [05]   | Buckets, counts, splits         | `Array.groupBy`, `Array.countBy`, `Array.partition`, `Array.separate`                      |
|  [06]   | Stop at first hit or miss       | `Array.findFirst` with an `Option` mapper, `Iterable.filterMapWhile`                       |
|  [07]   | Lazy or lockstep pull           | `Iterator.zipKeyed`, `Iterator.concat`, then `.filter`, `.flatMap`, `.take`, `.toArray`    |
|  [08]   | Fixed point                     | `Iterable.unfold` until `Equal.equals`, last state by `Iterable.reduce` with `Function.SK` |

```ts
const extent = Option.makeReducer(Struct.makeCombiner({ low: Number.ReducerMin, high: Number.ReducerMax, total: Number.ReducerSum })).combineAll(entries.map(({ amount }) => Option.some({ low: amount, high: amount, total: amount })));
const [closing, overdrawn] = Array.mapAccum(entries, 0, (balance, { amount }) => [balance + amount, balance + amount < 0]);
const deltas = Array.window(balances, 2).map(Function.tupled((before, after) => after - before));
type Tree<A> = Data.TaggedEnum<{ Leaf: { readonly value: A }; Node: { readonly kids: ReadonlyArray<Tree<A>> } }>;
type Algebra<A, B> = { readonly Leaf: (value: A) => B; readonly Node: (kids: ReadonlyArray<B>) => B };
const fold = <A, B>(algebra: Algebra<A, B>): ((tree: Tree<A>) => B) => Match.typeTags<Tree<A>, B>()({ Leaf: ({ value }) => algebra.Leaf(value), Node: ({ kids }) => algebra.Node(kids.map(fold(algebra))) });
const foldEffect = <A, B>(algebra: Algebra<A, B>): ((tree: Tree<A>) => Effect.Effect<B>) => Match.typeTags<Tree<A>, Effect.Effect<B>>()({ Leaf: ({ value }) => Effect.succeed(algebra.Leaf(value)), Node: ({ kids }) => Effect.map(Effect.forEach(kids, foldEffect(algebra)), algebra.Node) });
```

- `Option.makeReducer` folds empty input to `None` in place of `Infinity`, and `foldEffect` is stack-safe as the fiber run loop trampolines

## [05]-[FAILURE]

Absence and expected failure live in the return type, one tagged error per domain holds a `reason` union, and `load` returns `Effect<number, AccountError>`:

```ts
class AccountError extends Schema.TaggedError<AccountError, { readonly AccountError: unique symbol }>()('AccountError', { reason: Schema.TaggedUnion({ NotFound: { id: Schema.String }, Frozen: { until: Schema.DateTimeUtc }, Throttled: { retryAfter: Schema.Duration } }) }) {}
const Transfer = Schema.Struct({ from: Schema.NonEmptyString, to: Schema.NonEmptyString, amount: Schema.Int.check(Schema.isGreaterThan(0)) }).check(Schema.makeFilter(({ from, to }) => from !== to || 'self transfer'));
const planned = (raw: unknown, limit: number) => Schema.decodeUnknownResult(Transfer, { errors: 'all' })(raw).pipe(Result.filterOrFail(Predicate.Struct({ amount: Number.isLessThanOrEqualTo(limit) }), ({ amount }) => `over limit by ${amount - limit}`));
const balance = load('a').pipe(Effect.catchReasons('AccountError', { NotFound: () => Effect.succeed(0), Throttled: ({ retryAfter }) => Effect.delay(load('a'), retryAfter) }));
```

- Short-circuit -> `Result.gen`, `Option.gen`, `Effect.forEach`, and each `all` over tuples or records stop at the first failure
- Accumulate -> `Effect.validate`, `Effect.partition`, `Effect.all` with `mode: 'result'`, and decoding with `{ errors: 'all' }` keep every failure
- Recover -> exhaustive `catchReasons` removes the error, a partial record keeps it, and `catchFilter` over `Filter.reason` takes one reason
- Convert -> `Effect.tryPromise` passes an `AbortSignal` to `try`, `catch` maps the throw to a `Schema.Defect()` field, `Result.try` covers sync code
- Defect -> `Effect.die` and `Effect.orDie` mark broken invariants, `Effect.catchDefect` runs at the entry point alone

## [06]-[EFFECTS]

Pure `decide` and `evolve` hold the domain, and a service, a transaction, a schedule, and a stream form the shell run once at the entry point:

```ts
const evolve = (account: Account, event: Event): Account => ({ balance: account.balance + Event.$match(event, { Deposited: ({ amount }) => amount, Withdrew: ({ amount }) => -amount }) });
const decide = (account: Account): ((command: Command) => Result.Result<ReadonlyArray<Event>, Overdraft>) =>
    Command.$match({ Deposit: ({ amount }) => Result.succeed([Event.Deposited({ amount })]), Withdraw: ({ amount }) => Result.liftPredicate(account.balance, Number.isGreaterThanOrEqualTo(amount), (balance) => new Overdraft({ short: amount - balance })).pipe(Result.map(() => [Event.Withdrew({ amount })])) });
class Ledger extends Context.Service<Ledger>()('Ledger', {
    make: Effect.map(TxRef.make<Account>({ balance: 0 }), (state) => ({
        handle: Effect.fn('Ledger.handle')(function* (command: Command) {
            const events = yield* Effect.fromResult(decide(yield* TxRef.get(state))(command));
            yield* TxRef.update(state, (account) => Array.reduce(events, account, evolve));
            return events;
        }, Effect.tx),
    })),
}) {}
const replay = Stream.paginate(0, (cursor: number) => Effect.retry(page(cursor), Schedule.max([Schedule.exponential('10 millis').pipe(Schedule.jittered), Schedule.recurs(5), Schedule.during('30 seconds')]))).pipe(
    Stream.mapEffect((command) => Ledger.use(({ handle }) => handle(command)), { concurrency: 4 }),
    Stream.flattenIterable,
    Stream.runFold(() => ({ balance: 0 }), evolve),
    Effect.provide(Layer.effect(Ledger, Ledger.make)),
);
```

`Account` holds `balance`, `Event` and `Command` are `Data.taggedEnum` sums, `page` returns commands with the next cursor as an `Option`, and `Effect.tx` reruns `handle` when another transaction commits to a `TxRef` it read:

| [INDEX] | [FAMILY]   | [MEMBERS]                                                  | [SELECTION]                                                    |
| :-----: | :--------- | :--------------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Define     | `fn`, `fnUntraced`, `tx`                                   | Trailing `fn` pipeables get the effect and arguments           |
|  [02]   | Chain      | `map`, `as`, `flatMap`, `andThen`, `tap`, `mapEager`       | `andThen` takes values, `mapEager` maps resolved input at once |
|  [03]   | Guard      | `filterOrFail`, `filterMapOrFail`, `when`                  | `filterMapOrFail` takes a `Filter`, `when` an effect           |
|  [04]   | Recover    | `catchTags`, `catchReasons`, `catchFilter`, `tapCause`     | `catchFilter` keeps a typed residual, `tapCause` observes      |
|  [05]   | Resource   | `acquireRelease`, `acquireDisposable`, `forkScoped`        | Finalizers and fibers end with their `Scope`                   |
|  [06]   | Fan out    | `forEach`, `all`, `raceAll`, `timeoutOption`               | `concurrency` bounds parallelism, losers interrupt             |
|  [07]   | Coordinate | `Semaphore.withPermits`, `Queue`, `PubSub`, `FiberMap.run` | `FiberMap.run` interrupts the fiber its key held               |
|  [08]   | Batch      | `Request.TaggedClass`, `RequestResolver.make`, `request`   | Concurrent requests reach one `runAll`                         |
|  [09]   | Repeat     | `max`, `min`, `jittered`, `upTo`, `during` of `Schedule`   | `max` ends with its first input to end, `min` with its last    |

## [07]-[DENSITY]

Repeated declarations become one table and one derivation over it, so a new row adds its schema field, header cell, and handler:

```ts
const Columns = { sku: { schema: Schema.NonEmptyString, width: 12 }, quantity: { schema: Schema.Int, width: 6 }, price: { schema: Schema.Finite, width: 10 } } as const;
interface SchemaOf extends Struct.Lambda {
    <A extends { readonly schema: Schema.Top }>(self: A): A['schema'];
    readonly '~lambda.out': this['~lambda.in'] extends { readonly schema: infer S } ? S : never;
}
const Row = Schema.Struct(Struct.map(Columns, Struct.lambda<SchemaOf>(Struct.get('schema'))));
const header = Record.collect(Columns, (key, { width }) => key.padEnd(width)).join('');
type Handlers = { readonly [K in keyof typeof Row.Type as `on${Capitalize<K>}`]: (value: (typeof Row.Type)[K]) => Effect.Effect<void> };
```

- `Struct.map` with a `Struct.Lambda` keeps each key's own output type, where `Record.map` widens every value to one union
- One schema derives `toEquivalence`, `toFormatter`, `toJsonSchemaDocument`, `toDifferJsonPatch`, `toCodecJson`, and `Arbitrary.schema`
- `Struct.makeOrder`, `Struct.makeReducer`, and `Struct.evolve` lift per-key orders, reducers, and updates to the whole record
- `Codegen.Module.addSchemas` prints schema modules from `SchemaRepresentation` values, as Node type stripping rejects decorators

## [08]-[SMELLS]

Each smell beside its rebuild:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                             |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `readonly key?: T \| undefined` under exact optional types       | `Schema.optionalKey`, or a case when absence names a state            |
|  [02]   | Discriminant field beside optional siblings it governs           | One `TaggedUnion` case per state holding its own fields               |
|  [03]   | Flag parameters, `cond ? x : (() => { … })()` arms               | Case of the input sum, or one named operation per arm                 |
|  [04]   | `switch` or `if` chain on a primitive, `Match.value` on a pair   | Table `satisfies Record<A, Record<B, Row>>` read by key               |
|  [05]   | Early returns, `Effect.when(fail, Effect.succeed(test))` chains  | Checks in the schema, `Result.filterOrFail`, `Effect.filterOrFail`    |
|  [06]   | `test ? Option.some(x) : Option.none()`, `test(x) ? [f(x)] : []` | `Option.liftPredicate(x, test)`, `Array.filterMap` over `Filter.map`  |
|  [07]   | `Option.isSome(o) ? f(o.value) : b`, nested `Option.match`       | One `Option.match` over `Option.all({ a, b })`, or `Option.gen`       |
|  [08]   | `Option.match` with `onNone: constVoid` around one call          | `if` in a host callback, `test ? effect : Effect.void` in an effect   |
|  [09]   | `x === undefined ? undefined : f(x)` per foreign field           | `UndefinedOr.map(x, f)`, `Struct.map` with a `Struct.Lambda`          |
|  [10]   | Union parameter `number \| number[] \| fn` branched inside       | Function parameter alone, callers pass `Function.constant(n)`         |
|  [11]   | Parallel arrays read by one index, repeated `xs[i] ?? 0`         | `Iterator.zipKeyed`, a `Schema.Tuple` decoded once for fixed arity    |
|  [12]   | Mutation in `forEach` or `reduce`, `push` inside `catch`         | `Struct.makeReducer`, `Array.mapAccum`, `Effect.partition`            |
|  [13]   | `try`, `catch`, or `await` inside effect code                    | `Effect.tryPromise` or `Result.try` once at the foreign call          |
|  [14]   | `Schema.is(E)(error) ? a : b` in `mapError`, `new Error(…)`      | `Schema.TaggedError` with a `reason` union, `catchReasons`            |
|  [15]   | `Parameters<typeof f>[0]` naming an input record                 | Schema or interface owning the record, `f` typed against it           |
|  [16]   | Near-identical declarations or overloads differing in one key    | One table and one `Struct.map`, mapped type, or generic over its keys |

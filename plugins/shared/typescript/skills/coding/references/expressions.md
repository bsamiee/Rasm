# [EXPRESSIONS]

## [01]-[PIPELINES_AND_COMPOSITION]

`pipe` transforms a value and `flow` composes functions, while `Function.dual` serves both positions from one body:

```ts
import { Array, Function, Number, String, flow } from 'effect';

const tags = flow(String.split(','), Array.map(String.trim), Array.filter(String.isNonEmpty), Array.dedupe);

const share = Function.dual<(rate: number) => (total: number) => number, (total: number, rate: number) => number>(2, (total, rate) =>
    Number.round(total * rate, 2),
);
const commission = flow(Number.sumAll, share(0.15));
```

- `flow` opens on a step with a fixed input type (`String.split(',')`), as an opening `Array.map` widens its input to `any`
- Subjects come first and one destructured options record last, with defaults in its pattern, as same-typed positions swap unnoticed
- `Function.dual(isDataFirst, body)` reads `arguments` where an optional tail makes arity ambiguous
- Data-last members partially apply in place of a lambda (`Array.map(f)`, `Record.get(key)`, `Struct.get('id')`)

## [02]-[PATTERN_MATCHING]

Matchers bind once at module or init scope, outside loops, recursion, and callbacks, taking conditions past the tag before exhaustive cases:

```ts
import { Match, Number, Schema, Struct } from 'effect';

const Rates = { visa: 0.029, amex: 0.035 };
const Payment = Schema.TaggedUnion({
    Card: { network: Schema.Literals(Struct.keys(Rates)), amount: Schema.Finite },
    Transfer: { amount: Schema.Finite },
});
const fee = Match.type<typeof Payment.Type>().pipe(
    Match.when({ amount: Number.isLessThan(0) }, () => 0),
    Match.tagsExhaustive({ Card: ({ amount, network }) => amount * Rates[network], Transfer: () => 0.25 }),
);
```

- Tags alone take the union's own `match` or `$match`, `Match.typeTags<T>()` for a union without one, and `Match.valueTags(x, cases)` inline
- `Match.discriminatorsExhaustive('kind')` closes unions keyed by another property, `Match.literalsExhaustive` literal unions
- `Match.fn((order, weight) => order.kind)` matches a projection and forwards every argument to its arms after the matched value
- `Match.withReturnType<A>()` right after the opener holds each arm to one type
- `Match.whenFilter` narrows by a `Filter` and leaves its input unmatched in the type, so its matcher closes with `orElse`, `option`, or `result`
- `Match.whenOr`, `whenAnd`, `not`, and `tagStartsWith` join patterns inside one arm

## [03]-[FILTERS_AND_PREDICATES]

`Filter` narrows, tests, and maps in one value returning `Result`, so one pass over a collection takes the whole rule:

```ts
import { Array, Data, Filter, Struct, pipe } from 'effect';

type Entry = Data.TaggedEnum<{ Task: { priority: number; label: string }; Note: { body: string } }>;

const urgent = pipe(
    Filter.tagged<Entry>()('Task'),
    Filter.compose(Filter.fromPredicate(({ priority }) => priority >= 8)),
    Filter.map(Struct.get('label')),
);
const labels = (entries: ReadonlyArray<Entry>) => Array.filterMap(entries, urgent);
```

- `Array.partition` and `Effect.catchFilter` take the same filter
- `Filter.fromPredicateOption` lifts an `Option` mapper, and `Result.fromNullishOr(Function.constVoid)` drops nullish items in `Array.filterMap`
- `Record.getSomes({ a, b })` omits `None` fields for exact-optional spreads, and `Array.ensure` wraps single values and preserves arrays
- `Filter.compose` keeps each step's failure, `composePassthrough` fails with the original input
- `Filter.zip`, `andLeft`, and `andRight` join filters over one input, and `Filter.or` tries the next once one fails
- `Filter.makeEffect` tests by an effect, and `toOption`, `toResult`, and `toPredicate` convert a filter for other callers
- Refinements join by `Predicate.and`, `or`, `compose`, and `Predicate.Struct`, `mapInput` testing a projection
- Unknown values narrow by `Predicate.isTagged`, `hasProperty`, and `isObject`

## [04]-[DISPATCH_AND_RULE_TABLES]

Static choices are rows a key reads, and ordered rules are rows the first match ends:

```ts
import { Array, Option, Schema, Struct } from 'effect';

const Quotas = { free: { projects: 3, rate: 60 }, pro: { projects: 50, rate: 600 }, enterprise: { projects: 500, rate: 6000 } };
const Tier = Schema.Literals(Struct.keys(Quotas));

const Bands = [
    { below: 1, label: 'empty' },
    { below: 10, label: 'small' },
    { below: 100, label: 'medium' },
] as const;
const band = (count: number) =>
    Option.match(
        Array.findFirst(Bands, ({ below }) => count < below),
        { onNone: () => 'large' as const, onSome: Struct.get('label') },
    );
```

- Tables own their key union (`keyof typeof Quotas`), and `Tier` decodes a raw string into one
- Choices over a pair nest `Record<A, Record<B, Row>>`, read by both keys

## [05]-[EFFECT_FUNCTIONS_AND_ITERATION]

Effectful functions are generators with their pipeline as trailing arguments, each receiving the effect and the call's arguments:

```ts
import { Clock, Effect } from 'effect';

const load = Effect.fn('Catalog.load')(
    function* (id: string) {
        const started = yield* Clock.currentTimeMillis;
        yield* Effect.logDebug('loading');
        return { id, started };
    },
    (effect, id) => Effect.annotateLogs(effect, { id }),
    Effect.scoped,
);
```

- `Effect.fn('Service.operation')` adds a span and stack frames to public operations, `Effect.fnUntraced` serves inner helpers
- `Effect.fnUntracedEager` runs yielded synchronous steps at the call and defers from the first asynchronous one

Each loop shape has one member that threads its state or ends it:

| [INDEX] | [SHAPE]                       | [MEMBER]                                                                    |
| :-----: | :---------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Running value, threaded state | `Array.scan`, `Array.mapAccum`, `Stream.scan`, `Stream.mapAccum`            |
|  [02]   | Generate until stop           | `Array.unfold`, `Iterable.unfold`, `Stream.paginate` for effectful pages    |
|  [03]   | Prefixes, runs, windows       | `Array.span`, `groupWith`, `chunksOf`, `window`, `Array.chop`               |
|  [04]   | Buckets, counts, splits       | `Array.groupBy`, `countBy`, `partition`, `separate`                         |
|  [05]   | Stop at first hit or miss     | `Array.findFirst` with an `Option` mapper, `Iterable.filterMapWhile`        |
|  [06]   | Lazy or lockstep pull         | `Iterator.zipKeyed`, `Iterator.concat`, then `.filter`, `.take`, `.toArray` |
|  [07]   | Effect per element            | `Effect.forEach`, `Stream.mapEffect`, each with `concurrency`               |
|  [08]   | Effect until a condition      | `Effect.repeat` with `until` or a `Schedule`                                |

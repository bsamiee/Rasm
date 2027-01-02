# [DATA]

## [01]-[TRANSITIONS_AND_COLLECTIONS]

State transitions take their inputs first and return `(state) => next`, the shape `pipe`, `Ref.update`, and `SubscriptionRef.update` apply:

```ts
import { HashMap, HashSet, Option, flow } from 'effect';

const recordRead = (key: string, source: string) =>
    HashMap.modifyAt(key, flow(Option.match({ onNone: () => HashSet.make(source), onSome: HashSet.add(source) }), Option.some));
```

`HashMap.modifyAt` inserts, updates, or deletes in one lookup, its function mapping the held `Option` to the stored one:
- `HashMap` and `HashSet` keys compare by content, so records, tuples, and tagged cases are keys as they are
- `Equal.byReferenceUnsafe` marks one host handle or syntax node for identity comparison, `Equal.byReference` a proxy of it
- `HashMap.mutate` batches updates over one transient copy
- `Record.fromIterableBy(rows, Struct.get('id'))` indexes rows by string key once, `Map.groupBy` groups by any key
- `Chunk` appends and concatenates without copying, where arrays respread at each step
- Transitions with a result return `[result, next]` for `Ref.modify`
- `Function.memoize` caches per immutable object reference in a `WeakMap`

## [02]-[OPTICS]

`Optic` paths compose once through keys, union cases, and elements, and a write copies that path alone:

```ts
import { Optic, Schema } from 'effect';

class Basket extends Schema.Opaque<Basket>()(
    Schema.Struct({
        lines: Schema.Array(Schema.Struct({ sku: Schema.NonEmptyString, price: Schema.Finite })),
        status: Schema.TaggedUnion({ Open: {}, Cancelled: { reason: Schema.NonEmptyString } }),
        note: Schema.optionalKey(Schema.String),
    }),
) {
    static readonly reason = Optic.id<Basket>().key('status').tag('Cancelled').key('reason');
    static readonly prices = Optic.id<Basket>()
        .key('lines')
        .forEach((line) => line.key('price'));
    static readonly note = Optic.id<Basket>().optionalKey('note');
}
const discount = (rate: number) => Optic.modifyAll(Basket.prices, (price) => price * (1 - rate));
const unnoted = Optic.replace(Basket.note, undefined);
```

- `Optic.replace` and `modify` return the input unchanged where a path misses, `getResult` and `replaceResult` return that miss as a failure
- `.optionalKey` deletes its key on `undefined`, and `.at` focuses a key or index that can be missing
- `.forEach` runs over `ReadonlyArray` fields, as a non-empty field refuses the shorter replacement its type allows
- `.check` and `.refine` narrow a focus, and `.compose` joins `Optic.some()`, `success()`, `failure()`, `entries()`, or a `Newtype.makeIso`
- `Schema.Class` instances write through `Schema.toIso(Class)`, which rebuilds them, as copying one by key throws
- `Struct.evolve` and `Struct.assign` cover flat records

## [03]-[ORDER_EQUIVALENCE_AND_REDUCERS]

Comparison, equality, and folding derive per key from instances of each field:

```ts
import { Array, Number, Option, Order, Schema, Struct } from 'effect';

const Priority = Schema.Literals(['low', 'normal', 'high']);
const byPriority = Order.mapInput(Number.Order, (value: typeof Priority.Type) => Priority.literals.indexOf(value));
const urgentFirst = Order.Struct({ priority: Order.flip(byPriority), rank: Number.Order });

const extent = Option.makeReducer(Struct.makeCombiner({ low: Number.ReducerMin, high: Number.ReducerMax, total: Number.ReducerSum }));
const summarize = (values: ReadonlyArray<number>) =>
    extent.combineAll(Array.map(values, (value) => Option.some({ low: value, high: value, total: value })));
```

- Digests hash entries sorted by key (`Array.sort(Record.toEntries(row), Order.mapInput(String.Order, ([key]) => key))`), as keys keep insertion order
- `Option.makeReducer` gives a combiner an empty value, so empty input yields `None` in place of `Infinity` bounds
- `Order.max(order)`, `Order.min(order)`, and `Order.clamp(order)` pick by any order, and `Array.sortWith` sorts by a projection
- `Schema.toEquivalence`, `Struct.makeEquivalence`, and `Equivalence.mapInput` supply `Array.dedupeWith`, `containsWith`, and `differenceWith`
- `Record.makeReducerUnion(combiner)` merges records key by key, and `Array.getReadonlyReducerConcat()` concatenates
- `Combiner.make` and `Reducer.make` wrap a rule of the domain

## [04]-[DOMAIN_VALUES]

Value modules hold quantities whose arithmetic, units, or printing a raw number or string loses:

| [INDEX] | [DOMAIN]           | [MODULE]                | [OPERATIONS]                                               |
| :-----: | :----------------- | :---------------------- | :--------------------------------------------------------- |
|  [01]   | Decimal arithmetic | `BigDecimal`            | Exact base-10 arithmetic, scale, rounding                  |
|  [02]   | Exact ratios       | `Rational`              | Reduced `bigint` fractions, `toBigDecimal` at display      |
|  [03]   | Binary buffers     | `Bytes`                 | `concat`, content `Equivalence` and `Order`                |
|  [04]   | Storage capacities | `ByteSize`              | SI and IEC constructors, `fromString`, `format`            |
|  [05]   | Durations, time    | `Duration`, `DateTime`  | Arithmetic, zones, clamping                                |
|  [06]   | Version ranges     | `SemVer`, `SemVerRange` | `parse`, `matches`, `maxSatisfying`                        |
|  [07]   | Secrets            | `Redacted`              | Prints redacted, `Redacted.value` at the final client call |

## [05]-[DIFFS_AND_PATCHES]

Schemas derive their patch type, and `TextDiff` edits apply, invert, and print:

```ts
import { Schema, TextDiff } from 'effect';

class Draft extends Schema.Opaque<Draft>()(Schema.Struct({ title: Schema.NonEmptyString, tags: Schema.Array(Schema.String) })) {
    static readonly changes = Schema.toDifferJsonPatch(Draft);
}
const rebase = (base: Draft, mine: Draft, theirs: Draft) => Draft.changes.patch(theirs, Draft.changes.diff(base, mine));

const patchFile = (name: string, before: string, after: string) =>
    TextDiff.unified(TextDiff.lines(before, after, { maxEdits: 512 }), { fromFile: `a/${name}`, toFile: `b/${name}` });
```

- `{ maxEdits }` bounds the work on untrusted inputs, and `TextDiff.hunks(edits, { inline: true, inlineMaxEdits })` bounds its inner pass alone
- `TextDiff.applyText` fails with `TextDiffError` on text the edits do not match, while `JsonPatch.apply` throws on an invalid path
- `Differ<T, Patch>` (`empty`, `diff`, `combine`, `patch`) is the interface of a domain patch
- `JsonPointer.parseUriFragment` and `formatUriFragment` convert RFC 6901 pointers

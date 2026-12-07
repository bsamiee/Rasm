# [DATA]

## [01]-[TRANSITIONS_AND_COLLECTIONS]

Write state transitions taking inputs first and returning `(state) => next`, matching `pipe`, `Ref.update`, `Stream.scan`, and folds directly:

```ts
import { HashMap, HashSet, Option } from 'effect';

interface Entry {
    readonly value: string;
    readonly sources: HashSet.HashSet<string>;
}

const recordRead = (key: string, source: string, value: string) =>
    HashMap.modifyAt(key, (held: Option.Option<Entry>) =>
        Option.some({
            value,
            sources: Option.match(held, {
                onNone: () => HashSet.make(source),
                onSome: ({ sources }) => HashSet.add(sources, source),
            }),
        }),
    );
```

`HashMap.modifyAt` inserts, updates, and deletes in one lookup by mapping held `Option` values to stored `Option` values:
- Key `HashMap` and `HashSet` directly by structural tuples, structs, or tagged enum values; `Equal.equals` and `Hash.hash` inspect contents deeply
- Mark syntax nodes or host handles for identity comparison with `Equal.byReferenceUnsafe` or `Equal.byReference`, keeping hashed values immutable
- Apply batched updates to a transient copy with `HashMap.mutate`, returning one persistent map without intermediate allocations
- Index arrays queried by key once through `Record.fromIterableBy(rows, Struct.get('id'))`, reading via `Record.get` in place of scans
- Rekey and enrich records via `Record.mapEntries`; group by non-string keys via `Map.groupBy` and string keys via `Array.groupBy`
- Concatenate shared sequence segments with `Chunk` instead of spreading arrays repeatedly, and return `[result, next]` tuples to `Ref.modify`
- Build per-call memoization over immutable object keys via `Function.memoize` (backed by `WeakMap`) in place of hidden object caches

## [02]-[OPTICS]

Compose `Optic` paths once to read, validate, and rebuild immutable nested structures without chained object spreads:

```ts
import { Newtype, Optic, Schema } from 'effect';

interface Price extends Newtype.Newtype<'Price', number> {}
const PriceIso = Newtype.makeIso<Price>();

class LineItem extends Schema.Opaque<LineItem>()(
    Schema.Struct({
        sku: Schema.NonEmptyString,
        price: Schema.Number,
        discount: Schema.optionalKey(Schema.Number),
    }),
) {}

const positivePrice = Optic.id<LineItem>().key('price').compose(Optic.fromChecks(Schema.isGreaterThan(0)));
const discount = Optic.id<LineItem>().optionalKey('discount');
const raisePrice = Optic.modify(positivePrice, (amount) => amount + 5);
const tryPrice = Optic.replaceResult(positivePrice, -1);
const removeDiscount = Optic.replace(discount, undefined);
const updatedPrice: Price = PriceIso.set(42);
```

- Chain `.key`, `.optionalKey` (deleting keys set to `undefined`), and partial focuses `.tag`, `.refine`, and `.check`
- Build custom optics with `Optic.makeIso`, `makeLens`, `makePrism`, `makeOptional`, `fromChecks`, `Schema.toIso`, and `Newtype.makeIso`
- Compose `Optic.some()`, `none()`, `success()`, `failure()`, and `entries()` via `.compose(...)`; traverse via `.forEach`, `getAll`, `modifyAll`
- Apply updates via `Optic.modify`, `Optic.replace`, and `Optic.set`; inspect failures with `Optic.getResult` and `Optic.replaceResult`
- Use `Struct.evolve` or `Struct.assign` for flat one-level updates on plain records; use `Optic` when paths cross nested levels or union variants
- Rebuild class instances (`Schema.Class`, `Data.Class`) via `Optic.makeLens` or `Schema.toIso`, as direct object-copy writes fail on prototypes

## [03]-[ORDER_EQUIVALENCE_AND_REDUCERS]

Derive comparison, equality, and monoid folding from built-in algebraic instances instead of writing ad-hoc comparators or mutable accumulators:

```ts
import { Array, Number, Order, Schema, Struct } from 'effect';

class Ticket extends Schema.Opaque<Ticket>()(
    Schema.Struct({
        priority: Schema.Literals(['low', 'normal', 'high', 'urgent']),
    }),
) {}

class Bounds extends Schema.Opaque<Bounds>()(
    Schema.Struct({
        top: Schema.Number,
        left: Schema.Number,
        bottom: Schema.Number,
        right: Schema.Number,
    }),
) {}

const PriorityOrder = Order.mapInput(Number.Order, (value: Ticket['priority']) => Ticket.fields.priority.literals.indexOf(value));

const BoundsReducer = Struct.makeReducer({
    top: Number.ReducerMin,
    left: Number.ReducerMin,
    bottom: Number.ReducerMax,
    right: Number.ReducerMax,
});

const enclose = (points: readonly (readonly [number, number])[]): Bounds =>
    Bounds.make(BoundsReducer.combineAll(Array.map(points, ([x, y]) => ({ top: y, left: x, bottom: y, right: x }))));
```

- Compose orders with `Order.Struct`, `Tuple`, `mapInput`, `flip`, `Array.makeOrder`, `Option.makeOrder`, and `Newtype.makeOrder`
- Sort by compound keys through `Array.sortWith(items, (item) => [item.active, item.rank] as const, Order.Tuple([Order.Boolean, Number.Order]))`
- Derive equality via `Schema.toEquivalence`, `Struct.makeEquivalence`, `Tuple.makeEquivalence`, `Array.makeEquivalence`, and `Equivalence.mapInput`
- Pass equivalences to `Array.dedupeWith`, `containsWith`, `differenceWith`, and `unionWith` in place of manual `===` comparisons
- Fold records with `Struct.makeReducer`, `Tuple.makeReducer`, `Number.ReducerSum`/`Min`/`Max`, and `Boolean.ReducerAnd`/`Or`
- Fold arrays and maps with `Array.getReadonlyReducerConcat()` and `Record.makeReducerUnion(Combiner.last())`
- Lift semigroups (`Combiner.make(join)`) into monoids with `Option.makeReducer(combiner)` or an explicit identity via `Reducer.make`

## [04]-[DOMAIN_VALUES]

Select dedicated value modules for precision arithmetic, binary data, sizes, time, semantic versions, and secrets in place of raw numbers or strings:

| [INDEX] | [DOMAIN]           | [MODULE]                 | [OPERATIONS]                                              |
| :-----: | :----------------- | :----------------------- | :-------------------------------------------------------- |
|  [01]   | Decimal arithmetic | `BigDecimal`             | Exact base-10 arithmetic, scale, rounding, `Order`        |
|  [02]   | Exact ratios       | `Rational`               | Reduced `bigint` fractions, `fromBigDecimal`, `format`    |
|  [03]   | Binary buffers     | `Bytes`                  | `concat`, structural `Equivalence`, `Order`               |
|  [04]   | Storage capacities | `ByteSize`               | SI/IEC constructors, `fromString`, `format`, `ReducerSum` |
|  [05]   | Durations and time | `Duration`, `DateTime`   | Arithmetic, zones, clamping, `Order`, `Equivalence`       |
|  [06]   | Version ranges     | `SemVer`, `SemVerRange`  | `parse`, `caret`, `tilde`, `matches`, `maxSatisfying`     |
|  [07]   | Secrets in memory  | `Redacted`, `Redactable` | `Redacted.make`, `Redacted.value` at final sink alone     |

- Unwrap `Redacted` values strictly at the final client constructor or wire call; loggers and `Formatter.format` redact instances automatically
- Prefer `Rational` for ratios staying exact across multiplication (`1/3`), converting via `toBigDecimal` only at display or payment boundaries

## [05]-[DIFFS_AND_PATCHES]

Compute, combine, invert, and apply structural and textual patches through built-in diff modules in place of custom comparison loops:

```ts
import { JsonPatch, JsonPointer, TextDiff } from 'effect';

const edits = TextDiff.lines('alpha\nbeta\n', 'alpha\ngamma\n', { maxEdits: 512 });
const formatted = TextDiff.unified(edits, { fromFile: 'a/doc.txt', toFile: 'b/doc.txt' });
const applied = TextDiff.applyText('alpha\nbeta\n', edits);

const patch = JsonPatch.get({ count: 1, tags: ['a'] }, { count: 2, tags: ['a', 'b'] });
const next = JsonPatch.apply(patch, { count: 1, tags: ['a'] });
const fragment = JsonPointer.formatUriFragment(['items', '0', 'name/key']);
```

- Pass `{ maxEdits }` to `TextDiff.diff`, `diffWith`, `lines`, and `codePoints` on large or untrusted inputs to bound worst-case work
- Group line edits into hunks via `TextDiff.hunks(edits, { inline: true, inlineMaxEdits: 256 })` (`inlineMaxEdits` defaults to `Infinity`)
- Invert edit scripts via `TextDiff.invert` and apply through `Result` (`TextDiffError`); `JsonPatch.apply` throws on invalid paths or indices
- Derive schema-aware `Differ<T, JsonPatch>` codecs through `Schema.toDifferJsonPatch(S)` to transmit typed state deltas across peers or stores
- Implement `Differ<T, Patch>` (`empty`, `diff`, `combine`, `patch`) when domain aggregates require custom patch algebra
- Escape and parse RFC 6901 tokens through `JsonPointer.escapeToken`, `unescapeToken`, `parseUriFragment`, and `formatUriFragment`

# [TYPES]

## [01]-[ALGEBRAIC_CARDINALITY]

Products multiply the states of their fields (`A * B`) and sums add those of their cases (`A + B`), so one case per real state leaves impossible combinations without a value:

```ts
import { Array, Data, DateTime } from 'effect';

type Order = Data.TaggedEnum<{
    Draft: { items: ReadonlyArray<string> };
    Submitted: { items: Array.NonEmptyReadonlyArray<string>; at: DateTime.Utc };
    Cancelled: { reason: string };
}>;
const Order = Data.taggedEnum<Order>();
```

- Paired booleans and nullable siblings (`loading`, `error`, `data`) become one case per state
- Types are declared for an invariant, matched cases, or owned operations, and a shape read once stays inline or inferred
- `Data.TaggedEnum` marks variant fields `readonly`, and collections inside them state it themselves (`ReadonlyArray`, `ReadonlyMap`)

## [02]-[NOMINAL_TYPES]

Nominal forms separate values sharing one runtime representation, each by the check it runs:

| [INDEX] | [FORM]          | [RELATION_AND_RUNTIME]                                                    | [USE_FOR]                             |
| :-----: | :-------------- | :------------------------------------------------------------------------ | :------------------------------------ |
|  [01]   | `Newtype`       | Not assignable to its carrier, erased at runtime                          | Ids over one carrier, no check        |
|  [02]   | `Brand`         | Subtype of its carrier, constructor with `.option`, `.result`, `.is`      | Checked scalars                       |
|  [03]   | `Schema.Opaque` | Plain object, nominal once its brand argument holds a `unique symbol` key | Records edited by `Optic`, `Struct`   |
|  [04]   | `Schema.Class`  | Instance of a class with methods, branded by its own second type argument | Entities read by method, `instanceof` |

```ts
import { Brand, Newtype, Schema, String } from 'effect';

interface AccountId extends Newtype.Newtype<'AccountId', string> {}
const AccountId = Newtype.makeIso<AccountId>();
const byAccount = Newtype.makeOrder<AccountId>(String.Order);

type Amount = Brand.Branded<number, 'Amount'>;
const Amount = Brand.check<Amount>(Schema.isFinite(), Schema.isGreaterThan(0));
const AmountFromString = Schema.FiniteFromString.pipe(Schema.fromBrand('Amount', Amount));
```

- `AccountId.set` and `Newtype.value` cross the boundary, and `makeEquivalence`, `makeCombiner`, and `makeReducer` lift instances as `makeOrder` does
- `Schema.brand('Tag')` brands a schema whose checks it already states, `Schema.fromBrand` adds those of a `Brand.check` or `Brand.make` constructor
- `Schema.fromBrand` takes a constructor of one brand, so a multi-branded schema pipes one call per brand in place of `Brand.all`

## [03]-[GENERIC_TAGGED_UNIONS]

`Data.TaggedEnum.WithGenerics` parameterizes an in-memory sum, its constructors and `$match` inferring each argument:

```ts
import { Array, Data, Option } from 'effect';

type Page<A> = Data.TaggedEnum<{ Empty: object; Loaded: { items: Array.NonEmptyReadonlyArray<A>; next: Option.Option<string> } }>;
interface PageDefinition extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Page<this['A']>;
}
const Page = Data.taggedEnum<PageDefinition>();
const cursor = <A>(page: Page<A>) => Page.$match(page, { Empty: () => Option.none<string>(), Loaded: ({ next }) => next });
```

- `Data.taggedEnum<Data.TaggedEnum<{ … }>>()` holds the case map inline when no signature names the union
- `Data.taggedEnum` returns a proxy without enumerable own keys, so spreads and `Object.assign` copy nothing from it
- `Data.Class` and `Data.TaggedClass` serve in-memory values with methods, as `Equal.equals` compares plain records and tagged cases by content too

## [04]-[DERIVATION]

Types derive from the declaration owning them:

| [INDEX] | [DECLARATION]                                  | [TYPE_FORM]                                        | [REPLACES]                  |
| :-----: | :--------------------------------------------- | :------------------------------------------------- | :-------------------------- |
|  [01]   | `class Item extends Schema.Opaque<Item>()(…)`  | `Item`, `Item['lines'][number]`                    | `typeof Item.Type`          |
|  [02]   | `const Event = Schema.TaggedUnion({ … })`      | `typeof Event.Type`, `typeof Event.cases.Tag.Type` | Interface per case          |
|  [03]   | `type U = Data.TaggedEnum<{ … }>`              | `Data.TaggedEnum.Value<U, 'Tag'>`                  | `Extract<U, …>`             |
|  [04]   | `class Store extends Context.Service<Store>()` | `Store['Service']`                                 | `Context.Service.Shape`     |
|  [05]   | `const Modes = Schema.Literals([ … ])`         | `typeof Modes.Type`                                | Repeated union `'a' \| 'b'` |
|  [06]   | `const Table = { … } as const`                 | `keyof typeof Table`                               | Separate key list           |

- Companion type and value share one name (`type Modes = typeof Modes.Type`), so one `export { Modes }` serves both positions
- Untyped host objects take an interface of the members called, refined once at the boundary

## [05]-[VARIANCE_AND_GENERICS]

Type parameters state how a container uses its type, which argument fixes inference, and how each key's type maps:

```ts
import { Array, Option, Struct } from 'effect';

interface Port<in Input, out Output> {
    readonly send: (input: Input) => Output;
}

const oneOf =
    <const K extends string>(allowed: ReadonlyArray<K>, fallback: NoInfer<K>) =>
    (raw: string) =>
        Option.getOrElse(
            Array.findFirst(allowed, (key) => key === raw),
            () => fallback,
        );

interface AsOption extends Struct.Lambda {
    <A>(self: A): Option.Option<A>;
    readonly '~lambda.out': Option.Option<this['~lambda.in']>;
}
const lifted = Struct.map({ width: 10, title: 'draft' }, Struct.lambda<AsOption>(Option.some));
```

- `in`, `out`, and `in out` hold each declaration to its variance, and method syntax escapes the check as its parameters compare bivariantly
- `const` type parameters keep literals narrow, and `NoInfer<K>` rejects a `fallback` outside `allowed` in place of widening `K`
- `Struct.Lambda` subtypes reading `this['~lambda.in']` give `Struct.map`, `mapPick`, and `mapOmit` one output type per key
- `as const satisfies Record<Key, Row>` keeps each literal and fails compilation on a missing key
- Helpers over a table take `K extends keyof typeof Table` and return `(typeof Table)[K]`, one signature in place of an overload per row

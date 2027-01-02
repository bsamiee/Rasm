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

- `Data.TaggedEnum` marks variant fields `readonly`, and collections inside them state it themselves (`ReadonlyArray`, `ReadonlyMap`)

## [02]-[NOMINAL_TYPES]

Nominal forms separate values sharing one runtime representation, each by the check it runs:

| [INDEX] | [FORM]          | [RELATION_AND_RUNTIME]                                                    | [USE_FOR]                             |
| :-----: | :-------------- | :------------------------------------------------------------------------ | :------------------------------------ |
|  [01]   | `Newtype`       | Not assignable to its carrier, erased at runtime                          | Ids over one carrier, no check        |
|  [02]   | `Brand`         | Subtype of its carrier, constructor with `.option`, `.result`, `.is`      | Checked scalars                       |
|  [03]   | `Schema.Opaque` | Plain object, nominal by its brand argument                               | Records edited by `Optic`, `Struct`   |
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

## [04]-[CONCEPT_CLASSES]

Concepts with operations are one `Data.Class` built once from its source, holding parsed state and position, so members read what they need from the instance:

```ts
import { Data, String, pipe } from 'effect';

interface Node {
    readonly value: string;
    readonly offset: number;
    assign(fields: { readonly value: string }): void;
}

class Parsed extends Data.Class<{ readonly node: Node; readonly source: string; readonly parts: ReadonlyArray<string> }> {
    static readonly #held = new WeakMap<Node, Map<string, Parsed>>();

    static of(node: Node) {
        return Parsed.#held
            .getOrInsertComputed(node, () => new Map())
            .getOrInsertComputed(node.value, (source) => new Parsed({ node, source, parts: source.split(' ') }));
    }

    get words() {
        return this.parts.filter(String.isNonEmpty);
    }

    at(start: number, end: number) {
        return { start: this.node.offset + start, end: this.node.offset + end };
    }

    fix(start: number, end: number, text: string) {
        return () =>
            pipe(this.node.value, (current) =>
                pipe(current.length - this.source.length, (shift) =>
                    this.node.assign({ value: `${current.slice(0, start + shift)}${text}${current.slice(end + shift)}` }),
                ),
            );
    }
}
```

- Constructors own the cache of what they build, keyed by the source object, then by its text, so one entry serves every view and an edit parses again
- Getters read derived views comparable by content, and members returning a function, effect, or layer are methods, as `Equal` reads every getter
- `at` and `fix` add the offset the instance holds, so callers pass a local span alone
- Fix closures take their span at report time and shift it by the length change of earlier fixes to the node, so those fixes compose
- `Data.Class` and `Data.TaggedClass` compare by content under `Equal.equals`, as plain records and tagged cases do

## [05]-[DERIVATION]

Types derive from the declaration owning them:

| [INDEX] | [DECLARATION]                                  | [TYPE_FORM]                                        | [REPLACES]                  |
| :-----: | :--------------------------------------------- | :------------------------------------------------- | :-------------------------- |
|  [01]   | `const Page = Schema.Struct({ … })`            | `typeof Page.Type`, `typeof Page.fields.id.Type`   | Interface beside a schema   |
|  [02]   | `class Item extends Schema.Opaque<Item>()(…)`  | `Item`, `Item['lines'][number]`                    | Copy of a record's fields   |
|  [03]   | `const Event = Schema.TaggedUnion({ … })`      | `typeof Event.Type`, `typeof Event.cases.Tag.Type` | Interface per case          |
|  [04]   | `type U = Data.TaggedEnum<{ … }>`              | `Data.TaggedEnum.Value<U, 'Tag'>`                  | `Extract<U, …>`             |
|  [05]   | `class Store extends Context.Service<Store>()` | `Store['Service']`                                 | `Context.Service.Shape`     |
|  [06]   | `const Modes = Schema.Literals([ … ])`         | `typeof Modes.Type`                                | Repeated union `'a' \| 'b'` |
|  [07]   | `const Table = { … } as const`                 | `keyof typeof Table`                               | Separate key list           |

- Companion type and value share one name (`type Modes = typeof Modes.Type`), so one `export { Modes }` serves both positions
- Declaration files name an exported class (`typeof Item`) and repeat the fields of a schema value wherever a consumer composes it
- Private classes behind another class's static have no name to import, so consumers' declarations copy each member and a brand symbol fails (TS2527)
- Exported values state a dependency's public type where inference would name one of its unexported modules
- Typed host values take the host's own type, indexed where it nests (`NonNullable<RegExpExecArray['groups']>`)
- Untyped host objects take an interface of the members called, refined once at the boundary

## [06]-[VARIANCE_AND_GENERICS]

Type parameters state how a container uses its type, which argument fixes inference, and how each key's type maps:

```ts
import { Option, Schema, Struct, flow } from 'effect';

interface Port<in Input, out Output> {
    readonly send: (input: Input) => Output;
}

const oneOf = <const K extends string>(allowed: ReadonlyArray<K>, fallback: NoInfer<K>) =>
    flow(
        Schema.decodeUnknownOption(Schema.Literals(allowed)),
        Option.getOrElse(() => fallback),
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

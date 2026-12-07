# [TYPES]

## [01]-[ALGEBRAIC_CARDINALITY]

Model every domain state by exact cardinality: products multiply combinations (`A * B`), sums add combinations (`A + B`), and illegal flag combinations vanish when replaced by disjoint variants:

```ts
import { Data } from 'effect';

type OrderState = Data.TaggedEnum<{
    readonly Draft: { readonly items: readonly string[] };
    readonly Submitted: { readonly items: readonly string[]; readonly submittedAt: number };
    readonly Cancelled: { readonly reason: string };
}>;

const OrderState = Data.taggedEnum<OrderState>();
```

`OrderState` eliminates impossible combinations (a cancelled order holding a submission timestamp, or a draft missing items) without runtime checks:
- Replace paired booleans or nullable sibling fields (`loading`, `error`, `data`) with one tagged sum
- Prefer `readonly` property modifiers on every interface, record, and tuple over `Readonly<{ … }>` wrappers
- Collapse repeated structurally identical one-field helper types into richer domain types carrying their invariants
- Make empty states impossible where required through `Array.NonEmptyReadonlyArray<A>` instead of checking `.length > 0`

## [02]-[NOMINAL_TYPES]

Distinguish values sharing a runtime representation (`string`, `number`, `bigint`) using the nominal or validated form matching call-site guarantees:

| [INDEX] | [FORM]                             | [RELATION_AND_RUNTIME]                              | [USE_FOR]                                  |
| :-----: | :--------------------------------- | :-------------------------------------------------- | :----------------------------------------- |
|  [01]   | `Newtype`                          | Opaque (non-assignable to carrier), zero allocation | Compile-time separation, no checks         |
|  [02]   | `Brand` (`check`/`make`/`nominal`) | Subtype of carrier with `.option`, `.result`, `.is` | Runtime-validated scalar invariants        |
|  [03]   | `Schema.Opaque`                    | Validated plain object, zero prototype overhead     | Data records edited via `Optic` / `Struct` |
|  [04]   | `Schema.Class` / `TaggedClass`     | Class instance with `Data.Class` equality, methods  | Domain entities with derived getters       |

```ts
import { Brand, Newtype, Schema } from 'effect';

interface AccountId extends Newtype.Newtype<'AccountId', string> {}
const AccountIdIso = Newtype.makeIso<AccountId>();
const accountId = AccountIdIso.set('acct-1');
const rawAccountId: string = Newtype.value(accountId);

type PositiveAmount = Brand.Branded<number, 'PositiveAmount'>;
const PositiveAmount = Brand.check<PositiveAmount>(Schema.isFinite(), Schema.isGreaterThan(0));

class Account extends Schema.Opaque<Account>()(
    Schema.Struct({
        code: Schema.NonEmptyString.pipe(Schema.brand('AccountCode')),
        balance: Schema.Number.pipe(Schema.fromBrand('PositiveAmount', PositiveAmount)),
    }),
) {}
```

`Newtype.makeEquivalence`, `makeOrder`, `makeCombiner`, and `makeReducer` lift carrier instances to newtypes without runtime wrappers:
- Use `Schema.brand('Tag')` for nominal brands; use `Schema.fromBrand` with `Brand.check` or `Brand.make` to share a `Brand` constructor
- Pipe separate `Schema.fromBrand` calls for multi-branded schemas; `Schema.fromBrand` enforces `EnsureSingleBrandKey` and rejects `Brand.all(...)`
- Subclass `Schema.Class` via `Base.extend<Self>('Sub')({ … })` (passing `{}` for method-only extensions); plain `class Sub extends Base` fails

## [03]-[GENERIC_TAGGED_UNIONS]

Parameterize in-memory sum types with `Data.TaggedEnum.WithGenerics`, preserving full type inference across constructors and `$match`:

```ts
import { Data } from 'effect';

type Page<A> = Data.TaggedEnum<{
    readonly Empty: object;
    readonly Loaded: { readonly items: readonly A[]; readonly nextCursor?: string };
}>;

interface PageDefinition extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Page<this['A']>;
}

const Page = Data.taggedEnum<PageDefinition>();
type LoadedPage<A> = Data.TaggedEnum.Value<Page<A>, 'Loaded'>;
```

`Data.TaggedEnum.Value<U, Tag>` and `Data.TaggedEnum.Args<U, Tag>` extract variant shapes and constructor arguments without `typeof` or `Extract` noise:
- Inline a case map inside `Data.taggedEnum<Data.TaggedEnum<{ … }>>()` when no external signature names the union
- Keep nested arrays and maps explicitly `readonly` inside variant fields, as `Data.TaggedEnum` marks top-level properties readonly alone
- Avoid spreading or passing `Data.taggedEnum` proxies to `Object.assign`, as proxies expose no enumerable own keys
- Use `Data.Class` or `Data.TaggedClass` only when a type needs structural `Equal`/`Hash` on class methods without wire serialization

## [04]-[DERIVATION]

Derive every type from its authoritative declaration, eliminating `typeof X.Type`, `typeof X.cases.Y.Type`, and manual interface duplicates:

| [INDEX] | [DECLARATION]                                   | [TYPE_FORM]                       | [NEVER_WRITE]                         |
| :-----: | :---------------------------------------------- | :-------------------------------- | :------------------------------------ |
|  [01]   | `class Item extends Schema.Opaque<Item>()`      | `Item`, `Item['field']`           | `typeof Item.Type`                    |
|  [02]   | `class Item extends Schema.Class<Item>('Item')` | `Item`, `Item['field']`           | `Schema.Schema.Type<typeof Item>`     |
|  [03]   | `Data.TaggedEnum<{ … }>`                        | `Data.TaggedEnum.Value<U, 'Tag'>` | `typeof U.cases.Tag.Type`             |
|  [04]   | `class Store extends Context.Service()`         | `Store['Service']`                | `Context.Service.Shape<typeof Store>` |
|  [05]   | `const Modes = Schema.Literals([…])`            | Companion `type Modes = …`        | Repeated union `'a' \| 'b'`           |
|  [06]   | Lookup table `as const satisfies …`             | `keyof typeof Table` inside owner | Separate string enum or key array     |

Companion type-and-value exports share one identifier (`export { Status }`), letting callers import one symbol for both type and runtime positions:
- Derive field types by indexed access (`Order['status']`) in place of declaring parallel aliases for single fields
- Derive literal unions once through `Schema.Literals(['pending', 'active', 'closed'])` and reuse `.literals` for config and ordering
- Type foreign untyped host objects as interfaces describing exact called members, refining at the boundary instead of casting through `as`
- Reject `as unknown as T`, `any`, non-null assertions (`!`), and `@ts-expect-error` outside intentional type tests

## [05]-[VARIANCE_AND_GENERICS]

Annotate generic variance explicitly (`in`, `out`, `in out`), preserve literal inference with `<const T>`, block accidental inference with `NoInfer<T>`, and validate tables with `as const satisfies`:

```ts
import { Array } from 'effect';

interface Decoder<in Input, out Output> {
    readonly decode: (input: Input) => Output;
}

type HandlerMap<Union extends { readonly _tag: string }, Out> = {
    readonly [Tag in Union['_tag']]: {
        handle(value: Extract<Union, { readonly _tag: Tag }>): Out;
    }['handle'];
};

const choose = <const K extends string>(
    allowed: readonly K[],
    fallback: NoInfer<K>,
): readonly K[] => Array.append(allowed, fallback);

const Limits = {
    small: 16,
    medium: 64,
    large: 256,
} as const satisfies Record<string, number>;
```

Method syntax inside `HandlerMap` intentionally uses bivariant parameter checking when storing heterogeneous typed handlers in a single dispatch record, while property function syntax (`(value: T) => Out`) stays strictly contravariant:
- Mark read-only outputs `out A`, write-only inputs `in A`, and bidirectional carriers `in out A` to catch unsound assignments
- Add `const` to generic type parameters (`<const T extends readonly string[]>`) when callers pass literal tuples or records that must not widen
- Wrap secondary reference parameters in `NoInfer<T>`, failing invalid arguments at the secondary position without widening `T`
- Use `as const satisfies Shape` on static tables to check both literal keys/values and structural conformance together
- Constrain polymorphic helpers over keys with `K extends PropertyKey` and avoid string-erased `Record<string, V>` when a finite key union exists

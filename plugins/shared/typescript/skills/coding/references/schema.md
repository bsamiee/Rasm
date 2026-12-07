# [SCHEMA]

## [01]-[DOMAIN_DECLARATIONS]

Declare validated domain types as classes (`Schema.Opaque`, `Schema.Class`, `Schema.TaggedClass`) in place of loose `Schema.Struct` constants, giving runtime schema and static type one identifier:

```ts
import { Schema } from 'effect';

class Item extends Schema.Opaque<Item>()(
    Schema.Struct({
        id: Schema.NonEmptyString,
        title: Schema.NonEmptyString,
        quantity: Schema.Int.pipe(Schema.check(Schema.isGreaterThanOrEqualTo(0))),
    }),
) {}

class Invoice extends Schema.TaggedClass<Invoice>()('Invoice', {
    id: Schema.NonEmptyString,
    items: Schema.NonEmptyArray(Item),
}) {
    get totalQuantity(): number {
        return this.items.reduce((sum, item) => sum + item.quantity, 0);
    }
}
```

`Schema.Opaque` constructs plain objects (compatible with structural optics and zero prototype overhead), while `Schema.Class` and `Schema.TaggedClass` construct class instances supporting derived getters, methods, and built-in `Equal`/`Hash`:
- Prefer `Schema.Opaque` for plain data records manipulated through `Optic` and `Struct`
- Prefer `Schema.Class` or `Schema.TaggedClass` when domain methods, derived getters, or `instanceof` checks belong on the value
- Subclass a `Schema.Class` via `Base.extend<Self>('Sub')({ … })` (passing `{}` for method-only extensions); plain `extends Base` is unsupported
- Attach domain constructors and codecs as `static` members on the class in place of exporting sibling module functions
- Group cohesive fields into domain classes instead of scattering tiny single-field structs

## [02]-[MODELS_AND_VARIANTS]

Use `Model.Class` and `VariantSchema.make` from `effect/schema` when one entity projects distinct wire, database, insert, and update shapes without duplicating fields:

```ts
import { Schema } from 'effect';
import { Model, VariantSchema } from 'effect/schema';

class Document extends Model.Class<Document>('Document')({
    id: Model.GeneratedByDb(Schema.String),
    externalId: Model.UuidV7Insert(Schema.String.pipe(Schema.brand('DocumentId'))),
    title: Schema.NonEmptyString,
    secretToken: Model.Sensitive(Schema.Redacted(Schema.String)),
    summary: Model.FieldOption(Schema.String),
    createdAt: Model.DateTimeInsert,
    updatedAt: Model.DateTimeUpdate,
}) {}

const CustomVariants = VariantSchema.make({
    variants: ['public', 'internal', 'patch'],
    defaultVariant: 'public',
});
```

`Document.insert`, `Document.update`, `Document.json`, `Document.jsonCreate`, and `Document.jsonUpdate` derive automatically from one declaration, omitting database-generated fields on insert and sensitive fields on JSON projections:
- Use `Model.GeneratedByDb`, `GeneratedByApp`, `Sensitive`, `FieldOption`, `DateTimeInsert`, `DateTimeUpdate`, and `UuidV7Insert` over DTO copies
- Use `VariantSchema.make` with `VariantSchema.Override` and `VariantSchema.Overrideable` when domain views differ outside standard CRUD variants
- Extract variant projections directly (`CustomVariants.extract(schema, 'patch')`) instead of redeclaring partial structs

## [03]-[UNIONS_AND_RECURSION]

Build closed discriminated unions with `Schema.TaggedUnion`, convert existing tagged members with `Schema.toTaggedUnion`, and break recursive cycles with `Schema.suspend`:

```ts
import { Schema } from 'effect';

const Event = Schema.TaggedUnion({
    Created: { id: Schema.NonEmptyString, at: Schema.Number },
    Renamed: { id: Schema.NonEmptyString, title: Schema.NonEmptyString },
    Archived: { id: Schema.NonEmptyString },
});

interface Node {
    readonly name: string;
    readonly children: readonly Node[];
}

const Node = Schema.Struct({
    name: Schema.NonEmptyString,
    children: Schema.Array(Schema.suspend((): Schema.Codec<Node> => Node)),
});
```

`Schema.TaggedUnion` exposes `.cases`, `.guards`, `.isAnyOf`, `.match`, and `.matchOrElse`, supports O(1) tag dispatch, and rejects duplicate tags:
- Convert existing unions with a custom tag field via `Schema.Union([MemberA, MemberB]).pipe(Schema.toTaggedUnion('kind'))`
- Annotate `Schema.suspend((): Schema.Codec<Node> => Node)` directly in place of the outer variable to preserve `.fields` and `.make` on structs
- Place checks and refinements on `Schema.Int`, `Schema.Finite`, `Schema.NonEmptyString`, or `Schema.UniqueArray` via `Schema.check(...)`

## [04]-[OPTIONALITY_AND_DEFAULTS]

Select exact optionality semantics under `exactOptionalPropertyTypes` to keep omitted keys, `undefined`, and defaults unambiguous:

| [INDEX] | [CONSTRUCTOR]                   | [ABSENT_KEY]        | [UNDEFINED_VALUE] | [CONSTRUCT_MAKE]  |
| :-----: | :------------------------------ | :------------------ | :---------------- | :---------------- |
|  [01]   | `Schema.optionalKey(S)`         | Valid, stays absent | Rejected          | Optional          |
|  [02]   | `Schema.optional(S)`            | Valid, stays absent | Valid, undefined  | Optional          |
|  [03]   | `Schema.UndefinedOr(S)`         | Rejected            | Valid, undefined  | Required          |
|  [04]   | `Schema.NullOr(S)`              | Rejected            | Rejected (`null`) | Required          |
|  [05]   | `Schema.withDecodingDefaultKey` | Decodes default     | Rejected          | Required          |
|  [06]   | `Schema.withDecodingDefault`    | Decodes default     | Decodes default   | Required          |
|  [07]   | `Schema.withConstructorDefault` | Unchanged on decode | Unchanged         | Optional (`make`) |

- Pipe `S` directly through `Schema.withDecodingDefaultKey(Effect.succeed(encoded))` (optional on `Encoded`, required on `Type`); omit `optionalKey`
- Pass `{ encodingStrategy: 'omit' | 'passthrough' }` to `withDecodingDefaultKey` to control whether default values omit or emit on encode
- Use `Schema.withDecodingDefaultType` or `withDecodingDefaultTypeKey` when defaults are decoded domain values in place of encoded wire values
- Prefer `Schema.OptionFromOptionalKey` or `Schema.OptionFromNullOr` to lift absent wire fields directly into `Option<A>` at the boundary

## [05]-[TRANSFORMATIONS_AND_GETTERS]

Compose bidirectional codecs with `Schema.decodeTo` and `Schema.encodeTo`, using `SchemaGetter` primitives for decoding and encoding steps:

```ts
import { Schema, SchemaGetter } from 'effect';

const NormalizedSlug = Schema.String.pipe(
    Schema.decodeTo(Schema.NonEmptyString, {
        decode: SchemaGetter.trim().pipe(SchemaGetter.compose(SchemaGetter.toLowerCase())),
        encode: SchemaGetter.passthrough(),
    }),
);
```

`SchemaGetter` provides composable built-ins (`trim`, `toLowerCase`, `toUpperCase`, `snakeToCamel`, `camelToSnake`, `parseJson`, `stringifyJson`, `split`, `splitKeyValue`, `decodeBase64`, `decodeHex`, `dateTimeUtcFromInput`, `decodeURLSearchParams`, `decodeFormData`, `transform`, `transformEffect`, `transformOptional`, `withDefault`, `forbidden`, `passthrough`):
- Reuse `SchemaTransformation` codecs (`numberFromString`, `bigintFromString`, `durationFromString`, `byteSizeFromString`, `urlFromString`)
- Lift optionals and subtyping via `SchemaTransformation.bigDecimalFromString`, `optionFromOptionalKey()`, `optionFromNullOr()`, `passthroughSubtype`
- Use `Schema.toCodecJson(S)` to produce a JSON-serializable codec and `Schema.toJsonSchemaDocument(S)` for Draft 2020-12 JSON Schema generation
- Export third-party validation compatibility through `Schema.toStandardSchemaV1(S)` and `Schema.toStandardJSONSchemaV1(S)`
- Decode boundaries once with `Schema.decodeUnknownEffect(S)` in effects or `Schema.decodeUnknownResult(S)` in pure code, omitting `decodeUnknownSync`
- Validate external host instances with `Schema.instanceOf(HostClass)` or `Schema.declare(isHostValue)` when values cross opaque platform boundaries

## [06]-[SCHEMA_COMPILATION]

Accelerate hot boundary codecs through the `effect/schema` compiler registry without changing schema definitions:

| [INDEX] | [STRATEGY]               | [ENTRY]                                           | [BEHAVIOR]                                    |
| :-----: | :----------------------- | :------------------------------------------------ | :-------------------------------------------- |
|  [01]   | Global lazy JIT          | `import 'effect/schema/SchemaJITCompiler/enable'` | Compiles ASTs lazily where `Function` runs    |
|  [02]   | Per-schema lazy JIT      | `SchemaJITCompiler.enable(S.ast)`                 | Compiles targeted AST before first use        |
|  [03]   | Manual AOT codegen       | `SchemaAOTCompiler.compile(targets)`              | Emits `install(asts)` (`decode`/`is`/`make`)  |
|  [04]   | Build-time self-install  | `effect/schema/SchemaAOTCompiler/Build`           | `Build.build` (`decode`/`encode`/`is`/`make`) |
|  [05]   | Manual registry override | `SchemaCompiler.set(S.ast, decoder)`              | Custom compiled parser integration            |

- Import `effect/schema/SchemaJITCompiler/enable` before parsing; enable `SchemaAST.flip(S.ast)` and `toType(S.ast)` separately for per-schema JIT
- `SchemaAOTCompiler.compile` supports `'decode'`, `'is'`, and `'make'` alone; target `SchemaAST.flip(S.ast)` for encode and `toType(S.ast)` for make
- `effect/schema/SchemaAOTCompiler/Build` (subpath-only) prepares flipped and type-side ASTs and writes self-installing ESM; keep in `sideEffects`

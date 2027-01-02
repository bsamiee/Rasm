# [SCHEMA]

## [01]-[DOMAIN_DECLARATIONS]

Records start as `Schema.Struct` values, and a class adds a brand, members, or a type callers name:

```ts
import { Array, Number, Schema, Struct } from 'effect';

const Line = Schema.Struct({ title: Schema.NonEmptyString, quantity: Schema.Natural });

class Invoice extends Schema.Opaque<Invoice, { readonly Invoice: unique symbol }>()(
    Schema.Struct({
        id: Schema.NonEmptyString.pipe(Schema.brand('InvoiceId')),
        lines: Schema.NonEmptyArray(Line),
        note: Schema.optionalKey(Schema.String),
    }),
) {
    static readonly Patch = Invoice.mapFields(Struct.map(Schema.optionalKey));
    static readonly quantity = (invoice: Invoice) => Number.sumAll(Array.map(invoice.lines, Struct.get('quantity')));
}
```

- `Schema.Struct` values read as `typeof Line.Type`, and derived schemas and operations of a class sit in its statics
- `Schema.Opaque` stays structural until its brand argument holds a `unique symbol` key, then only `make` and decoders produce the type
- `Schema.Class` and `Schema.TaggedClass` construct instances for values read by member or `instanceof`
- `Base.extend<Self>('Sub')({ … })` gives a subclass its own `Type`, `{}` adding methods alone, while plain `extends Base` decodes to `Base`

## [02]-[MODELS_AND_VARIANTS]

`Model.Class` derives database and JSON schemas of one entity, and `VariantSchema.make` derives views under other names:

```ts
import { Schema } from 'effect';
import { Model, VariantSchema } from 'effect/schema';

class Document extends Model.Class<Document>('Document')({
    id: Model.GeneratedByDb(Schema.Int),
    externalId: Model.UuidV7Insert(Schema.String.pipe(Schema.brand('DocumentId'))),
    title: Schema.NonEmptyString,
    token: Model.Sensitive(Schema.Redacted(Schema.String)),
    summary: Model.FieldOption(Schema.String),
    createdAt: Model.DateTimeInsert,
    updatedAt: Model.DateTimeUpdate,
}) {}

const Views = VariantSchema.make({ variants: ['staff', 'guest'], defaultVariant: 'guest' });
const Profile = Views.Struct({ name: Schema.NonEmptyString, salary: Views.FieldOnly(['staff'])(Schema.Finite) });
const Staff = Views.extract(Profile, 'staff');
```

- `Document` itself is the select schema, beside `insert`, `update`, `json`, `jsonCreate`, and `jsonUpdate`
- `GeneratedByDb` leaves `insert` and `update`, `GeneratedByApp` leaves `jsonCreate` and `jsonUpdate`, and `Sensitive` leaves every JSON schema
- `FieldOption` reads `NULL` in database schemas and an absent or `null` key in JSON ones, both as `Option`
- `DateTimeInsert`, `DateTimeUpdate`, and `UuidV7Insert` fill their value at `insert`, and `Model.Override` supplies one explicitly
- `VariantSchema.Overrideable` builds such a defaulted field for variants of its own

## [03]-[UNIONS_AND_RECURSION]

`Schema.TaggedUnion` declares a closed union from its cases, and `Schema.suspend` breaks a recursive reference:

```ts
import { Schema } from 'effect';

const Event = Schema.TaggedUnion({
    Created: { at: Schema.DateTimeUtc },
    Renamed: { title: Schema.NonEmptyString },
    Archived: {},
});
const headline = Event.match({ Created: () => 'created', Renamed: ({ title }) => title, Archived: () => 'archived' });

class Folder extends Schema.Opaque<Folder>()(
    Schema.Struct({ name: Schema.NonEmptyString, children: Schema.Array(Schema.suspend((): Schema.Codec<Folder> => Folder)) }),
) {}
```

- Unions expose `cases`, `guards`, `isAnyOf`, `match`, and `matchOrElse`, and a repeated tag throws at declaration
- `Schema.Union([A, B]).pipe(Schema.toTaggedUnion('kind'))` derives the same members over another key
- `Schema.suspend` callbacks annotate their return type, which keeps `.fields` and `.make` on the outer struct

## [04]-[OPTIONALITY_AND_DEFAULTS]

Under `exactOptionalPropertyTypes` each constructor treats an omitted key, `undefined`, and `make` input differently:

| [INDEX] | [CONSTRUCTOR]                   | [ABSENT_KEY]    | [UNDEFINED_VALUE] | [MAKE_INPUT] |
| :-----: | :------------------------------ | :-------------- | :---------------- | :----------- |
|  [01]   | `Schema.optionalKey(S)`         | Stays absent    | Rejected          | Optional     |
|  [02]   | `Schema.optional(S)`            | Stays absent    | Kept              | Optional     |
|  [03]   | `Schema.UndefinedOr(S)`         | Rejected        | Kept              | Required     |
|  [04]   | `Schema.NullOr(S)`              | Rejected        | Rejected          | Required     |
|  [05]   | `Schema.withDecodingDefaultKey` | Decodes default | Rejected          | Required     |
|  [06]   | `Schema.withDecodingDefault`    | Decodes default | Decodes default   | Required     |
|  [07]   | `Schema.withConstructorDefault` | Rejected        | Rejected          | Optional     |

- `S.pipe(Schema.withDecodingDefaultKey(Effect.succeed(encoded)))` makes the key optional itself, taking no inner `optionalKey`
- `{ encodingStrategy: 'omit' }` on a decoding default leaves the key out of encoded output
- `Schema.withDecodingDefaultType` and `withDecodingDefaultTypeKey` take the default as a decoded value
- `Schema.OptionFromOptionalKey` and `Schema.OptionFromNullOr` decode absence straight into `Option<A>`

## [05]-[TRANSFORMATIONS_AND_GETTERS]

`Schema.decodeTo` joins a wire and a domain schema by a transformation, and `Schema.TemplateLiteralParser` decodes a structured string into its typed parts:

```ts
import { Schema, SchemaTransformation } from 'effect';

const Slug = Schema.String.pipe(
    Schema.decodeTo(
        Schema.NonEmptyString,
        SchemaTransformation.trim().pipe(SchemaTransformation.composeTransformation(SchemaTransformation.toLowerCase())),
    ),
);

const Release = Schema.TemplateLiteralParser([
    'v',
    Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural)),
    '-',
    Schema.Literals(['alpha', 'beta']),
]);
```

- Wire forms with a named codec take it directly (`Schema.DurationFromString`, `ByteSizeFromString`, `DateTimeUtcFromString`, `URLFromString`)
- `SchemaGetter` steps build one direction each (`parseJson`, `splitKeyValue`, `decodeBase64`, `transformEffect`), and `forbidden` closes one
- `Schema.fromJsonString(S)` decodes JSON text, and `Schema.toCodecJson(S)` encodes any schema to JSON values
- One schema derives `toEquivalence`, `toFormatter`, `toJsonSchemaDocument`, `toStandardSchemaV1`, and `toStandardJSONSchemaV1`
- Input typed as `Encoded` takes `decodeEffect`, `decodeResult`, or `decodeSync`, `unknown` input the `decodeUnknown*` form
- Decoded values handed to a library that takes their schema pass `Schema.toType(S)`, as `S` runs its wire codec over them again
- Plain membership checks read a `ReadonlySet` of the literals in place of `Schema.is` over `Schema.Literals`
- Foreign instances validate through `Schema.instanceOf(HostClass)`, or `Schema.declare(isHostValue)` without a shared constructor

## [06]-[SCHEMA_COMPILATION]

Compiled parsers speed up hot codecs through one registry, schema definitions unchanged:

| [INDEX] | [STRATEGY]     | [ENTRY]                                           | [BEHAVIOR]                                            |
| :-----: | :------------- | :------------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Global JIT     | `import 'effect/schema/SchemaJITCompiler/enable'` | Compiles each AST lazily, interpreting without `eval` |
|  [02]   | Per-schema JIT | `SchemaJITCompiler.enable(S.ast)`                 | Compiles one AST and its dependencies                 |
|  [03]   | AOT codegen    | `SchemaAOTCompiler.compile(targets)`              | Returns module source exporting `install(asts)`       |
|  [04]   | AOT build      | `effect/schema/SchemaAOTCompiler/Build`           | Writes a module installing decoders on import         |
|  [05]   | Custom parser  | `SchemaCompiler.set(S.ast, decoder)`              | Registers a hand-written `CompiledDecoder`            |

- Compilers install before first use, as a parser keeps the entry it captured
- `enable` and `compile` take encoding as `SchemaAST.flip(S.ast)` and construction as `SchemaAST.toType(S.ast)`, each a target of its own
- AOT modules regenerate on each schema or `effect` change, and the `Build` module stays listed in `sideEffects`

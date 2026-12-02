import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, Option, Record, Schema, Stream } from 'effect';
import { Ndjson } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

class DocumentationRow extends Schema.Opaque<DocumentationRow, { readonly brand: unique symbol }>()(
    Schema.Struct({
        name: Schema.String,
        description: Schema.NullOr(Schema.String),
        properties: Schema.Array(Schema.Struct({ Name: Schema.String, Type: Schema.String, Access: Schema.Literals(['R', 'RW']).transform([true, false]), 'Min Version': Schema.String, Description: Schema.String })),
        methods: Schema.Array(Schema.Struct({ name: Schema.String, returns: Schema.NullOr(Schema.String), since: Schema.NullOr(Schema.String), description: Schema.NullOr(Schema.String), parameters: Schema.Array(Schema.Struct({ Name: Schema.String, Type: Schema.String, Description: Schema.String })) })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readMethod = (each: DocumentationRow['methods'][number]) =>
    Declaration.Method.make({
        name: each.name,
        description: Option.fromNullOr(each.description),
        type: Option.fromNullOr(each.returns),
        version: Option.fromNullOr(each.since),
        parameters: Array.map(each.parameters, (argument) => Declaration.Parameter.make({ name: argument.Name, description: Declaration.trim(argument.Description), type: Declaration.trim(argument.Type) })),
    });
const readDocuments = (rows: string) =>
    Stream.make(rows).pipe(
        Stream.pipeThroughChannel(Ndjson.decodeSchemaString(DocumentationRow)()),
        Stream.filter(({ properties, methods }) => Array.isReadonlyArrayNonEmpty(properties) || Array.isReadonlyArrayNonEmpty(methods)),
        Stream.map(({ name, description, properties, methods }) => {
            const fields = Array.map(properties, (each) => Declaration.Field.make({ name: each.Name, description: Declaration.trim(each.Description), type: Declaration.trim(each.Type), version: Declaration.trim(each['Min Version']), readonly: each.Access }));
            return [name, Declaration.cases.Class.make({ name, description: Option.fromNullOr(description), parents: [], constructible: false, fields, methods: Array.map(methods, readMethod) })] as const;
        }),
        Stream.runCollect,
        Effect.map((entries) => Declaration.catalogOf(Record.fromEntries(entries))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readDocuments };

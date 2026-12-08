import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, Option, Record, Schema, SchemaGetter, Stream, String } from 'effect';
import { Ndjson } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const TrimmedText = Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding }));
const DocumentationRow = Schema.Struct({
    name: Schema.String,
    description: Schema.OptionFromNullOr(Schema.String),
    properties: Schema.Array(Schema.Struct({ Name: Schema.String, Type: TrimmedText, Access: Schema.Literals(['R', 'RW']).transform([true, false]), 'Min Version': TrimmedText, Description: TrimmedText })),
    methods: Schema.Array(
        Schema.Struct({ name: Schema.String, returns: Schema.OptionFromNullOr(Schema.String), since: Schema.OptionFromNullOr(Schema.String), description: Schema.OptionFromNullOr(Schema.String), parameters: Schema.Array(Schema.Struct({ Name: Schema.String, Type: TrimmedText, Description: TrimmedText })) }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readDocuments = (rows: string) =>
    Stream.make(rows).pipe(
        Stream.pipeThroughChannel(Ndjson.decodeSchemaString(DocumentationRow)()),
        Stream.filter(({ properties, methods }) => Array.isReadonlyArrayNonEmpty(properties) || Array.isReadonlyArrayNonEmpty(methods)),
        Stream.map(({ name, description, properties, methods }) => {
            const fields = Array.map(properties, (each) => Declaration.Field.make({ name: each.Name, description: each.Description, type: each.Type, version: each['Min Version'], readonly: each.Access }));
            return [
                name,
                Declaration.cases.Class.make({
                    name,
                    description,
                    parents: [],
                    constructible: false,
                    fields,
                    methods: Array.map(methods, (each) =>
                        Declaration.Method.make({
                            name: each.name,
                            description: each.description,
                            type: each.returns,
                            version: each.since,
                            parameters: Array.map(each.parameters, (argument) => Declaration.Parameter.make({ name: argument.Name, description: argument.Description, type: argument.Type })),
                        }),
                    ),
                }),
            ] as const;
        }),
        Stream.runCollect,
        Effect.map((entries) => Declaration.catalog(Record.fromEntries(entries))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readDocuments };

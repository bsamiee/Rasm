import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, Record, Schema, Stream } from 'effect';
import { Ndjson } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.OptionFromNullOr(Schema.String);
const Typed = { Name: Schema.String, Type: Declaration.TrimmedText, Description: Declaration.TrimmedText };
const Page = Schema.Struct({
    name: Schema.String,
    description: Text,
    properties: Schema.Array(Schema.Struct({ ...Typed, Access: Schema.Literals(['R', 'RW']).transform([true, false]), 'Min Version': Declaration.TrimmedText })),
    methods: Schema.Array(Schema.Struct({ name: Schema.String, returns: Text, since: Text, description: Text, parameters: Schema.Array(Schema.Struct(Typed)) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const AfterEffectsDeclarations = {
    decode: (reference: string) =>
        Stream.make(reference).pipe(
            Stream.pipeThroughChannel(Ndjson.decodeSchemaString(Page)()),
            Stream.filter(({ properties, methods }) => properties.length + methods.length > 0),
            Stream.runCollect,
            Effect.map((pages) =>
                Declaration.catalog(
                    Record.fromIterableWith(pages, ({ name, description, properties, methods }) => [
                        name,
                        Declaration.cases.Class.make({
                            name,
                            description,
                            parents: [],
                            constructible: false,
                            fields: Array.map(properties, (each) => Declaration.Field.make({ name: each.Name, description: each.Description, type: each.Type, version: each['Min Version'], readonly: each.Access })),
                            methods: Array.map(methods, ({ returns, since, parameters, ...method }) => Declaration.Method.make({ ...method, type: returns, version: since, parameters: Array.map(parameters, (each) => Declaration.Parameter.make({ name: each.Name, description: each.Description, type: each.Type })) })),
                        }),
                    ]),
                ),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsDeclarations };

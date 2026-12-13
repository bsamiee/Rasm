import { Effect, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Toml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const Pyproject = {
    file: 'pyproject.toml',
    schema: Schema.String.pipe(
        Schema.decodeTo(Schema.Unknown, {
            decode: SchemaGetter.transformEffect((text) => Result.match(Toml.parse(text), { onSuccess: Effect.succeed, onFailure: (error) => Effect.fail(new SchemaIssue.InvalidValue({ message: error.message })) })),
            encode: SchemaGetter.forbiddenEncoding,
        }),
        Schema.decodeTo(
            Schema.Struct({
                project: Schema.optionalKey(
                    Schema.Struct({
                        name: Schema.NonEmptyString,
                        version: Schema.optionalKey(Schema.NonEmptyString),
                        'import-names': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
                        'import-namespaces': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
                        scripts: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey),
                    }),
                ),
            }),
        ),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

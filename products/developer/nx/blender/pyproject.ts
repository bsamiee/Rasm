import { Effect, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])));

class Pyproject extends Schema.Opaque<Pyproject>()(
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
        tool: Schema.optionalKey(Schema.Struct({ uv: Schema.optionalKey(Schema.Struct({ workspace: Schema.optionalKey(Schema.Struct({ members: Strings, exclude: Strings })) })) })),
    }),
) {
    static readonly file = 'pyproject.toml';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

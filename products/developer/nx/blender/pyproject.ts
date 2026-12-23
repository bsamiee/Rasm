import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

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
    }),
) {
    static readonly file = 'pyproject.toml';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

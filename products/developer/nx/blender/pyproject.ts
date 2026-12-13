import { NxError } from '@rasm/nx/errors';
import { Effect, Schema } from 'effect';
import { Toml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

class Pyproject extends Schema.Class<Pyproject, { readonly brand: unique symbol }>('Pyproject')({
    project: Schema.optionalKey(
        Schema.Struct({
            name: Schema.NonEmptyString,
            version: Schema.optionalKey(Schema.NonEmptyString),
            'import-names': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
            'import-namespaces': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
            scripts: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey),
        }),
    ),
}) {
    static readonly file = 'pyproject.toml';
    static readonly parse = (text: string, file: string) => Effect.fromResult(Toml.parse(text)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Pyproject)), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

import { NxError } from '@rasm/nx/errors';
import { Effect, Schema } from 'effect';
import { Toml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

class Pyproject extends Schema.Class<Pyproject, { readonly brand: unique symbol }>('Pyproject')({
    project: Schema.optionalKey(Schema.Struct({ name: Schema.NonEmptyString, scripts: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey) })),
    'dependency-groups': Schema.optionalKey(Schema.Struct({ blender: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })),
}) {
    static readonly file = 'pyproject.toml';
    static readonly parse = (text: string, file: string) => Effect.fromResult(Toml.parse(text)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Pyproject)), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

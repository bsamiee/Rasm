import { Effect, Schema } from 'effect';
import { Toml } from 'effect/encoding';
import { BlenderError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Pyproject extends Schema.Class<Pyproject>('Pyproject')({
    project: Schema.optionalKey(Schema.Struct({ name: Schema.NonEmptyString })),
    'dependency-groups': Schema.optionalKey(Schema.Struct({ blender: Schema.optionalKey(Schema.Array(Schema.Unknown)) })),
}) {
    static readonly file = 'pyproject.toml';
    static readonly parse = (text: string, file: string) => Effect.fromResult(Toml.parse(text)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Pyproject)), Effect.mapError(BlenderError.of({ _tag: 'Undecodable' }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pyproject };

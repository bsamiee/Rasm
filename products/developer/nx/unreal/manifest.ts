import { NxError } from '@rasm/nx/errors';
import { Effect, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Opaque<Manifest>()(
    Schema.Struct({
        EngineAssociation: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
        AdditionalPluginDirectories: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        VersionName: Schema.optionalKey(Schema.String),
        EngineVersion: Schema.optionalKey(Schema.String),
        FabURL: Schema.optionalKey(Schema.String),
        Installed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        Plugins: Schema.Struct({ name: Schema.String, enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' }), Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        Modules: Schema.Struct({ Name: Schema.String, Type: Schema.optionalKey(Schema.String), ...Struct.Record(['PlatformAllowList', 'PlatformDenyList'], Schema.String.pipe(Schema.Array, Schema.optionalKey)) }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        nx: Schema.Struct({ packages: Schema.Record(Schema.String, Schema.Struct({ project: Schema.String, target: Schema.optionalKey(Schema.String), configuration: Schema.optionalKey(Schema.String) })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
) {
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(Manifest));
    static readonly read = (text: string, file: string) => Manifest.#decode(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };

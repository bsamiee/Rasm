import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const PackageFolder = NxWorkspace.Root.check(Schema.makeFilter((folder) => folder !== '.' && NxWorkspace.isContained(folder), { expected: 'a folder inside the plug-in' }));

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
        nx: Schema.Struct({ packages: Schema.Record(PackageFolder, Schema.Struct({ root: NxWorkspace.Root, configuration: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('unreal'))) })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
) {
    static readonly Json = Schema.fromJsonString(Manifest);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };

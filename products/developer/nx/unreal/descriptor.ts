import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Function, flow, Schema, SchemaTransformation, Struct } from 'effect';
import { Ini } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

const Strings = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const PackageFolder = NxWorkspace.Root.check(Schema.makeFilter((folder) => folder !== '.' && NxWorkspace.isContained(folder), { expected: 'a folder inside the plug-in' }));
const PackageRoot = NxWorkspace.Root.check(Schema.makeFilter(NxWorkspace.isWorkspacePath, { expected: 'a workspace folder' }));

class UnrealDescriptor extends Schema.Opaque<UnrealDescriptor>()(
    Schema.Struct({
        EngineAssociation: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
        AdditionalPluginDirectories: NxWorkspace.listOf(Schema.String),
        SupportedTargetPlatforms: Strings,
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        ...Struct.Record(['VersionName', 'EngineVersion', 'FabURL'], Schema.optionalKey(Schema.String)),
        Installed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        Plugins: NxWorkspace.listOf(Schema.Struct({ name: Schema.String, enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' }))),
        Modules: NxWorkspace.listOf(Schema.Struct({ Name: Schema.String, Type: Schema.optionalKey(Schema.String), ...Struct.Record(['PlatformAllowList', 'PlatformDenyList'], Strings) })),
        nx: Schema.Struct({ packages: Schema.Record(PackageFolder, Schema.Struct({ root: PackageRoot, configuration: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('unreal'))) })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
) {
    static readonly stripBom = (text: string) => text.replace(/^\u{FEFF}/v, '');
    static readonly fromJson = <S extends Schema.Top>(schema: S) => Schema.String.pipe(Schema.decodeTo(Schema.fromJsonString(schema), SchemaTransformation.transform({ decode: UnrealDescriptor.stripBom, encode: Function.identity })));
    static readonly parseIni = flow(UnrealDescriptor.stripBom, Ini.parse);
    static readonly Json = UnrealDescriptor.fromJson(UnrealDescriptor);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnrealDescriptor };

import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect, Schema } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) })) {}

const PluginManifest = Schema.fromJsonString(
    Schema.Struct({
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        VersionName: Schema.NonEmptyString,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = (text: string, file: string) => Schema.decodeEffect(PluginManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} states no VersionName`)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnrealVersionActions: versionActions['Class'] = versionActions({
    options: Options,
    manifests: (actions, { manifest }) => [manifest ?? `${actions.projectGraphNode.name}.uplugin`],
    readVersion: ({ text, file }) => Effect.map(decodeManifest(text, file), ({ VersionName }) => VersionName),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, newVersion) {
        const { Version } = yield* decodeManifest(text, file);
        const nextBuild = Version + 1;
        const options = { formattingOptions: versionActions.detectJsonFormatting(text) };
        const withName = applyEdits(text, modify(text, ['VersionName'], newVersion, options));
        const updated = applyEdits(withName, modify(withName, ['Version'], nextBuild, options));
        const { Version: rereadBuild, VersionName: reread } = yield* decodeManifest(updated, file);
        yield* reread === newVersion ? Effect.void : Effect.fail(new Cause.UnknownError(reread, `${file} states version ${reread} once ${newVersion} is written`));
        yield* rereadBuild === nextBuild ? Effect.void : Effect.fail(new Cause.UnknownError(rereadBuild, `${file} states build ${rereadBuild} once ${nextBuild} is written`));
        return updated;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

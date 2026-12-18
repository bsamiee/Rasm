import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Released = Schema.fromJsonString(Schema.Struct({ Version: Manifest.fields.Version, VersionName: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnrealVersionActions: versionActions['Class'] = versionActions({ options: Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) }), manifests: (actions, { manifest }) => [manifest ?? `${actions.projectGraphNode.name}.uplugin`], decode: ({ text, file }) => NxWorkspace.decode(Released, file)(text) })(
    {
        readVersion: ({ manifest }) => Effect.succeed(manifest.VersionName),
        writeVersion: ({ text, manifest }, version) =>
            Effect.succeed(
                NxWorkspace.editJson(text, [
                    [['VersionName'], version],
                    [['Version'], manifest.Version + 1],
                ]),
            ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

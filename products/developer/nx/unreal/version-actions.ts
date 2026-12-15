import { NxError } from '@rasm/nx/errors';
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
        writeVersion: ({ text, file, manifest }, VersionName) => {
            const Version = manifest.Version + 1;
            const written = NxWorkspace.editJson(text, [
                [['VersionName'], VersionName],
                [['Version'], Version],
            ]);
            return NxWorkspace.decode(
                Released,
                file,
            )(written).pipe(
                Effect.filterOrFail(
                    (decoded) => decoded.Version === Version,
                    (decoded) => NxError.of({ _tag: 'Mismatch', field: 'Version', expected: `${Version}`, actual: `${decoded.Version}` }, file),
                ),
                Effect.as(written),
            );
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const Released = Schema.fromJsonString(Schema.Struct({ Version: Manifest.fields.Version, VersionName: Schema.NonEmptyString }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const UnrealVersionActions: versionActions['Class'] = versionActions({ options: Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) }), manifests: (actions, { manifest }) => [manifest ?? `${actions.projectGraphNode.name}.uplugin`], decode: ({ text, file }) => NxWorkspace.decode(Released, file)(text) })(
    {
        readVersion: ({ manifest }) => Effect.succeed(manifest.VersionName),
        writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, version) {
            const next = manifest.Version + 1;
            const written = NxWorkspace.editJson(text, [
                [['VersionName'], version],
                [['Version'], next],
            ]);
            const { Version } = yield* NxWorkspace.decode(Released, file)(written);
            return Version === next ? written : yield* NxError.of({ _tag: 'Mismatch', field: 'Version', expected: `${next}`, actual: `${Version}` }, file);
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

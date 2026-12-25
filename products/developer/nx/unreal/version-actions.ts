import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const Released = Manifest.fromJson(Schema.Struct({ Version: Manifest.fields.Version, VersionName: Schema.NonEmptyString }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const UnrealVersionActions = versionActions({ options: Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) }), manifests: ({ manifest }, { projectGraphNode }) => [manifest ?? `${projectGraphNode.name}.uplugin`], manifest: Released })({
    readVersion: ({ manifest }) => manifest.VersionName,
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, version) {
        const next = manifest.Version + 1;
        const written = NxWorkspace.editJson(text, [
            [['VersionName'], version],
            [['Version'], next],
        ]);
        const { Version } = yield* NxWorkspace.decode(Released, file)(written);
        return Version === next ? written : yield* NxError.of({ _tag: 'Mismatch', field: 'Version', expected: `${next}`, actual: `${Version}` }, file);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

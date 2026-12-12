import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Effect, Record, Schema } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Released = Schema.fromJsonString(Schema.Struct({ Version: Manifest.fields.Version, VersionName: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnrealVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) }),
    manifests: (actions, { manifest }) => [manifest ?? `${actions.projectGraphNode.name}.uplugin`],
    decode: ({ text, file }) => Schema.decodeEffect(Released)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file))),
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest.VersionName),
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, version, { confirm }) {
        const Version = manifest.Version + 1;
        const written = yield* confirm({ text: Record.reduce({ VersionName: version, Version }, text, (edited, value, field) => applyEdits(edited, modify(edited, [field], value, {}))), file }, version);
        return written.manifest.Version === Version ? written.text : yield* NxError.of({ _tag: 'Mismatch', field: 'Version', expected: `${Version}`, actual: `${written.manifest.Version}` }, file);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

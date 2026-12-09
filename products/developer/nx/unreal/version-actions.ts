import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Effect, Record, Schema, Struct } from 'effect';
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
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, version, { decode }) {
        const written = { VersionName: version, Version: manifest.Version + 1 };
        const updated = Record.reduce(written, text, (edited, value, field) => applyEdits(edited, modify(edited, [field], value, {})));
        const reread = yield* decode({ text: updated, file });
        yield* Effect.forEach(Struct.keys(written), (field) => NxError.of({ _tag: 'Mismatch', field, expected: `${written[field]}`, actual: `${reread[field]}` }, file).pipe(Effect.when(Effect.succeed(reread[field] !== written[field]))), { discard: true });
        return updated;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

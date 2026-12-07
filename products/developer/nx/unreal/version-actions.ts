import { versionActions } from '@rasm/nx/version-actions';
import { Effect, Record, Schema, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { UnrealError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString) })) {}

const Released = Schema.fromJsonString(Schema.Struct({ Version: Manifest.fields.Version, VersionName: Schema.NonEmptyString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (text: string, file: string) => Schema.decodeEffect(Released)(text).pipe(Effect.mapError(UnrealError.of({ _tag: 'Undecodable' }, file)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnrealVersionActions: versionActions['Class'] = versionActions({
    options: Options,
    manifests: (actions, { manifest }) => [manifest ?? `${actions.projectGraphNode.name}.uplugin`],
    readVersion: ({ text, file }) => Effect.map(read(text, file), Struct.get('VersionName')),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, version) {
        const written = { VersionName: version, Version: (yield* read(text, file)).Version + 1 };
        const options = { formattingOptions: versionActions.detectJsonFormatting(text) };
        const updated = Record.reduce(written, text, (edited, value, field) => applyEdits(edited, modify(edited, [field], value, options)));
        const reread = yield* read(updated, file);
        yield* Effect.forEach(Struct.keys(written), (field) => Effect.when(UnrealError.of({ _tag: 'Mismatch', field, written: written[field], read: reread[field] }, file)(), Effect.succeed(reread[field] !== written[field])), { discard: true });
        return updated;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UnrealVersionActions;

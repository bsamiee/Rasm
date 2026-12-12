import { versionActions } from '@rasm/nx/release/version-actions';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, Schema, SemVer, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { locateManifests } from '#/locate-manifests';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({}),
    manifests: [UxpManifest.file],
    decode: ({ text, file }) => locateManifests.decode(file)(text),
})({
    readVersion: ({ manifest }) => manifest.version.pipe(SemVer.format, Effect.succeed),
    readRegistry: () => Effect.succeed({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, next, { confirm }) {
        const version = yield* versionActions.requireStableSemver(next, file);
        return yield* Effect.map(confirm({ text: applyEdits(text, modify(text, ['version'], version, {})), file }, version), Struct.get('text'));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;

import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, Schema, SemVer } from 'effect';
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
    writeVersion: Effect.fnUntraced(function* ({ text, file }, next, { decode }) {
        const normalized = yield* versionActions.requireStableSemver(next, file);
        const written = applyEdits(text, modify(text, ['version'], normalized, {}));
        return yield* decode({ text: written, file }).pipe(
            Effect.map(({ version }) => SemVer.format(version)),
            Effect.filterOrFail(
                (stated) => stated === normalized,
                (stated) => NxError.of({ _tag: 'Mismatch', field: 'version', expected: normalized, actual: stated }, file),
            ),
            Effect.as(written),
        );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;

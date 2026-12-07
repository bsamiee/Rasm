import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect, Schema, SemVer } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { Uxp } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpVersionActions: versionActions['Class'] = versionActions({
    manifests: [Uxp.MANIFEST_FILE],
    readVersion: ({ text, file }) =>
        Schema.decodeEffect(Uxp.ManifestJson)(text).pipe(
            Effect.mapBoth({
                onSuccess: ({ version }) => SemVer.format(version),
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
            }),
        ),
    readRegistry: () => Effect.succeed({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, next) {
        const normalized = yield* versionActions.requireStableSemver(next, file);
        const written = applyEdits(text, modify(text, ['version'], normalized, { formattingOptions: versionActions.detectJsonFormatting(text) }));
        const { version } = yield* Schema.decodeEffect(Uxp.ManifestJson)(written).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode after writing ${normalized}`)));
        const actual = SemVer.format(version);
        return actual === normalized ? written : yield* new Cause.UnknownError(actual, `${file} states version ${actual} once ${normalized} is written`);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;

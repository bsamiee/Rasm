import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect, Schema, SemVer } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { Uxp } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpVersionActions: ReturnType<typeof versionActions> = versionActions({
    manifests: [Uxp.MANIFEST_FILE],
    readVersion: (text, file) =>
        Schema.decodeEffect(Uxp.Manifest)(text).pipe(
            Effect.mapBoth({
                onSuccess: ({ version }) => SemVer.format(version),
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
            }),
        ),
    readRegistry: () => Effect.succeed({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: Effect.fnUntraced(function* (text, next, file) {
        const normalized = yield* versionActions.requireStableSemver(next, file);
        const written = applyEdits(text, modify(text, ['version'], normalized, { formattingOptions: versionActions.detectJsonFormatting(text) }));
        const { version } = yield* Schema.decodeEffect(Uxp.Manifest)(written).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode after writing ${normalized}`)));
        const actual = SemVer.format(version);
        if (actual !== normalized) {
            return yield* new Cause.UnknownError(actual, `${file} states version ${actual} once ${normalized} is written`);
        }
        return written;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;

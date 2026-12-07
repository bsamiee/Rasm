import { versionActions } from '@rasm/nx/version-actions';
import { Effect, SemVer } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { UxpError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpVersionActions: versionActions['Class'] = versionActions({
    manifests: [Manifest.file],
    readVersion: ({ text, file }) => Effect.map(Manifest.decode(file)(text), ({ version }) => SemVer.format(version)),
    readRegistry: () => Effect.succeed({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, next) {
        const normalized = yield* versionActions.requireStableSemver(next, file);
        const written = applyEdits(text, modify(text, ['version'], normalized, { formattingOptions: versionActions.detectJsonFormatting(text) }));
        return yield* Manifest.decode(file)(written).pipe(
            Effect.map(({ version }) => SemVer.format(version)),
            Effect.filterOrFail(
                (stated) => stated === normalized,
                (stated) => UxpError.of({ _tag: 'Shadowed', written: normalized, stated }, file)(),
            ),
            Effect.as(written),
        );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;

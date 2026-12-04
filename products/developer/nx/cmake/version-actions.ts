import { versionActions } from '@rasm/nx/versioning';
import { Cause, Effect, SemVer } from 'effect';
import { findVersion, MANIFEST } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CmakeVersionActions = versionActions(import.meta.url, {
    manifest: MANIFEST,
    read: ({ text, file }) => Effect.map(findVersion(text, file), ({ value: currentVersion }) => ({ currentVersion })),
    write: Effect.fnUntraced(function* ({ text, file }, version) {
        yield* Effect.fromResult(SemVer.parse(version)).pipe(
            Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${file}: project(VERSION) takes major.minor.patch alone, not ${version}`)),
        );
        const { start, end } = yield* findVersion(text, file);
        return { [file]: `${text.slice(0, start)}${version}${text.slice(end)}` };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CmakeVersionActions;

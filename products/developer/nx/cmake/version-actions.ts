import { versionActions } from '@rasm/nx/versioning';
import { Cause, Effect, SemVer, Struct } from 'effect';
import { findVersion, MANIFEST } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

class CmakeVersionActions extends versionActions({
    manifest: MANIFEST,
    read: (text, at) => Effect.map(findVersion(text, at), Struct.get('value')),
    write: Effect.fnUntraced(function* (text, version, at) {
        yield* Effect.fromResult(SemVer.parse(version)).pipe(
            Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} takes a major.minor.patch version alone in project(VERSION), which ${version} is not`)),
        );
        const { start, end } = yield* findVersion(text, at);
        return `${text.slice(0, start)}${version}${text.slice(end)}`;
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default CmakeVersionActions;

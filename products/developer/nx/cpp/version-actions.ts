import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect } from 'effect';
import { cmakeLists } from '#/cmake-lists';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CppVersionActions: ReturnType<typeof versionActions> = versionActions({
    manifests: [cmakeLists.filename],
    readVersion: (text, file) => cmakeLists.findVersion(text, file).pipe(Effect.map(({ value }) => value)),
    writeVersion: Effect.fnUntraced(function* (text, newVersion, file) {
        const version = yield* versionActions.requireStableSemver(newVersion, file).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file}: project(VERSION) takes major.minor.patch alone, not ${newVersion}`)));
        const { start, end } = yield* cmakeLists.findVersion(text, file);
        return `${text.slice(0, start)}${version}${text.slice(end)}`;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

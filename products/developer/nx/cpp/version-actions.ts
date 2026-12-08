import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect, Schema, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CppVersionActions = versionActions({
    options: Schema.Struct({}),
    manifests: [CMakeLists.filename],
    readVersion: (manifest) => Effect.map(new CMakeLists(manifest).version, Struct.get('value')),
    writeVersion: Effect.fnUntraced(function* (manifest, newVersion) {
        const version = yield* versionActions.requireStableSemver(newVersion, manifest.file).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manifest.file}: project(VERSION) takes major.minor.patch alone, not ${newVersion}`)));
        const { start, end } = yield* new CMakeLists(manifest).version;
        return `${manifest.text.slice(0, start)}${version}${manifest.text.slice(end)}`;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

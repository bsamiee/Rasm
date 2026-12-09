import { versionActions } from '@rasm/nx/release/version-actions';
import { Cause, Effect, Schema } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CppVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({}),
    manifests: [CMakeLists.filename],
    decode: (source) => new CMakeLists(source).version,
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest.value),
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest: { start, end } }, newVersion) {
        const version = yield* versionActions.requireStableSemver(newVersion, file).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file}: project(VERSION) takes major.minor.patch only, not ${newVersion}`)));
        return `${text.slice(0, start)}${version}${text.slice(end)}`;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

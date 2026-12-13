import { CMakeLists } from '@rasm/nx/cmake-lists';
import { versionActions } from '@rasm/nx/version-actions';
import { Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CppVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({}),
    manifests: [CMakeLists.filename],
    decode: (source) => new CMakeLists(source).version,
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest.value),
    writeVersion: ({ text, file, manifest: { start, end } }, next) => Effect.map(versionActions.requireStableSemver(next, file), (version) => `${text.slice(0, start)}${version}${text.slice(end)}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

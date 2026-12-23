import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Effect, Schema } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const CppVersionActions: versionActions['Class'] = versionActions({ options: Schema.Struct({}), manifests: [CMakeLists.filename], decode: (source) => Effect.fromOption(new CMakeLists(source).version, () => new Cause.NoSuchElementError(`${source.file}: no VERSION in a project() call`)) })({
    readVersion: ({ manifest }) => Effect.succeed(manifest.value),
    writeVersion: ({ text, file, manifest: { start, end } }, next) => Effect.map(versionActions.requireStableSemver(next, file), (version) => `${text.slice(0, start)}${version}${text.slice(end)}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

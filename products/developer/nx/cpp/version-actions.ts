import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Effect, Schema } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const CppVersionActions = versionActions({ options: Schema.Struct({}), manifests: [CMakeLists.filename], manifest: (source) => Effect.fromOption(new CMakeLists(source).version, NxError.from({ _tag: 'Missing', expected: 'VERSION in a project() call' }, source.file)), stable: true })({
    readVersion: ({ manifest }) => manifest.value,
    writeVersion: ({ text, manifest: { start, end } }, version) => `${text.slice(0, start)}${version}${text.slice(end)}`,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default CppVersionActions;

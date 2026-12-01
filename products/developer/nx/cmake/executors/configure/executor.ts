import { executor, Words } from '@rasm/nx/runtime';
import { Effect, Schema } from 'effect';
import { configure } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const Configure = Schema.Struct({
    tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake runs' }),
    presets: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Configure presets cmake --preset runs in turn' }),
    __unparsed__: Words,
}).annotate({
    title: 'Configure',
    description: 'Configures a CMake tree under each configure preset in turn with cmake --preset, which installs the packages the preset states, and records each tree with the File API queries whose reply the graph reads, words after -- reaching each cmake --preset',
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Configure, function* ({ tree, presets, __unparsed__: words = [] }, context) {
    yield* Effect.forEach(presets, (preset) => configure(context.root, tree, preset, words), { discard: true });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Configure, execute };

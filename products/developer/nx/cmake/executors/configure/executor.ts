import { posix } from 'node:path';
import { executor, Words } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Record, Schema } from 'effect';
import { listed } from '#/targets';
import { configure, evaluated, PRESETS } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const Configure = Schema.Struct({
    tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake runs' }),
    presets: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Configure presets cmake --preset runs in turn' }),
    graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails where a configure lists a project the graph of the run lacks, as the run selected none of its tasks' }),
    __unparsed__: Words,
}).annotate({
    title: 'Configure',
    description: 'Configures a CMake tree under each configure preset in turn with cmake --preset, which installs the packages the preset states, and records each tree with the File API queries whose reply the graph reads, words after -- reaching each cmake --preset',
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Configure, function* ({ tree, presets, graphed, __unparsed__: words }, context) {
    yield* Effect.forEach(presets, (preset) => configure(context.root, tree, preset, words), { discard: true });
    if (graphed === true) {
        const roots = Record.values(context.projectGraph.nodes).map(({ data }) => data.root);
        const unselected = Array.difference(listed(yield* evaluated(context.root, posix.join(tree, PRESETS))), roots);
        yield* Effect.when(new Cause.UnknownError(undefined, `${unselected.join(', ')} joins the project graph with this configure, so this run selected no task of it and the next one does`), Effect.succeed(Array.isReadonlyArrayNonEmpty(unselected)));
    }
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Configure, execute };

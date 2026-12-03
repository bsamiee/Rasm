import { createProjectGraphAsync } from '@nx/devkit';
import { executor, UnparsedArguments } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Record, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder holding the presets file, relative to the workspace root, where cmake runs' }),
        presets: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Configure presets cmake --preset runs at once, each in its own build folder, a failed one stopping no other' }),
        graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails where the project graph holds a project after the configures that the graph of the run lacks, as the run selected none of its tasks' }),
        __unparsed__: UnparsedArguments,
    }).annotate({
        title: 'Configure',
        description: 'Configures a CMake tree under each configure preset at once with cmake --preset, which installs the packages the preset states, and records each tree with the File API queries whose reply the graph reads, words after -- reaching each cmake --preset',
    }),
    function* ({ tree, presets, graphed, __unparsed__: words }, context) {
        yield* Effect.validate(presets, (preset) => configure(context, tree, preset, words), { concurrency: 'unbounded', discard: true });
        if (graphed === true) {
            yield* Effect.promise(() => createProjectGraphAsync()).pipe(
                Effect.map(({ nodes }) => Array.difference(Record.keys(nodes), Record.keys(context.projectGraph.nodes))),
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (joined) => new Cause.UnknownError(joined, `${joined.join(', ')} joins the project graph with this configure, so this run selected no task of it and the next one does`)),
            );
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };

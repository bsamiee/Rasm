import { createProjectGraphAsync } from '@nx/devkit';
import { executor } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Record, Schema } from 'effect';
import { configure } from '#/file-api';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Configure presets run at once, a failed one stopping no other' }),
        graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails where a configure adds a project to the graph, as the run selected none of its tasks' }),
    }).annotate({
        description: 'Configures a CMake tree under each preset with cmake --preset, and records the File API replies the graph reads',
    }),
    function* ({ tree, presets, graphed, __unparsed__: words }, context) {
        yield* Effect.validate(presets, (preset) => configure(context, tree, preset, words), { concurrency: 'unbounded', discard: true });
        if (graphed === true) {
            yield* Effect.promise(() => createProjectGraphAsync()).pipe(
                Effect.map(({ nodes }) => Array.difference(Record.keys(nodes), Record.keys(context.projectGraph.nodes))),
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (joined) => new Cause.UnknownError(joined, `${joined.join(', ')}: added to the project graph by this configure, run again to select their tasks`)),
            );
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };

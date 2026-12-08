import { join } from 'node:path';
import { createProjectGraphAsync } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [MODELS] --------------------------------------------------------------------------

class PresetStep extends Schema.Opaque<PresetStep>()(
    Schema.Struct({
        configure: Schema.String.annotate({ description: 'Configure preset run first' }),
        build: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }),
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const cmake = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        applyFixes: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Applies exported clang-tidy YAML fixes from CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR with clang-apply-replacements after each build' }),
        graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails when configuring adds a project to the graph that this run did not select' }),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
    }).annotate({
        description: 'Configures CMake presets, records File API replies, optionally builds project targets, applies exported clang-tidy fixes, and runs follow-up commands',
    }),
    function* ({ tree, presets, commands = [], applyFixes = false, graphed = false, __unparsed__: words }, context) {
        const cwd = join(context.root, tree);
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const owed = (later: boolean) => (later ? [] : words);
        yield* Effect.validate(
            presets,
            Effect.fnUntraced(function* ({ configure, build }) {
                const { targets, fixesDirs } = yield* new CMakeTree({ workspaceRoot: context.root, tree }).configure(context.project.data.root, configure, owed(build !== undefined || applyFixes || commands.length > 0));
                yield* Effect.forEach(Array.fromNullishOr(build), (held) => Effect.flatMap(targets, (names) => run(['cmake', '--build', ...held, '--target', ...names, ...owed(applyFixes || commands.length > 0)], { cwd, ...stdio })));
                yield* Effect.filter(fixesDirs, (dir) => FileSystem.FileSystem.use((fs) => fs.exists(dir)), { concurrency: 'unbounded' }).pipe(
                    Effect.flatMap(Effect.forEach((dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(context.root, context.project.data.root), ...stdio }), { discard: true })),
                    Effect.when(Effect.succeed(applyFixes)),
                );
                yield* Effect.forEach(commands, (argv, index) => run([...argv, ...owed(index < commands.length - 1)], { cwd, ...stdio }));
            }),
            { ...(presets.every(({ build }) => build === undefined) && commands.length === 0 && !applyFixes && { concurrency: 'unbounded' }), discard: true },
        );
        yield* Effect.when(
            Effect.tryPromise({ try: () => createProjectGraphAsync(), catch: (cause) => new Cause.UnknownError(cause, 'Failed to recompute Nx project graph after CMake configure') }).pipe(
                Effect.map(({ nodes }) => Array.difference(Record.keys(nodes), Record.keys(context.projectGraph.nodes))),
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (joined) => new Cause.UnknownError(joined, `${joined.join(', ')}: added to the project graph by this configure, run again to select their tasks`)),
            ),
            Effect.succeed(graphed),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cmake };

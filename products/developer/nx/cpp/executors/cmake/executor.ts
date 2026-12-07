import { join } from 'node:path';
import { createProjectGraphAsync } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Record, Schema } from 'effect';
import { fileApi } from '#/file-api';

// --- [MODELS] --------------------------------------------------------------------------

class PresetStep extends Schema.Opaque<PresetStep>()(
    Schema.Struct({
        configure: Schema.String.annotate({ description: 'Configure preset run first' }),
        build: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyClangTidyFixes = Effect.fnUntraced(function* (fixesDirs: readonly string[], projectCwd: string, commandsCount: number, words: readonly string[], stdio: { readonly stdout: 'inherit'; readonly stderr: 'inherit' }) {
    const fs = yield* FileSystem.FileSystem;
    const existing = yield* Effect.filter(fixesDirs, (dir) => fs.exists(dir), { concurrency: 'unbounded' });
    yield* Effect.forEach(
        existing,
        (dir) => {
            const apply = ['clang-apply-replacements', '--format', '--style=file', dir] as const;
            return run(commandsCount === 0 ? [...apply, ...words] : apply, { cwd: projectCwd, ...stdio });
        },
        { discard: true },
    );
});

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
    function* ({ tree, presets, commands = [], applyFixes, graphed, __unparsed__: words }, context) {
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const configureOnly = presets.every(({ build }) => build === undefined) && commands.length === 0 && applyFixes !== true;
        yield* Effect.validate(
            presets,
            Effect.fnUntraced(function* ({ configure: preset, build }) {
                const treeCwd = join(context.root, tree);
                const forwardOnConfigure = build === undefined && commands.length === 0 && applyFixes !== true;
                const { targets, fixesDirs } = yield* fileApi.configure(context, tree, preset, forwardOnConfigure ? words : []);
                yield* build === undefined
                    ? Effect.void
                    : Effect.flatMap(targets, (names) => {
                          const built = ['cmake', '--build', ...build, '--target', ...names] as const;
                          return run(applyFixes !== true && commands.length === 0 ? [...built, ...words] : built, { cwd: treeCwd, ...stdio });
                      });
                yield* applyFixes === true ? applyClangTidyFixes(fixesDirs, join(context.root, context.project.data.root), commands.length, words, stdio) : Effect.void;
                yield* Effect.forEach(commands, (argv, index) => run(index === commands.length - 1 ? Array.appendAll(argv, words) : argv, { cwd: treeCwd, ...stdio }), { discard: true });
            }),
            { ...(configureOnly && { concurrency: 'unbounded' }), discard: true },
        );
        yield* graphed === true
            ? Effect.tryPromise({
                  try: () => createProjectGraphAsync(),
                  catch: (cause) => new Cause.UnknownError(cause, 'Failed to recompute Nx project graph after CMake configure'),
              }).pipe(
                  Effect.map(({ nodes }) => Array.difference(Record.keys(nodes), Record.keys(context.projectGraph.nodes))),
                  Effect.filterOrFail(Array.isReadonlyArrayEmpty, (joined) => new Cause.UnknownError(joined, `${joined.join(', ')}: added to the project graph by this configure, run again to select their tasks`)),
              )
            : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cmake };

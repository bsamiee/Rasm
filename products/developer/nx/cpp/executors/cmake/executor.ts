import { readdir } from 'node:fs/promises';
import { join, normalize, relative, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { parseArgs } from 'node:util';
import { createProjectGraphAsync, hashArray } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Formatter, type Option, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [MODELS] --------------------------------------------------------------------------

const InstalledFiles = Schema.NonEmptyString.check(Schema.makeFilter((file) => normalize(file) !== '.' && NxWorkspace.isContained(normalize(file)))).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const installMember = Effect.fnUntraced(function* (folder: string, { cwd, configured, flags }: { readonly cwd: string; readonly configured: Option.Option<string>; readonly flags: readonly string[] }) {
    const fs = yield* FileSystem.FileSystem;
    const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' }, component: { type: 'string' } } });
    const prefix = resolve(cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured, () => new Cause.NoSuchElementError(`${folder}: no CMake install prefix`)));
    const root = join(env['DESTDIR'] ?? '', prefix);
    const manifest = resolve(cwd, folder, 'CMakeFiles', `install-${hashArray([root, typeof values.component === 'string' ? values.component : ''])}.json`);
    const previous = yield* fs.readFileString(manifest).pipe(
        Effect.flatMap(Schema.decodeEffect(InstalledFiles)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
    );
    const stage = yield* fs.makeTempDirectoryScoped();
    const source = platform === 'win32' ? join(stage, 'payload') : join(stage, prefix);
    yield* run(['cmake', '--install', folder, ...flags, ...(platform === 'win32' ? ['--prefix', source] : [])], {
        cwd,
        stdout: 'inherit',
        stderr: 'inherit',
        env: { DESTDIR: platform === 'win32' ? '' : stage },
    });
    const entries = yield* Effect.tryPromise({ try: () => readdir(source, { recursive: true, withFileTypes: true }), catch: (cause) => new Cause.UnknownError(cause, `Could not enumerate the install tree for ${folder}`) });
    const members = entries
        .filter((entry) => !entry.isDirectory())
        .map(({ parentPath, name }) => relative(source, join(parentPath, name)))
        .toSorted();
    const record = join(stage, 'members.json');
    yield* fs.writeFileString(record, Formatter.formatJson(members));
    yield* install([...members.map((file) => [join(source, file), join(root, file)] as const), ...Array.difference(previous, members).map((file) => [undefined, join(root, file)] as const), [record, manifest]]);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCmake = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(CMakeTree.PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        installDirectory: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Configured build subdirectory whose install rules define the package' }),
        applyFixes: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Applies exported clang-tidy YAML fixes from CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR with clang-apply-replacements after each build' }),
        graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails when configuring adds a project to the graph that this run did not select' }),
        outputs: executor.outputs,
    }).annotate({
        description: 'Configures CMake presets, records File API replies, optionally builds project targets, applies exported clang-tidy fixes, and runs follow-up commands',
    }),
    function* ({ tree, presets, commands = [], installDirectory, applyFixes = false, graphed = false, __unparsed__: words }, context) {
        const cwd = join(context.root, tree);
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const owed = (later: boolean) => (later ? [] : words);
        const followsBuild = applyFixes || installDirectory !== undefined || commands.length > 0;
        const source = new CMakeTree({ workspaceRoot: context.root, tree });
        yield* source.exclusive(
            Effect.validate(
                presets,
                Effect.fnUntraced(function* ({ configure, build }) {
                    const { targets, fixesDirs, installPrefix } = yield* source.configure(context.project.data.root, configure, owed(build !== undefined || followsBuild));
                    yield* Effect.forEach(Array.fromNullishOr(build), (held) => Effect.flatMap(targets, (names) => run(['cmake', '--build', ...held, '--target', ...names, ...owed(followsBuild)], { cwd, ...stdio })));
                    if (applyFixes) {
                        yield* Effect.filter(fixesDirs, (dir) => FileSystem.FileSystem.use((fs) => fs.exists(dir)), { concurrency: 'unbounded' }).pipe(
                            Effect.flatMap(Effect.forEach((dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(context.root, context.project.data.root), ...stdio }), { discard: true })),
                        );
                    }
                    if (installDirectory !== undefined) {
                        yield* installMember(installDirectory, { cwd, configured: installPrefix, flags: owed(commands.length > 0) });
                    }
                    yield* Effect.forEach(commands, (argv, index) => run([...argv, ...owed(index < commands.length - 1)], { cwd, ...stdio }), { discard: true });
                }),
                { ...(presets.every(({ build }) => build === undefined) && !followsBuild && { concurrency: 'unbounded' }), discard: true },
            ),
        );
        if (graphed) {
            yield* Effect.tryPromise({ try: () => createProjectGraphAsync(), catch: (cause) => new Cause.UnknownError(cause, 'Failed to recompute Nx project graph after CMake configure') }).pipe(
                Effect.map(({ nodes }) => Array.difference(Record.keys(nodes), Record.keys(context.projectGraph.nodes))),
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (joined) => new Cause.UnknownError(joined, `${joined.join(', ')}: added to the project graph by this configure, run again to select their tasks`)),
            );
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCmake };

import { join, normalize, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { parseArgs } from 'node:util';
import { hashArray } from '@nx/devkit';
import { CMakeLists } from '@rasm/nx/cmake-lists';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Option, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [MODELS] --------------------------------------------------------------------------

const InstalledFiles = Schema.NonEmptyString.check(Schema.makeFilter((file) => normalize(file) !== '.' && NxWorkspace.isContained(normalize(file)))).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const installMember = Effect.fnUntraced(function* (folder: string, { cwd, configured, flags }: { readonly cwd: string; readonly configured: Option.Option<string>; readonly flags: readonly string[] }) {
    const fs = yield* FileSystem.FileSystem;
    const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' }, component: { type: 'string' } } });
    const prefix = resolve(cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, folder)));
    const root = join(env['DESTDIR'] ?? '', prefix);
    const manifest = resolve(cwd, folder, 'CMakeFiles', `install-${hashArray([root, typeof values.component === 'string' ? values.component : ''])}.json`);
    const previous = yield* NxWorkspace.decodeOptionalFile(InstalledFiles, manifest).pipe(Effect.map(Option.getOrElse(Array.empty<string>)));
    const stage = yield* fs.makeTempDirectoryScoped();
    const source = platform === 'win32' ? join(stage, 'payload') : join(stage, prefix);
    yield* run(['cmake', '--install', folder, ...flags, ...(platform === 'win32' ? ['--prefix', source] : [])], {
        cwd,
        stdout: 'inherit',
        stderr: 'inherit',
        env: { DESTDIR: platform === 'win32' ? '' : stage },
    });
    const members = yield* install.files(source);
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
        graphed: Schema.optionalKey(Schema.Literal(true)).annotate({ description: 'Fails when configuring adds a project to the graph that this run did not select' }),
        outputs: executor.outputs,
    }).annotate({
        description: 'Configures CMake presets, records File API replies, optionally builds project targets, applies the clang-tidy fixes a built preset exports, and runs follow-up commands',
    }),
    function* ({ tree, presets, commands = [], installDirectory, graphed, __unparsed__: words }, context) {
        const cwd = join(context.root, tree);
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const owed = (later: boolean) => (later ? [] : words);
        const followsBuild = installDirectory !== undefined || commands.length > 0;
        const source = new CMakeTree({ workspaceRoot: context.root, tree });
        const configuredRoots = yield* Effect.validate(
            presets,
            Effect.fnUntraced(function* ({ configure, build }) {
                const { projectRoots } = yield* source.exclusive(
                    source
                        .configure(context.project.data.root, configure, owed(build !== undefined || followsBuild))
                        .pipe(
                            Effect.tap(({ fixesDirs, installPrefix, build: runBuild }) =>
                                Effect.forEach(Array.fromNullishOr(build), (held) =>
                                    runBuild(held, owed(followsBuild || fixesDirs.length > 0)).pipe(
                                        Effect.andThen(Effect.filter(fixesDirs, (dir) => FileSystem.FileSystem.use((fs) => fs.exists(dir)), { concurrency: 'unbounded' })),
                                        Effect.flatMap(Effect.forEach((dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(context.root, context.project.data.root), ...stdio }), { discard: true })),
                                    ),
                                ).pipe(Effect.andThen(Effect.forEach(Array.fromNullishOr(installDirectory), (folder) => installMember(folder, { cwd, configured: installPrefix, flags: owed(commands.length > 0) }), { discard: true }))),
                            ),
                        ),
                    configure,
                );
                yield* Effect.forEach(commands, (argv, index) => run([...argv, ...owed(index < commands.length - 1)], { cwd, ...stdio }), { discard: true });
                return projectRoots;
            }),
            { ...(presets.every(({ build }) => build === undefined) && !followsBuild && { concurrency: 'unbounded' }) },
        );
        yield* Effect.forEach(
            Array.fromNullishOr(graphed),
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const knownRoots = new Set(Record.values(context.projectGraph.nodes).map(({ data }) => NxWorkspace.normalizeRoot(data.root)));
                const discovered = yield* Effect.filter(
                    Array.dedupe(configuredRoots.flat()).filter((root) => NxWorkspace.isWorkspacePath(root) && !knownRoots.has(NxWorkspace.normalizeRoot(root))),
                    (root) => fs.exists(join(context.root, root, CMakeLists.filename)),
                    { concurrency: 'unbounded' },
                );
                yield* Array.match(discovered, {
                    onEmpty: () => Effect.void,
                    onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'configure added projects to the graph that this run did not select, run again to select their tasks', findings }, context.project.name)),
                });
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCmake };

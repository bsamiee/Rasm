import { join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { parseArgs } from 'node:util';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, type Option, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNBOUNDED = { concurrency: 'unbounded' } as const;
const STDIO = { stdout: 'inherit', stderr: 'inherit' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const installMember = Effect.fnUntraced(function* (folder: string, cwd: string, configured: Option.Option<string>, flags: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' } } });
    const prefix = resolve(cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, folder)));
    const root = join(process.env['DESTDIR'] ?? '', prefix);
    const stage = yield* fs.makeTempDirectoryScoped();
    const source = platform === 'win32' ? join(stage, 'payload') : join(stage, prefix);
    yield* run(['cmake', '--install', folder, ...flags, ...(platform === 'win32' ? ['--prefix', source] : [])], { cwd, ...STDIO, env: { DESTDIR: platform === 'win32' ? '' : stage } });
    yield* install((yield* install.files(source)).map((file) => [join(source, file), join(root, file)] as const));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCmake = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        installDirectory: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Configured build subdirectory whose install rules define the package' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Configures CMake presets, records File API replies, optionally builds project targets, applies the clang-tidy fixes a built preset exports, and runs follow-up commands' }),
    function* ({ tree, presets, commands = [], installDirectory, __unparsed__: words }, context) {
        const fs = yield* FileSystem.FileSystem;
        const cwd = join(context.root, tree);
        const owed = (later: boolean) => (later ? [] : words);
        const followsBuild = installDirectory !== undefined || commands.length > 0;
        const source = new CMakeTree({ workspaceRoot: context.root, tree });
        yield* Effect.validate(
            presets,
            Effect.fnUntraced(function* ({ configure, build }) {
                yield* source.exclusive(
                    Effect.gen(function* () {
                        const configured = yield* source.configure(context.project.data.root, configure, owed(build !== undefined || followsBuild));
                        yield* build === undefined
                            ? Effect.void
                            : Effect.gen(function* () {
                                  yield* configured.build(build, owed(followsBuild || configured.fixesDirs.length > 0));
                                  yield* Effect.forEach(yield* Effect.filter(configured.fixesDirs, (dir) => fs.exists(dir), UNBOUNDED), (dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(context.root, context.project.data.root), ...STDIO }), {
                                      discard: true,
                                  });
                              });
                        yield* installDirectory === undefined ? Effect.void : installMember(installDirectory, cwd, configured.installPrefix, owed(commands.length > 0));
                    }),
                    configure,
                );
                yield* Effect.forEach(commands, (argv, index) => Array.match(argv, { onEmpty: () => Effect.void, onNonEmpty: ([program, ...args]) => run([program, ...args, ...owed(index < commands.length - 1)], { cwd, ...STDIO }) }), { discard: true });
            }),
            { discard: true, ...(presets.every(({ build }) => build === undefined) && !followsBuild && UNBOUNDED) },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCmake };

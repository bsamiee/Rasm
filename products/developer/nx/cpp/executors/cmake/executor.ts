import { join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { parseArgs } from 'node:util';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Equal, Exit, FileSystem, Option, Record, Result, Schema, Stream } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { CMakeTree } from '#/cmake-tree';

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runCmake = executor.batch(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        installDirectory: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Configured build subdirectory whose install rules define the package' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Configures CMake presets, records File API replies, builds the targets of batched projects sharing a tree, preset, and arguments in one cmake --build, applies the clang-tidy fixes a built preset exports, and runs follow-up commands' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const required = (task: (typeof tasks)[number]) => (taskGraph?.dependencies[task.id] ?? []).flatMap(({ id }) => Array.fromNullishOr(byId.get(id)));
        const steps = Reach(
            tasks,
            tasks.flatMap((task) => required(task).map((dependency) => [dependency, task] as const)),
        )
            .topo()
            .flatMap((task) => task.options.presets.map((step) => ({ task, step })));
        const follows = ({ task: { options } }: (typeof steps)[number]) => options.installDirectory !== undefined || (options.commands ?? []).length > 0;
        const shared = (unit: (typeof steps)[number]) => {
            const {
                task: { options, launch },
                step,
            } = unit;
            return [options.tree, step.configure, step.build, options.__unparsed__, launch.channels, follows(unit) && (step.build === undefined || options.__unparsed__.length > 0)];
        };
        const groups = Array.reduce(steps, Array.empty<Array.NonEmptyArray<(typeof steps)[number]>>(), (grouped, unit) => {
            const after = grouped.findLastIndex((group) => group.some(({ task }) => required(unit.task).includes(task)));
            const at = grouped.findIndex((group, index) => (index > after || (index === after && unit.step.build !== undefined && !follows(unit) && !group.some(follows))) && Equal.equals(shared(Array.headNonEmpty(group)), shared(unit)));
            return Option.getOrElse(Array.modify(grouped, at, Array.append(unit)), () => [...grouped, Array.of(unit)]);
        });
        const settles = new Map(groups.flatMap((group, index) => group.map(({ task }) => [task.id, index] as const)));
        const perform = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof steps)[number]>) {
            const fs = yield* FileSystem.FileSystem;
            const {
                task: {
                    options: { tree, __unparsed__: words },
                },
                step: { configure, build },
            } = Array.headNonEmpty(group);
            const cwd = join(root, tree);
            const source = new CMakeTree({ workspaceRoot: root, tree });
            const owed = (later: boolean) => (later ? [] : words);
            const configured = yield* source.configure(configure, build === undefined && !group.some(follows) ? words : undefined);
            const members = group.map(({ task }) => ({ task, ...configured.member(task.project.data.root) }));
            const named = Array.dedupe(members.flatMap(({ targets }) => Result.getOrElse(targets, Array.empty<string>)));
            const later = group.some(follows) || members.some(({ fixesDirs }) => fixesDirs.length > 0);
            const built = yield* build === undefined || !Array.isReadonlyArrayNonEmpty(named) ? Effect.succeed(Exit.void) : configured.build(build, named, owed(later)).pipe(Effect.asVoid, Effect.exit);
            return yield* Effect.forEach(members, ({ task: { id, options, project, launch }, targets, fixesDirs, buildless }) => {
                const commands = options.commands ?? [];
                const compile =
                    build === undefined || buildless
                        ? Effect.void
                        : Effect.fromResult(targets).pipe(
                              Effect.andThen((own) => (Exit.isSuccess(built) || members.length === 1 ? built : Effect.asVoid(configured.build(build, own, owed(later))))),
                              Effect.andThen(Effect.filter(fixesDirs, (dir) => fs.exists(dir), UNBOUNDED)),
                              Effect.flatMap((dirs) => Effect.forEach(dirs, (dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(root, project.data.root), ...STDIO }), { discard: true })),
                          );
                const installing = options.installDirectory === undefined ? Effect.void : installMember(options.installDirectory, cwd, configured.installPrefix, owed(commands.length > 0));
                const invoke = (argv: readonly string[], index: number) => Array.match(argv, { onEmpty: () => Effect.void, onNonEmpty: ([program, ...args]) => run([program, ...args, ...owed(index < commands.length - 1)], { cwd, ...STDIO }) });
                return compile.pipe(
                    Effect.andThen(installing),
                    Effect.andThen(launch.channels === undefined ? Effect.forEach(commands, invoke, { discard: true }).pipe(Effect.mapError(Array.of)) : Effect.validate(commands, invoke, { discard: true })),
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                    Effect.exit,
                    Effect.map((exit) => [id, exit] as const),
                );
            });
        }, Effect.scoped);
        return Stream.mapAccumEffect(
            Stream.fromIterable(groups.entries()),
            () => Record.empty<string, { readonly causes: readonly Cause.Cause<unknown>[]; readonly skipped: boolean }>(),
            Effect.fnUntraced(function* (settled, [index, group]) {
                const [runnable, blocked] = Array.partition(group, (unit) => (required(unit.task).some(({ id }) => Option.exists(Record.get(settled, id), ({ causes, skipped }) => skipped || causes.length > 0)) ? Result.fail(unit) : Result.succeed(unit)));
                const ran = Array.isReadonlyArrayNonEmpty(runnable)
                    ? yield* perform(runnable).pipe(
                          Effect.map(Array.map(([id, exit]) => ({ id, causes: exit.pipe(Exit.getCause, Option.toArray) }))),
                          Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, Array.headNonEmpty(runnable).task.launch.spawner),
                          Effect.catch((error) => Effect.succeed(runnable.map(({ task }) => ({ id: task.id, causes: [Cause.fail(error)] })))),
                      )
                    : [];
                const merged = Array.reduce([...ran.map(({ id, causes }) => ({ id, causes, skipped: false })), ...blocked.map(({ task }) => ({ id: task.id, causes: [], skipped: true }))], settled, (state, { id, causes, skipped }) =>
                    Record.set(state, id, { causes: [...(state[id]?.causes ?? []), ...causes], skipped: skipped || state[id]?.skipped === true }),
                );
                const done = Array.dedupe(group.filter(({ task }) => settles.get(task.id) === index).map(({ task }) => task.id));
                return [
                    merged,
                    done.flatMap((task) => Option.toArray(Record.get(merged, task)).map(({ causes, skipped }) => ({ task, result: skipped ? { success: false, status: 'skipped' as const, terminalOutput: '' } : { success: causes.length === 0, terminalOutput: causes.map((cause) => Cause.pretty(cause)).join('\n') } }))),
                ] as const;
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCmake };

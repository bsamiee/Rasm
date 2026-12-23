import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { ExitError } from '@rasm/process/errors';
import { Array, Cause, Console, Deferred, Effect, Equal, Exit, FileSystem, Function, identity, Option, Ref, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { CMakeTree } from '#/cmake-tree';

// --- [VALUES] --------------------------------------------------------------------------

const UNBOUNDED = { concurrency: 'unbounded' } as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runCmake = executor.batch(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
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
            .flatMap((task) => task.options.presets.map((step) => ({ task, step, exit: Deferred.makeUnsafe<string, Error | readonly Error[]>() })));
        const follows = ({ task: { options } }: (typeof steps)[number]) => (options.commands ?? []).length > 0;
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
            const [members, absent] = Array.partition(
                yield* Effect.forEach(
                    group,
                    (unit) =>
                        configured.member(unit.task.project).pipe(
                            Effect.flatMap((member) => Effect.map(group.length > 1 && member.targets.length > 0 ? configured.planned(member.targets) : Effect.succeedNone, (plan) => Result.succeed({ ...unit, ...member, later: follows(unit) || member.fixesDirs.length > 0, plan }))),
                            Effect.catchReason('NxError', 'Unsupported', (_, error) => Effect.succeed(Result.fail({ exit: unit.exit, error }))),
                        ),
                    { concurrency: availableParallelism() },
                ),
                identity,
            );
            yield* Effect.forEach(absent, ({ exit, error }) => Effect.andThen(Console.log(error.message), Deferred.fail(exit, error)), { discard: true });
            const named = Array.dedupe(members.flatMap(Struct.get('targets')));
            const later = members.some(Struct.get('later'));
            const printed = ({ plan }: (typeof members)[number], ended: ReturnType<typeof CMakeTree.steps>) => ended.filter(({ name, text }) => text.trim().includes('\n') && Option.match(plan, { onNone: Function.constTrue, onSome: Array.contains(name) }));
            const told = (ended: ReturnType<typeof CMakeTree.steps>) => ended.map(Struct.get('text')).join('');
            const output = yield* Ref.make('');
            const observe = Effect.fnUntraced(function* (chunk: string) {
                const ended = CMakeTree.steps(yield* Ref.updateAndGet(output, (text) => text + chunk)).slice(0, -1);
                const done = new Set(ended.flatMap(({ name, failed }) => (failed ? [] : [name])));
                yield* Effect.forEach(
                    members,
                    (member) =>
                        !member.later &&
                        Option.exists(
                            member.plan,
                            Array.every((name) => done.has(name)),
                        )
                            ? Deferred.succeed(member.exit, told(printed(member, ended)))
                            : Effect.void,
                    { discard: true },
                );
            });
            const built = yield* build === undefined || !Array.isReadonlyArrayNonEmpty(named) ? Effect.succeed(Exit.succeed('')) : configured.build(build, named, owed(later), observe).pipe(Effect.map(Struct.get('stdout')), Effect.exit);
            yield* Effect.forEach(
                members,
                (member) => {
                    const { task, exit, targets, fixesDirs } = member;
                    const { options, project, launch } = task;
                    const commands = options.commands ?? [];
                    const own = Effect.fnUntraced(function* (error: ExitError, names: readonly string[]) {
                        const mine = printed(member, CMakeTree.steps(error.stdout));
                        return yield* Option.exists(yield* configured.planned(names), Array.isReadonlyArrayEmpty) ? Effect.succeed(error.stdout) : Effect.fail(mine.some(Struct.get('failed')) ? ExitError.of({ ...error, stdout: told(mine) }) : error);
                    });
                    const compile =
                        build === undefined || targets.length === 0
                            ? Effect.succeed('')
                            : (members.length === 1 ? built : Effect.catchTag(built, 'ExitError', (error) => own(error, targets))).pipe(
                                  Effect.tap(() =>
                                      Effect.filter(fixesDirs, (dir) => fs.exists(dir), UNBOUNDED).pipe(Effect.flatMap((dirs) => Effect.forEach(dirs, (dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { cwd: join(root, project.data.root) }), { discard: true }))),
                                  ),
                                  Effect.map((stdout) => told(printed(member, CMakeTree.steps(stdout)))),
                              );
                    const invoke = (argv: readonly string[], index: number) => Array.match(argv, { onEmpty: () => Effect.succeed(''), onNonEmpty: ([program, ...args]) => Effect.map(run([program, ...args, ...owed(index < commands.length - 1)], { cwd }), ({ stdout, stderr }) => stdout + stderr) });
                    return compile.pipe(
                        Effect.flatMap((diagnostics) => (launch.channels === undefined ? Effect.forEach(commands, invoke).pipe(Effect.mapError(Array.of)) : Effect.validate(commands, invoke)).pipe(Effect.map((outputs) => [diagnostics, ...outputs].join('')))),
                        Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                        Effect.exit,
                        Effect.flatMap((ended) => Deferred.done(exit, ended)),
                    );
                },
                { discard: true },
            );
        }, Effect.scoped);
        const performed = Effect.forEach(
            groups,
            Effect.fnUntraced(function* (group) {
                const refused = yield* Effect.filter(steps, ({ exit }) => (Deferred.isDoneUnsafe(exit) ? exit.pipe(Deferred.await, Effect.isFailure) : Effect.succeed(false)));
                const [runnable, blocked] = Array.partition(group, (unit) => (refused.some(({ task }) => required(unit.task).includes(task)) ? Result.fail(unit) : Result.succeed(unit)));
                yield* Effect.forEach(blocked, ({ exit }) => Deferred.interrupt(exit), { discard: true });
                yield* Array.isReadonlyArrayNonEmpty(runnable)
                    ? perform(runnable).pipe(
                          Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, Array.headNonEmpty(runnable).task.launch.spawner),
                          Effect.catch((error) => Effect.forEach(runnable, ({ exit }) => Deferred.fail(exit, error), { discard: true })),
                      )
                    : Effect.void;
            }),
            { discard: true },
        );
        return Stream.fromIterable(tasks).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (task) {
                    const exits = yield* Effect.forEach(
                        steps.filter((unit) => unit.task === task),
                        ({ exit }) => exit.pipe(Deferred.await, Effect.exit),
                    );
                    const causes = exits.filter(Exit.isFailure).map(Struct.get('cause'));
                    const failures = causes.flatMap(({ reasons }) => reasons.flatMap((reason) => (Cause.isFailReason(reason) ? Array.ensure(reason.error) : Cause.prettyErrors(Cause.fromReasons([reason])))));
                    const terminalOutput = [...exits.filter(Exit.isSuccess).map(Struct.get('value')), ...failures.flatMap((error) => (Schema.is(ExitError)(error) && String.isNonEmpty(error.stderr) ? [error.stdout, error.message] : [error.message]))].join('\n');
                    const absent = failures.some((error) => Schema.is(NxError)(error) && error.reason._tag === 'Unsupported');
                    return { task: task.id, result: absent || causes.some(Cause.hasInterruptsOnly) ? { success: false, status: 'skipped' as const, terminalOutput } : { success: causes.length === 0, terminalOutput } };
                }),
                { concurrency: 'unbounded', unordered: true },
            ),
            Stream.mergeEffect(performed),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCmake };
